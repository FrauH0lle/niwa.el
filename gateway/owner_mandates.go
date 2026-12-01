package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"time"
)

const ownerAdmissionFile = "live-admission.json"

var ownerBuildID = regexp.MustCompile(`^[A-Za-z0-9._:+-]{1,128}$`)

type ownerAdmission struct {
	Build        string `json:"build"`
	ViewerOrigin string `json:"viewer_origin"`
	Device       string `json:"device"`
	Browser      string `json:"browser"`
	Result       string `json:"result"`
}

func mandateIsolated(isolation string) bool {
	return isolation == "container" || isolation == "separate_user"
}

func (d *ownerDevices) mandateSupport() *ownerDeviceError {
	unsupported := func(message string) *ownerDeviceError {
		return &ownerDeviceError{403, "mandate_unsupported", message}
	}
	h := d.heartbeat()
	if !mandateIsolated(h.Isolation) {
		return unsupported("mandates require an isolated gateway")
	}
	if h.ForgeSocket == "" || !h.Routes["forge"].Up {
		return unsupported("mandates require an available forge route")
	}
	if len(d.registry.Keys) == 0 {
		return unsupported("mandates require an active enrolled device")
	}
	origin, err := url.Parse(d.config.ViewerOrigin)
	if !ownerBuildID.MatchString(d.config.Build) || err != nil || origin.Scheme != "https" || origin.Hostname() == "" ||
		origin.User != nil || len(d.config.ViewerOrigin) > 255 || d.config.ViewerOrigin != "https://"+origin.Host {
		return unsupported("configure the deployment build and HTTPS viewer origin")
	}
	var record ownerAdmission
	if readBrokerJSON(filepath.Join(filepath.Dir(d.path), ownerAdmissionFile), &record) != nil ||
		record.Result != "pass" || record.Device == "" || record.Browser == "" ||
		record.Build != d.config.Build || record.ViewerOrigin != d.config.ViewerOrigin {
		return unsupported("a passing live-admission record for this build and viewer origin is required")
	}
	return nil
}

type storedMandate struct {
	Payload string `json:"payload"`
	Signer  string `json:"signer"`
	Proof   string `json:"proof"`
	State   string `json:"state,omitempty"`
}

func (d *ownerDevices) loadMandate(id string) (ownerApproval, storedMandate, *ownerDeviceError) {
	var saved storedMandate
	err := readBrokerJSON(d.mandatePath(id), &saved)
	if errors.Is(err, os.ErrNotExist) {
		return ownerApproval{}, saved, nil
	}
	m, ok := parseOwnerApproval([]byte(saved.Payload))
	if err != nil || !ok || m.Kind != "mandate" || m.MandateID != id || m.Host != d.registry.Host ||
		(saved.State != "" && saved.State != "paused" && saved.State != "revoked") ||
		!verifyOwnerApproval(saved.Signer, saved.Payload, saved.Proof) {
		return ownerApproval{}, saved, ownerUnavailable
	}
	return m, saved, nil
}

func (d *ownerDevices) saveMandate(id string, saved storedMandate) *ownerDeviceError {
	if writeJSON(filepath.Dir(d.path), d.mandatePath(id), saved) != nil {
		d.failed = true // An unsuccessful sync may still have installed the state.
		return ownerUnavailable
	}
	return nil
}

func (d *ownerDevices) matchesDeployment(p ownerApproval) bool {
	return p.Build == d.config.Build && p.ViewerOrigin == d.config.ViewerOrigin
}

func (d *ownerDevices) activeMandate(p ownerApproval, saved storedMandate, now time.Time) bool {
	return p.ExpiresAt > now.Unix() && d.matchesDeployment(p) && slices.Contains(d.registry.Keys, saved.Signer)
}

// The carrier holds the device lock over checks, durable state changes and challenge invalidation.
func (d *ownerDevices) mandateAction(req ownerDeviceRequest, now time.Time) (any, *ownerDeviceError) {
	var target struct {
		ID      string `json:"mandateId"`
		Version int64  `json:"version"`
	}
	decoder := json.NewDecoder(bytes.NewReader(req.Payload))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&target) != nil || !ownerID.MatchString(target.ID) || target.Version < 1 || target.Version > ownerSafeInteger {
		return nil, ownerInvalid
	}
	m, saved, failure := d.loadMandate(target.ID)
	if failure != nil {
		return nil, failure
	}
	if target.Version != m.Version || saved.State == "revoked" && req.Action != "mandate-revoke" {
		return nil, ownerApprovalRefused
	}
	state := ""
	switch req.Action {
	case "mandate-status", "mandate-resume":
		if failure := d.mandateSupport(); failure != nil {
			return nil, failure
		}
		if !d.activeMandate(m, saved, now) || req.Action == "mandate-status" && saved.State != "" {
			return nil, ownerApprovalRefused
		}
		if m.Operation == forgeDispatch {
			if failure := d.checkDispatchCard(m); failure != nil {
				return nil, failure
			}
		}
		if req.Action == "mandate-status" {
			return map[string]string{"payload": saved.Payload}, nil
		}
	case "mandate-pause", "mandate-revoke":
		state = "paused"
		if req.Action == "mandate-revoke" {
			state = "revoked"
		}
		for nonce, c := range d.approvals {
			if c.mandateID == target.ID {
				delete(d.approvals, nonce)
			}
		}
	}
	if saved.State == state {
		return nil, nil
	}
	saved.State = state
	return nil, d.saveMandate(target.ID, saved)
}
