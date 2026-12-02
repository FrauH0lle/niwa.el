package main

import (
	"context"
	"errors"
	"net/http"
	"os"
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
	instance := threadInstance(q.Thread)
	if err != nil || q.Schema != schema || !allowanceName.MatchString(q.ID) ||
		!validForgeThread(instance, q.Thread, strings.ToLower(q.Repository)) ||
		(!writing && (q.Action != "reconcile" && q.Action != "close" || q.Payload != "" || q.Signer != "" || q.Proof != "")) {
		modelError(w, 400, "invalid_request_error", "invalid dispatch request")
		return
	}
	o := forgeOperation{Schema: q.Schema, ID: q.ID, Kind: forgeDispatch, Instance: instance, Repository: strings.ToLower(q.Repository), Thread: q.Thread}
	nonce := r.Header.Get("X-Niwa-Run")
	if !f.applyConfigured(o.Instance, o.Repository) || len(r.Header.Values("X-Niwa-Run")) != 1 || !f.allows(nonce, o) {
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
	if !ok || p.Kind != "approval" || p.Operation != forgeDispatch || !strings.EqualFold(p.Repository, o.Repository) || p.Thread != o.Thread ||
		!f.boundTo(p, o.Instance) {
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
	entry = forgeEntry{Operation: o, Fingerprint: fingerprint, State: forgeSent, Destination: f.destination(o.Instance)}
	f.dispatchNew(w, r.WithContext(ctx), entry, q, p)
}

func (f *forgeBroker) dispatchNew(w http.ResponseWriter, r *http.Request, entry forgeEntry, q ownerForgeRequest, p ownerApproval) {
	ctx := r.Context()
	o := entry.Operation
	a := f.applier(o.Instance)
	var refusal string
	var committed bool
	err := a.withWriteToken(ctx, o.Repository, forgeDispatch, func(token string) error {
		actor := a.dispatchActor(ctx, token)
		if actor == "" {
			return appUnavailable
		}
		if err := a.checkWorkflow(ctx, token, o.Repository, *o.Dispatch); err != nil {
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
			a.sendDispatch(context.WithoutCancel(ctx), token, &entry)
		}); denied != "" {
			refusal = denied
		}
		if committed && entry.State == forgeSent {
			a.observeDispatch(context.WithoutCancel(ctx), token, &entry)
		}
		if committed && f.save(entry) != nil {
			refusal = "forge_unavailable"
		}
		return nil
	})
	if err != nil && !committed && refusal == "" {
		writeForgeIssue(w, err)
	} else if refusal != "" {
		writeForgeResult(w, forgeReceipt{}, refusal)
	} else {
		f.dispatchReceipt(w, entry)
	}
}

func (o forgeOperation) dispatchMarker() string {
	return "niwa-op-" + forgeDigest(o.scope()+"\n"+o.ID)
}

// validDispatchActor checks recorded dispatch evidence: GitHub's App bot, or a GitLab token's bot username.
func validDispatchActor(instance, actor string) bool {
	if instance == "" {
		return ownerAuthor.MatchString(actor) && strings.HasSuffix(actor, "[bot]")
	}
	return gitlabUsername.MatchString(actor)
}

func (f *forgeBroker) dispatchRecovery(w http.ResponseWriter, ctx context.Context, action string, e forgeEntry) {
	if e.State == forgeSent || e.State == forgeUnknown {
		if action == "close" {
			e.State = forgeClosed
		} else if e.Destination != f.destination(e.Operation.Instance) {
			// Never reconcile against a different server than the one the intent was bound to.
			e.State = forgeUnknown
		} else if action == "reconcile" || e.State == forgeSent {
			e.State = forgeUnknown
			a := f.applier(e.Operation.Instance)
			_ = a.withWriteToken(ctx, e.Operation.Repository, forgeDispatch, func(token string) error {
				a.observeDispatch(ctx, token, &e)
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

func writeForgeIssue(w http.ResponseWriter, err error) {
	var issue forgeAppIssue
	if !errors.As(err, &issue) {
		issue = appUnavailable
	}
	modelError(w, issue.status, issue.code, issue.message)
}

// checkCard refuses signing or resuming a card whose write setup fails; GitHub merges are checked when minted.
func (d *ownerDevices) checkCard(p ownerApproval) *ownerDeviceError {
	instance, base, _ := p.forgeBinding()
	if instance == "" && p.Operation != forgeDispatch {
		return nil
	}
	unconfigured := appUnconfigured
	if instance != "" {
		unconfigured = gitlabApplyMissing
	}
	var a forgeAdapter
	if d.forge != nil && d.forge.destination(instance) == base {
		a = d.forge.applier(instance)
	}
	if a == nil {
		return &ownerDeviceError{unconfigured.status, unconfigured.code, unconfigured.message}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	repo := strings.ToLower(p.Repository)
	err := a.withWriteToken(ctx, repo, p.Operation, func(token string) error {
		if p.Operation == "merge" {
			return a.checkMerge(ctx, token, forgeOperation{Kind: "merge", Instance: instance, Repository: repo, Base: p.Base})
		}
		scopes := p.Workflows
		if p.Kind == "approval" {
			scopes = []ownerWorkflowScope{p.dispatchScope()}
		}
		for _, scope := range scopes {
			if err := a.checkWorkflow(ctx, token, repo, scope); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		issue, ok := err.(forgeAppIssue)
		if !ok {
			issue = appUnavailable
		}
		return &ownerDeviceError{issue.status, issue.code, issue.message}
	}
	return nil
}
