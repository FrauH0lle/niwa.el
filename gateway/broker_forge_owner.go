package main

import (
	"encoding/json"
	"errors"
	"net/http"
	"slices"
	"strings"
	"time"
)

type ownerForgeRequest struct {
	Schema     int    `json:"schema"`
	ID         string `json:"operation_id"`
	Repository string `json:"repository"`
	Thread     string `json:"thread"`
	Action     string `json:"action,omitempty"`
	Payload    string `json:"payload,omitempty"`
	Signer     string `json:"signer,omitempty"`
	Proof      string `json:"proof,omitempty"`
}

func (r *ownerForgeRequest) UnmarshalJSON(data []byte) error {
	var fields brokerObject
	if err := json.Unmarshal(data, &fields); err != nil {
		return err
	}
	for key := range fields {
		switch key {
		case "schema", "operation_id", "repository", "thread", "action", "payload", "signer", "proof":
		default:
			return errors.New("invalid owner forge request")
		}
	}
	type request ownerForgeRequest
	return json.Unmarshal(data, (*request)(r))
}

func (d *ownerDevices) authorizeForge(req ownerForgeRequest, p ownerApproval, now time.Time) bool {
	c := d.approvals[p.Challenge]
	return !d.failed && p.Host == d.registry.Host && c.payload == req.Payload && c.expires.After(now) &&
		slices.Contains(d.registry.Keys, req.Signer) && verifyOwnerApproval(req.Signer, req.Payload, req.Proof) &&
		d.mandateSupport() == nil && d.checkApproval(p, now) == nil
}

func (r ownerForgeRequest) validStandingIntent(p ownerApproval) bool {
	return r.Signer == "" && r.Proof == "" && p.Host == "" && p.Challenge == "" && p.Build == "" && p.ViewerOrigin == ""
}

// Hold the registry lock through the durable intent and write so pause cannot race them.
func (f *forgeBroker) ownerWrite(r *http.Request, req ownerForgeRequest, p ownerApproval, o forgeOperation, start func(*standingUse)) string {
	d := f.owners.Load()
	if d == nil {
		return "permission_error"
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	scope, ok := f.ownerWriteScope(r, o, true)
	if r.Context().Err() != nil || !ok {
		return "permission_error"
	}
	now := f.broker.now()
	var use *standingUse
	if req.Action == forgeStandingAction {
		if !req.validStandingIntent(p) || p.ExpiresAt <= now.Unix() || d.failed || d.mandateSupport() != nil {
			return "permission_error"
		}
		var refusal string
		use, refusal = f.authorizeStanding(d, p, scope, now)
		if refusal != "" {
			return refusal
		}
	} else if !d.authorizeForge(req, p, now) {
		return "permission_error"
	}
	if start != nil {
		if use != nil {
			latest, ok := f.ownerWriteScope(r, o, true)
			if !ok || r.Context().Err() != nil || latest.InboxEntryID != scope.InboxEntryID ||
				latest.MandateID != scope.MandateID || latest.MandateVersion != scope.MandateVersion {
				return "permission_error"
			}
		} else {
			delete(d.approvals, p.Challenge)
		}
		start(use)
	}
	return ""
}

func (f *forgeBroker) ownerForgeScope(r *http.Request, o forgeOperation, writing bool) bool {
	_, ok := f.ownerWriteScope(r, o, writing)
	return ok
}

func (f *forgeBroker) ownerWriteScope(r *http.Request, o forgeOperation, writing bool) (forgeScope, bool) {
	s, ok := f.grantScope(r.Header.Get("X-Niwa-Run"))
	repoMatches := s.Repository == o.Repository || o.Kind == forgeDispatch && strings.EqualFold(s.Repository, o.Repository)
	return s, len(r.Header.Values("X-Niwa-Run")) == 1 && ok && repoMatches && s.Thread == o.Thread &&
		s.Instance == o.Instance && s.Destination == f.destination(o.Instance) &&
		slices.Equal(s.Operations, []string{o.Kind}) && s.Branch == "" && s.Lease == "" &&
		(!writing || s.Head == o.Head) && (writing || s.Head == "" || s.Head == o.Head)
}
