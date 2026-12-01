package main

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strings"
	"time"
)

const (
	forgeDispatchRoute = "/v1/forge/dispatch"
	forgeDispatch      = "dispatch"
	dispatchRunLimit   = 20
)

func (f *forgeBroker) serveDispatch(w http.ResponseWriter, r *http.Request) {
	var q ownerForgeRequest
	err := readBoundedJSON(r.Body, 3*ownerPayloadLimit, &q)
	writing := q.Action == forgeDispatch || q.Action == forgeStandingAction
	if err != nil || q.Schema != schema || !allowanceName.MatchString(q.ID) ||
		!ownerRepository.MatchString(q.Repository) || !validOwnerThread(q.Thread, q.Repository) ||
		(!writing && (q.Action != "reconcile" && q.Action != "close" || q.Payload != "" || q.Signer != "" || q.Proof != "")) {
		modelError(w, 400, "invalid_request_error", "invalid dispatch request")
		return
	}
	o := forgeOperation{Schema: q.Schema, ID: q.ID, Kind: forgeDispatch, Repository: strings.ToLower(q.Repository), Thread: q.Thread}
	nonce := r.Header.Get("X-Niwa-Run")
	if _, ok := f.broker.config.Forge.Repositories[o.Repository]; !ok || len(r.Header.Values("X-Niwa-Run")) != 1 || !f.allows(nonce, o) {
		writeForgeResult(w, forgeReceipt{}, "permission_error")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
	defer cancel()
	f.mu.Lock()
	defer f.mu.Unlock()
	if ctx.Err() != nil || !f.allows(nonce, o) {
		writeForgeResult(w, forgeReceipt{}, "permission_error")
		return
	}
	var entry forgeEntry
	err = f.readEntry(o.ledgerName(), &entry)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		writeForgeResult(w, forgeReceipt{}, "forge_unavailable")
		return
	}
	if err == nil && (entry.Operation.Thread != o.Thread || entry.Operation.Kind != o.Kind) {
		writeForgeResult(w, forgeReceipt{}, "operation_conflict")
		return
	}
	if !writing {
		if err != nil {
			writeForgeResult(w, forgeReceipt{}, "operation_not_found")
			return
		}
		f.dispatchRecovery(w, ctx, q.Action, entry)
		return
	}
	p, ok := parseOwnerApproval([]byte(q.Payload))
	if !ok || p.Kind != "approval" || p.Operation != forgeDispatch || !strings.EqualFold(p.Repository, o.Repository) || p.Thread != o.Thread {
		writeForgeResult(w, forgeReceipt{}, "permission_error")
		return
	}
	scope := p.dispatchScope()
	o.Dispatch = &scope
	content, ok := f.operationContent(o)
	if !ok {
		modelError(w, 400, "invalid_request_error", "invalid dispatch effect")
		return
	}
	fingerprint := forgeDigest(string(content))
	if err == nil {
		if entry.Fingerprint != fingerprint {
			writeForgeResult(w, forgeReceipt{}, "operation_conflict")
			return
		}
		f.dispatchRecovery(w, ctx, "status", entry)
		return
	}
	if refusal := f.ownerWrite(r, q, p, o, nil); refusal != "" {
		writeForgeResult(w, forgeReceipt{}, refusal)
		return
	}
	if held, err := f.clearPending(ctx, o); err != nil || held {
		refusal := "thread_held"
		if err != nil {
			refusal = "forge_unavailable"
		}
		writeForgeResult(w, forgeReceipt{}, refusal)
		return
	}
	entry = forgeEntry{Operation: o, Fingerprint: fingerprint, State: forgeSent}
	f.dispatchNew(w, r.WithContext(ctx), entry, q, p)
}

func (f *forgeBroker) dispatchNew(w http.ResponseWriter, r *http.Request, entry forgeEntry, q ownerForgeRequest, p ownerApproval) {
	ctx := r.Context()
	o := entry.Operation
	var refusal string
	var committed bool
	err := f.withAppToken(ctx, o.Repository, forgeDispatch, func(token string) error {
		actor := f.dispatchActor(ctx)
		if actor == "" {
			return appUnavailable
		}
		if err := f.checkDispatchWorkflow(ctx, token, o.Repository, *o.Dispatch); err != nil {
			return err
		}
		if denied := f.ownerWrite(r, q, p, o, func(use *standingUse) {
			entry.Standing = use
			entry.Dispatch = &forgeDispatchEvidence{Started: f.broker.now().UTC().Truncate(time.Second), Actor: actor}
			if f.save(entry) != nil {
				refusal = "forge_unavailable"
				return
			}
			committed = true
			f.sendDispatch(context.WithoutCancel(ctx), token, &entry)
		}); denied != "" {
			refusal = denied
		}
		if committed && entry.State == forgeSent {
			f.observeDispatch(context.WithoutCancel(ctx), token, &entry)
		}
		if committed && f.save(entry) != nil {
			refusal = "forge_unavailable"
		}
		return nil
	})
	if err != nil && !committed && refusal == "" {
		writeDispatchIssue(w, err)
	} else if refusal != "" {
		writeForgeResult(w, forgeReceipt{}, refusal)
	} else {
		f.dispatchReceipt(w, entry)
	}
}

func (f *forgeBroker) dispatchActor(ctx context.Context) string {
	jwt, err := f.app.jwt(f.broker.now())
	if err != nil {
		return ""
	}
	var app struct {
		ID   int64  `json:"id"`
		Slug string `json:"slug"`
	}
	if f.appJSON(ctx, jwt, http.MethodGet, "/app", nil, 200, &app) != 200 || app.ID != f.app.id ||
		strings.Contains(app.Slug, "[") || !ownerAuthor.MatchString(app.Slug) {
		return ""
	}
	return app.Slug + "[bot]"
}

func (o forgeOperation) workflowPath() string {
	return "/repos/" + o.Repository + "/actions/workflows/" + o.Dispatch.Workflow
}

func (o forgeOperation) dispatchMarker() string {
	return "niwa-op-" + forgeDigest(o.Repository+"\n"+o.ID)
}

func (f *forgeBroker) sendDispatch(ctx context.Context, token string, e *forgeEntry) {
	o := e.Operation
	inputs := maps.Clone(*o.Dispatch.Inputs)
	inputs["niwa_op"] = o.dispatchMarker()
	var result struct {
		RunID int64 `json:"workflow_run_id"`
	}
	status := f.appJSON(ctx, token, http.MethodPost, o.workflowPath()+"/dispatches",
		map[string]any{"ref": o.Dispatch.qualifiedRef(), "inputs": inputs, "return_run_details": true}, 200, &result)
	if status == 200 && result.RunID > 0 {
		e.Dispatch.RunID, e.State = result.RunID, forgeDone
	} else if forgeHTTPRejection(status) {
		e.State = forgeNotDone
	}
}

func (f *forgeBroker) observeDispatch(ctx context.Context, token string, e *forgeEntry) {
	e.State = forgeUnknown
	ev := e.Dispatch
	query := url.Values{"event": {"workflow_dispatch"}, "actor": {ev.Actor}, "created": {">=" + ev.Started.Format(time.RFC3339)}, "per_page": {fmt.Sprint(dispatchRunLimit)}}
	var list struct {
		Total *int `json:"total_count"`
		Runs  []struct {
			ID      int64     `json:"id"`
			Event   string    `json:"event"`
			Title   string    `json:"display_title"`
			Created time.Time `json:"created_at"`
			Actor   struct{ Login string }
		} `json:"workflow_runs"`
	}
	if f.appJSON(ctx, token, http.MethodGet, e.Operation.workflowPath()+"/runs?"+query.Encode(), nil, 200, &list) != 200 || len(list.Runs) > dispatchRunLimit {
		return
	}
	marker := regexp.MustCompile(`(^|[^a-zA-Z0-9_-])` + e.Operation.dispatchMarker() + `($|[^a-zA-Z0-9_-])`)
	ev.Candidates = nil
	var matches []int64
	for _, run := range list.Runs {
		if run.ID <= 0 || run.Event != "workflow_dispatch" || !strings.EqualFold(run.Actor.Login, ev.Actor) || run.Created.Before(ev.Started) {
			continue
		}
		ev.Candidates = append(ev.Candidates, run.ID)
		if marker.MatchString(run.Title) {
			matches = append(matches, run.ID)
		}
	}
	if len(matches) == 1 && list.Total != nil && *list.Total == len(list.Runs) {
		ev.RunID, ev.Candidates, e.State = matches[0], nil, forgeDone
	}
}

func (f *forgeBroker) dispatchRecovery(w http.ResponseWriter, ctx context.Context, action string, e forgeEntry) {
	if e.State == forgeSent || e.State == forgeUnknown {
		if action == "close" {
			e.State = forgeClosed
		} else if action == "reconcile" || e.State == forgeSent {
			e.State = forgeUnknown
			_ = f.withAppToken(ctx, e.Operation.Repository, forgeDispatch, func(token string) error {
				f.observeDispatch(ctx, token, &e)
				return nil
			})
		}
		if f.save(e) != nil {
			writeForgeResult(w, forgeReceipt{}, "forge_unavailable")
			return
		}
	}
	f.dispatchReceipt(w, e)
}

func (f *forgeBroker) dispatchReceipt(w http.ResponseWriter, e forgeEntry) {
	r, err := f.writeReceipt(e)
	if err != nil {
		writeForgeResult(w, forgeReceipt{}, "forge_unavailable")
		return
	}
	writeForgeResult(w, r, "")
}

func (f *forgeBroker) restoreDispatchReceipts() error {
	names, err := os.ReadDir(f.ledger)
	if err != nil {
		return err
	}
	for _, name := range names {
		if !strings.HasPrefix(name.Name(), "forge-") {
			continue
		}
		var e forgeEntry
		if f.readEntry(name.Name(), &e) != nil || e.Operation.Kind != forgeDispatch || !e.Dispatch.Started.Add(statusLifetime).After(f.broker.now()) {
			continue
		}
		if e.State == forgeSent {
			e.State = forgeUnknown
			if err := f.save(e); err != nil {
				return err
			}
		}
		if _, err := f.writeReceipt(e); err != nil {
			return err
		}
	}
	return nil
}

func writeDispatchIssue(w http.ResponseWriter, err error) {
	var issue forgeAppIssue
	if !errors.As(err, &issue) {
		issue = appUnavailable
	}
	modelError(w, issue.status, issue.code, issue.message)
}
