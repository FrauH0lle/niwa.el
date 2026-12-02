package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const (
	forgePrepared = "prepared"
	forgeSent     = "may_have_sent"
	forgeRejected = "rejected"
	forgeDone     = "done"
	forgeNotDone  = "not_done"
	forgeUnknown  = "outcome_unknown"
	forgeWaiting  = "waiting_review"
	forgeObserved = "observed"
	forgeIncident = "incident"
	forgeClosed   = "closed"
	// forgeCollision: an unapproved edit collided with the write; the edit's text is in place.
	forgeCollision = "collision"
	// pushWorkflowScope is the forge refusing a workflow file change for lack of the workflow scope.
	pushWorkflowScope = "workflow-scope"
	// collisionRestored and collisionKept say whose text a collision left in place.
	collisionRestored = "restored"
	collisionKept     = "kept"
)

type forgeEntry struct {
	Operation   forgeOperation         `json:"operation"`
	Fingerprint string                 `json:"fingerprint"`
	State       string                 `json:"state"`
	Destination string                 `json:"destination,omitempty"`
	Reason      string                 `json:"reason,omitempty"` // a bounded rejection code
	ActualBase  string                 `json:"actual_base,omitempty"`
	Evidence    string                 `json:"evidence,omitempty"`
	Dispatch    *forgeDispatchEvidence `json:"dispatch,omitempty"`
	Standing    *standingUse           `json:"standing,omitempty"`
}

type forgeDispatchEvidence struct {
	Started    time.Time `json:"started"`
	Actor      string    `json:"actor"`
	RunID      int64     `json:"run_id,omitempty"`
	Candidates []int64   `json:"candidate_runs,omitempty"`
}

type forgeReceipt struct {
	Schema     int     `json:"schema"`
	ID         string  `json:"operation_id"`
	Kind       string  `json:"kind"`
	Instance   string  `json:"instance,omitempty"`
	Repository string  `json:"repository"`
	Thread     string  `json:"thread"`
	Outcome    string  `json:"outcome"`
	Reason     string  `json:"reason,omitempty"`
	ActualBase string  `json:"actual_base,omitempty"`
	RunID      int64   `json:"run_id,omitempty"`
	Candidates []int64 `json:"candidate_runs,omitempty"`
}

func forgeDigest(content string) string { return fmt.Sprintf("%x", sha256.Sum256([]byte(content))) }

// scope keeps github's ledger and receipt names; other instances use <instance>:<path>.
func (o forgeOperation) scope() string {
	if o.Instance == "" {
		return o.Repository
	}
	return o.Instance + ":" + o.Repository
}

func (o forgeOperation) receiptName() string {
	return forgeDigest(o.scope()+"\n"+o.ID) + ".json"
}

func forgeLedgerPrefix(repo string) string { return "forge-" + forgeDigest(repo) + "-" }
func (o forgeOperation) ledgerName() string {
	return forgeLedgerPrefix(o.scope()) + o.receiptName()
}

func (e forgeEntry) final() bool {
	switch e.State {
	case forgeDone, forgeNotDone, forgeUnknown, forgeWaiting, forgeObserved, forgeIncident, forgeClosed, forgeCollision:
		return true
	}
	return false
}

func (f *forgeBroker) readEntry(name string, e *forgeEntry) error {
	if err := readBrokerJSONLimit(filepath.Join(f.ledger, name), 2*forgeLimit, e); err != nil {
		return err
	}
	content, _ := json.Marshal(e.Operation)
	if !e.Operation.valid() || e.Operation.ledgerName() != name || e.Fingerprint != forgeDigest(string(content)) ||
		(e.Operation.Instance == "") != (e.Destination == "") ||
		(e.Reason != "" && e.Reason != pushWorkflowScope && e.Reason != collisionRestored && e.Reason != collisionKept) ||
		(!e.final() && e.State != forgePrepared && e.State != forgeSent && e.State != forgeRejected &&
			!(e.Operation.Kind == "merge" && (e.State == mergeAccepted || e.State == mergeReview))) {
		return errors.New("invalid forge ledger entry")
	}
	if e.Operation.Kind == forgeDispatch && (e.Dispatch == nil || e.Dispatch.Started.IsZero() || !validDispatchActor(e.Operation.Instance, e.Dispatch.Actor) ||
		(e.State == forgeDone) != (e.Dispatch.RunID > 0) || len(e.Dispatch.Candidates) > dispatchRunLimit) {
		return errors.New("invalid dispatch evidence")
	}
	if s := e.Standing; s != nil && (!validDigest(s.EntryID) || !ownerID.MatchString(s.MandateID) || s.At.IsZero() ||
		(e.Operation.Kind != "merge" && e.Operation.Kind != forgeDispatch)) {
		return errors.New("invalid standing authorization evidence")
	}
	return nil
}

func (f *forgeBroker) save(e forgeEntry) error {
	return writeJSON(f.ledger, filepath.Join(f.ledger, e.Operation.ledgerName()), e)
}

func (f *forgeBroker) writeReceipt(e forgeEntry) (forgeReceipt, error) {
	o := e.Operation
	r := forgeReceipt{Schema: schema, ID: o.ID, Kind: o.Kind, Instance: o.Instance, Repository: o.Repository, Thread: o.Thread,
		Outcome: e.State, Reason: e.Reason, ActualBase: e.ActualBase}
	if e.Dispatch != nil {
		r.RunID, r.Candidates = e.Dispatch.RunID, e.Dispatch.Candidates
	}
	return r, writeJSONMode(f.receipts, filepath.Join(f.receipts, o.receiptName()), r, 0640)
}

func (f *forgeBroker) finish(e forgeEntry, observed string) (forgeReceipt, error) {
	knownNotSent := e.State == forgePrepared || e.State == forgeRejected
	e.State = forgeUnknown
	if observed == forgeDone || (observed == forgeNotDone && knownNotSent) {
		e.State = observed
	}
	if err := f.save(e); err != nil {
		return forgeReceipt{}, err
	}
	return f.writeReceipt(e)
}

func (f *forgeBroker) clearPending(ctx context.Context, o forgeOperation) (held bool, err error) {
	// shortcut: scan this repository's ledger; index pending threads when retention makes scans costly.
	entries, err := os.ReadDir(f.ledger)
	if err != nil {
		return false, err
	}
	for _, entry := range entries {
		if !strings.HasPrefix(entry.Name(), forgeLedgerPrefix(o.scope())) {
			continue
		}
		var prior forgeEntry
		if err := f.readEntry(entry.Name(), &prior); err != nil {
			return false, err
		}
		if prior.Operation.Thread != o.Thread {
			continue
		}
		if !prior.final() {
			if prior.Operation.Kind == forgeDispatch {
				return true, nil
			}
			// Never reconcile against a different server than the one the intent was bound to.
			if !f.permits(prior.Operation) || prior.Destination != f.destination(prior.Operation.Instance) {
				return true, nil
			}
			r, err := f.finish(prior, f.observe(ctx, prior.Operation))
			if err != nil {
				return false, err
			}
			prior.State = r.Outcome
		}
		held = held || prior.State == forgeUnknown || prior.State == forgeIncident
	}
	return held, nil
}

// knownNotSent adapts a write that reports only whether it is known not to have landed.
func knownNotSent(send func(context.Context, forgeOperation) bool) func(context.Context, forgeOperation) string {
	return func(ctx context.Context, o forgeOperation) string {
		if send(ctx, o) {
			return forgeRejected
		}
		return ""
	}
}

// send returns forgeRejected, a final state, or "" to observe; nil is a push receipt lookup.
func (f *forgeBroker) perform(ctx context.Context, nonce string, o forgeOperation, content []byte, send func(context.Context, forgeOperation) string) (forgeReceipt, string) {
	unavailable := "forge_unavailable"
	result := func(receipt forgeReceipt, err error) (forgeReceipt, string) {
		if err != nil {
			return forgeReceipt{}, unavailable
		}
		return receipt, ""
	}
	fingerprint := forgeDigest(string(content))
	var entry forgeEntry
	switch err := f.readEntry(o.ledgerName(), &entry); {
	case err == nil:
		if entry.Fingerprint != fingerprint {
			return forgeReceipt{}, "operation_conflict"
		}
		if entry.final() {
			return result(f.writeReceipt(entry))
		}
		if entry.Destination != f.destination(o.Instance) {
			return forgeReceipt{}, "thread_held"
		}
		return result(f.finish(entry, f.observe(context.WithoutCancel(ctx), o)))
	case !errors.Is(err, os.ErrNotExist):
		return forgeReceipt{}, unavailable
	}
	// Git may stop at the advertisement when the approved ref is already present.
	if send == nil && (o.Kind != forgePush || f.observe(ctx, o) != forgeDone) {
		return forgeReceipt{}, "operation_not_found"
	}
	held, err := f.clearPending(context.WithoutCancel(ctx), o)
	if err != nil {
		return forgeReceipt{}, unavailable
	}
	if held {
		return forgeReceipt{}, "thread_held"
	}
	if ctx.Err() != nil || !f.allows(nonce, o) {
		return forgeReceipt{}, "permission_error"
	}
	entry = forgeEntry{Operation: o, Fingerprint: fingerprint, State: forgePrepared, Destination: f.destination(o.Instance)}
	if send == nil {
		return result(f.finish(entry, forgeDone))
	}
	if f.save(entry) != nil {
		return forgeReceipt{}, unavailable
	}
	observation := f.observe(context.WithoutCancel(ctx), o)
	if observation != forgeNotDone {
		return result(f.finish(entry, observation))
	}
	entry.State = forgeSent
	if f.save(entry) != nil {
		return forgeReceipt{}, unavailable
	}
	if ctx.Err() != nil || !f.allows(nonce, o) {
		entry.State = forgePrepared
		if _, err := f.finish(entry, observation); err != nil {
			return forgeReceipt{}, unavailable
		}
		return forgeReceipt{}, "permission_error"
	}
	outcome, reason, _ := strings.Cut(send(ctx, o), ":")
	switch outcome {
	case forgeRejected:
		entry.State, entry.Reason = forgeRejected, reason
		if f.save(entry) != nil {
			return forgeReceipt{}, unavailable
		}
	case forgeCollision, forgeUnknown:
		// Never resent: the owner decides after a collision.
		entry.State, entry.Reason = outcome, reason
		if f.save(entry) != nil {
			return forgeReceipt{}, unavailable
		}
		return result(f.writeReceipt(entry))
	}
	return result(f.finish(entry, f.observe(context.WithoutCancel(ctx), o)))
}

func (f *forgeBroker) prune() {
	if !f.mu.TryLock() {
		return
	}
	defer f.mu.Unlock()
	now := f.broker.now()
	if now.Before(f.nextPrune) {
		return
	}
	f.nextPrune = now.Add(hostWindow / 24)
	entries, err := os.ReadDir(f.receipts)
	if err != nil {
		return
	}
	for _, entry := range entries {
		if digest, ok := strings.CutSuffix(entry.Name(), ".json"); ok && validDigest(digest) {
			if info, err := entry.Info(); err == nil && info.Mode().IsRegular() && !info.ModTime().Add(statusLifetime).After(now) {
				os.Remove(filepath.Join(f.receipts, entry.Name()))
			}
		}
	}
}
