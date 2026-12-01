package main

import (
	"encoding/json"
	"errors"
	"net/http"
	"slices"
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

// checkOwnerWrite verifies consent before a read; startOwnerWrite consumes it
// while holding the registry lock through the write so pause cannot race it.
func (f *forgeBroker) checkOwnerWrite(req ownerForgeRequest, p ownerApproval) bool {
	d := f.owners.Load()
	if d == nil {
		return false
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.authorizeForge(req, p, f.broker.now())
}

func (f *forgeBroker) startOwnerWrite(req ownerForgeRequest, p ownerApproval, start func()) bool {
	d := f.owners.Load()
	if d == nil {
		return false
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if !d.authorizeForge(req, p, f.broker.now()) {
		return false
	}
	delete(d.approvals, p.Challenge)
	start()
	return true
}

func (f *forgeBroker) ownerForgeScope(r *http.Request, o forgeOperation, writing bool) bool {
	s, ok := f.grantScope(r.Header.Get("X-Niwa-Run"))
	return len(r.Header.Values("X-Niwa-Run")) == 1 && ok && s.Repository == o.Repository && s.Thread == o.Thread &&
		slices.Equal(s.Operations, []string{o.Kind}) && s.Branch == "" && s.Lease == "" &&
		(!writing || s.Head == o.Head) && (writing || s.Head == "" || s.Head == o.Head)
}
