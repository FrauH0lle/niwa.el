package main

import (
	"context"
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

func mergeThread(instance, repo string, pr int64) string {
	if instance != "" {
		return fmt.Sprintf("%s:%s/merge_requests/%d", instance, repo, pr)
	}
	return fmt.Sprintf("github:%s/pull/%d", repo, pr)
}

func (f *forgeBroker) serveMerge(w http.ResponseWriter, r *http.Request) {
	var req ownerForgeRequest
	err := readBoundedJSON(r.Body, ownerPayloadLimit*2, &req)
	instance := threadInstance(req.Thread)
	if err != nil || req.Schema != schema || !allowanceName.MatchString(req.ID) || strings.ToLower(req.Repository) != req.Repository ||
		!(forgeOperation{Instance: instance}).validRepo(req.Repository) || !validForgeThread(instance, req.Thread, req.Repository) {
		modelError(w, 400, "invalid_request_error", "invalid merge operation")
		return
	}
	o := forgeOperation{Schema: req.Schema, ID: req.ID, Kind: "merge", Instance: instance, Repository: req.Repository, Thread: req.Thread}
	if !f.applyConfigured(instance, o.Repository) {
		writeForgeResult(w, forgeReceipt{}, "permission_error")
		return
	}
	var receipt forgeReceipt
	var refusal string
	var issue error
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
			!f.boundTo(p, instance) || !o.valid() {
			writeForgeResult(w, forgeReceipt{}, "permission_error")
			return
		}
		receipt, refusal, issue = f.performMerge(r, req, o, p)
	} else {
		modelError(w, 400, "invalid_request_error", "invalid merge action")
		return
	}
	if issue != nil {
		writeForgeIssue(w, issue) // nothing was sent; the issue names its fix
		return
	}
	writeForgeResult(w, receipt, refusal)
}

func (f *forgeBroker) performMerge(r *http.Request, req ownerForgeRequest, o forgeOperation, p ownerApproval) (receipt forgeReceipt, refusal string, issue error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if refusal := f.ownerWrite(r, req, p, o, nil); refusal != "" {
		return forgeReceipt{}, refusal, nil
	}
	var entry forgeEntry
	if err := f.readEntry(o.ledgerName(), &entry); !errors.Is(err, os.ErrNotExist) {
		if err != nil {
			return forgeReceipt{}, "forge_unavailable", nil
		}
		return forgeReceipt{}, "operation_conflict", nil
	}
	if held, err := f.clearPending(r.Context(), o); err != nil {
		return forgeReceipt{}, "forge_unavailable", nil
	} else if held {
		return forgeReceipt{}, "thread_held", nil
	}
	content, ok := f.operationContent(o)
	if !ok {
		return forgeReceipt{}, "permission_error", nil
	}
	entry = forgeEntry{Operation: o, Fingerprint: forgeDigest(string(content)), Destination: f.destination(o.Instance)}
	a := f.applier(o.Instance)
	err := a.withWriteToken(r.Context(), o.Repository, o.Kind, func(token string) error {
		if err := a.checkMerge(r.Context(), token, o); err != nil {
			return err
		}
		pr, valid := a.readMerge(r.Context(), token, o)
		if denied := f.ownerWrite(r, req, p, o, func(use *standingUse) {
			entry.Standing = use
			receipt, refusal = f.mergeAtHead(r, a, token, entry, pr, valid)
		}); denied != "" {
			refusal = denied
		}
		return nil
	})
	if issue := (forgeAppIssue{}); errors.As(err, &issue) && o.Instance != "" {
		return forgeReceipt{}, "", err
	}
	if err != nil {
		return forgeReceipt{}, "forge_unavailable", nil
	}
	return receipt, refusal, nil
}

// mergePull is the forge-neutral view of a change request the merge path reads.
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

func (f *forgeBroker) mergeAtHead(r *http.Request, a forgeAdapter, token string, entry forgeEntry, pr mergePull, valid bool) (forgeReceipt, string) {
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
	entry.State = a.merge(ctx, token, o)
	if f.save(entry) != nil {
		return forgeReceipt{}, "forge_unavailable"
	}
	return f.observeMerge(ctx, a, token, entry)
}

func (f *forgeBroker) observeMerge(ctx context.Context, a forgeAdapter, token string, entry forgeEntry) (forgeReceipt, string) {
	o := entry.Operation
	pr, valid := a.readMerge(ctx, token, o)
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
	if entry.State == forgeUnknown {
		entry.State = entry.Evidence
	}
	// Never reconcile against a different server than the one the intent was bound to.
	if entry.Destination != f.destination(o.Instance) {
		if action == "close" {
			return f.finishMerge(entry, forgeClosed, "")
		}
		return forgeReceipt{}, "thread_held"
	}
	a := f.applier(o.Instance)
	err := a.withWriteToken(r.Context(), o.Repository, o.Kind, func(token string) error {
		if action == "close" {
			// One read first: a merge that landed on a retargeted branch stays an incident hold.
			outcome, base := forgeClosed, ""
			if pr, valid := a.readMerge(r.Context(), token, entry.Operation); valid && pr.Base.Ref != entry.Operation.Base {
				outcome, base = forgeIncident, pr.Base.Ref
			}
			receipt, refusal = f.finishMerge(entry, outcome, base)
			return nil
		}
		receipt, refusal = f.observeMerge(r.Context(), a, token, entry)
		return nil
	})
	if err != nil && action == "close" {
		return f.finishMerge(entry, forgeClosed, "") // closing never depends on the forge answering
	}
	if err != nil {
		return forgeReceipt{}, "forge_unavailable"
	}
	return receipt, refusal
}
