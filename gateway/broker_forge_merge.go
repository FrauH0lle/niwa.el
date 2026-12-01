package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"strings"
)

const forgeMergeRoute = "/v1/forge/merge"

const (
	mergeAccepted = "merge_accepted"
	mergeReview   = "merge_review_required"
)

func mergeThread(repo string, pr int64) string {
	return fmt.Sprintf("github:%s/pull/%d", repo, pr)
}

func (f *forgeBroker) serveMerge(w http.ResponseWriter, r *http.Request) {
	var req ownerForgeRequest
	if readBoundedJSON(r.Body, ownerPayloadLimit*2, &req) != nil || req.Schema != schema ||
		!allowanceName.MatchString(req.ID) || !validRepository(req.Repository) || strings.ToLower(req.Repository) != req.Repository ||
		!validOwnerThread(req.Thread, req.Repository) {
		modelError(w, 400, "invalid_request_error", "invalid merge operation")
		return
	}
	o := forgeOperation{Schema: req.Schema, ID: req.ID, Kind: "merge", Repository: req.Repository, Thread: req.Thread}
	var receipt forgeReceipt
	var refusal string
	if req.Action == "reconcile" || req.Action == "close" {
		if req.Payload != "" || req.Proof != "" || req.Signer != "" {
			modelError(w, 400, "invalid_request_error", "recovery does not take approval proof")
			return
		}
		receipt, refusal = f.recoverMerge(r, o, req.Action)
	} else if req.Action == "" || req.Action == "merge" || req.Action == forgeStandingAction {
		p, ok := parseOwnerApproval([]byte(req.Payload))
		o.Head, o.PullRequest, o.Base, o.Method, o.Author = p.Head, p.PR, p.Base, p.Method, p.Author
		if !ok || p.Kind != "approval" || p.Operation != "merge" || p.Repository != o.Repository || p.Thread != o.Thread ||
			!o.valid() {
			writeForgeResult(w, forgeReceipt{}, "permission_error")
			return
		}
		receipt, refusal = f.performMerge(r, req, o, p)
	} else {
		modelError(w, 400, "invalid_request_error", "invalid merge action")
		return
	}
	writeForgeResult(w, receipt, refusal)
}

func (f *forgeBroker) performMerge(r *http.Request, req ownerForgeRequest, o forgeOperation, p ownerApproval) (receipt forgeReceipt, refusal string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if refusal := f.ownerWrite(r, req, p, o, nil); refusal != "" {
		return forgeReceipt{}, refusal
	}
	var entry forgeEntry
	if err := f.readEntry(o.ledgerName(), &entry); !errors.Is(err, os.ErrNotExist) {
		if err != nil {
			return forgeReceipt{}, "forge_unavailable"
		}
		return forgeReceipt{}, "operation_conflict"
	}
	if held, err := f.clearPending(r.Context(), o); err != nil {
		return forgeReceipt{}, "forge_unavailable"
	} else if held {
		return forgeReceipt{}, "thread_held"
	}
	content, ok := f.operationContent(o)
	if !ok {
		return forgeReceipt{}, "permission_error"
	}
	entry = forgeEntry{Operation: o, Fingerprint: forgeDigest(string(content))}
	err := f.withAppToken(r.Context(), o.Repository, o.Kind, func(token string) error {
		pr, valid := f.readMergePull(r.Context(), token, o)
		if denied := f.ownerWrite(r, req, p, o, func(use *standingUse) {
			entry.Standing = use
			receipt, refusal = f.mergeAtHead(r, token, entry, pr, valid)
		}); denied != "" {
			refusal = denied
		}
		return nil
	})
	if err != nil {
		return forgeReceipt{}, "forge_unavailable"
	}
	return receipt, refusal
}

type mergePull struct {
	Number int64      `json:"number"`
	State  string     `json:"state"`
	Merged *bool      `json:"merged"`
	Base   forgePRRef `json:"base"`
	Head   forgePRRef `json:"head"`
	User   struct {
		Login string `json:"login"`
	} `json:"user"`
}

func mergePath(o forgeOperation) string {
	return fmt.Sprintf("/repos/%s/pulls/%d", o.Repository, o.PullRequest)
}

func (f *forgeBroker) readMergePull(ctx context.Context, token string, o forgeOperation) (mergePull, bool) {
	var pr mergePull
	status := f.appJSON(ctx, token, http.MethodGet, mergePath(o), nil, 200, &pr)
	return pr, status == 200 && pr.Number == o.PullRequest && pr.Merged != nil &&
		strings.EqualFold(pr.Base.Repo.Name, o.Repository) && pr.Base.Ref != "" && len(pr.Base.Ref) <= 1024 &&
		!strings.ContainsAny(pr.Base.Ref, "\x00\r\n") && forgeHead.MatchString(pr.Head.SHA)
}

func (f *forgeBroker) finishMerge(entry forgeEntry, outcome, actualBase string) (forgeReceipt, string) {
	entry.State, entry.ActualBase = outcome, actualBase
	if err := f.save(entry); err != nil {
		return forgeReceipt{}, "forge_unavailable"
	}
	receipt, err := f.writeReceipt(entry)
	if err != nil {
		return forgeReceipt{}, "forge_unavailable"
	}
	return receipt, ""
}

func (f *forgeBroker) mergeAtHead(r *http.Request, token string, entry forgeEntry, pr mergePull, valid bool) (forgeReceipt, string) {
	o := entry.Operation
	if !valid {
		return forgeReceipt{}, "forge_unavailable"
	}
	if !strings.EqualFold(pr.User.Login, o.Author) {
		return forgeReceipt{}, "permission_error"
	}
	if pr.Base.Ref != o.Base {
		return f.finishMerge(entry, forgeIncident, pr.Base.Ref)
	}
	if pr.Head.SHA != o.Head {
		return forgeReceipt{}, "head_changed"
	}
	if *pr.Merged {
		return f.finishMerge(entry, forgeObserved, "")
	}
	if pr.State != "open" || r.Context().Err() != nil || !f.ownerForgeScope(r, o, true) {
		return forgeReceipt{}, "permission_error"
	}
	entry.State = forgeSent
	if f.save(entry) != nil {
		return forgeReceipt{}, "forge_unavailable"
	}
	ctx := context.WithoutCancel(r.Context())
	entry.State = f.putMerge(ctx, token, o)
	if f.save(entry) != nil {
		return forgeReceipt{}, "forge_unavailable"
	}
	return f.observeMerge(ctx, token, entry)
}

func (f *forgeBroker) putMerge(ctx context.Context, token string, o forgeOperation) string {
	body, _ := json.Marshal(map[string]string{"sha": o.Head, "merge_method": o.Method})
	res, err := f.github(ctx, token, http.MethodPut, mergePath(o)+"/merge", body)
	if err != nil {
		return forgeSent
	}
	defer res.Body.Close()
	var reply struct {
		Merged  bool   `json:"merged"`
		Message string `json:"message"`
	}
	parsed := readBoundedJSON(res.Body, 1<<20, &reply) == nil
	switch {
	case res.StatusCode == 200 && parsed && reply.Merged:
		return mergeAccepted
	case res.StatusCode >= 400 && res.StatusCode < 500:
		message := strings.ToLower(reply.Message)
		if parsed && (strings.Contains(message, "approving review") || strings.Contains(message, "review required")) {
			return mergeReview
		}
		return forgeRejected
	default:
		return forgeSent
	}
}

func (f *forgeBroker) observeMerge(ctx context.Context, token string, entry forgeEntry) (forgeReceipt, string) {
	o := entry.Operation
	pr, valid := f.readMergePull(ctx, token, o)
	if valid && pr.Base.Ref != o.Base {
		return f.finishMerge(entry, forgeIncident, pr.Base.Ref)
	}
	outcome := forgeUnknown
	if valid && pr.Head.SHA == o.Head && strings.EqualFold(pr.User.Login, o.Author) {
		if *pr.Merged {
			outcome = forgeObserved
			if entry.State == mergeAccepted {
				outcome = forgeDone
			}
		} else if pr.State == "open" {
			switch entry.State {
			case forgeRejected:
				outcome = forgeNotDone
			case mergeReview:
				outcome = forgeWaiting
			}
		}
	}
	if outcome == forgeUnknown {
		// Keep the write evidence for later reconciliation; never resend it.
		entry.Evidence = entry.State
	}
	return f.finishMerge(entry, outcome, "")
}

func (f *forgeBroker) recoverMerge(r *http.Request, o forgeOperation, action string) (receipt forgeReceipt, refusal string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if !f.ownerForgeScope(r, o, false) {
		return forgeReceipt{}, "permission_error"
	}
	var entry forgeEntry
	if err := f.readEntry(o.ledgerName(), &entry); errors.Is(err, os.ErrNotExist) {
		return forgeReceipt{}, "operation_not_found"
	} else if err != nil {
		return forgeReceipt{}, "forge_unavailable"
	}
	if entry.Operation.Kind != o.Kind || entry.Operation.Thread != o.Thread {
		return forgeReceipt{}, "operation_not_found"
	}
	if entry.final() && entry.State != forgeUnknown {
		return f.finishMerge(entry, entry.State, entry.ActualBase)
	}
	if action == "close" {
		return f.finishMerge(entry, forgeClosed, "")
	}
	if entry.State == forgeUnknown {
		entry.State = entry.Evidence
	}
	err := f.withAppToken(r.Context(), o.Repository, o.Kind, func(token string) error {
		receipt, refusal = f.observeMerge(r.Context(), token, entry)
		return nil
	})
	if err != nil {
		return forgeReceipt{}, "forge_unavailable"
	}
	return receipt, refusal
}
