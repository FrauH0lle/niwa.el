package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"
)

const (
	ownerApprovalPrefix = "niwa-owner-approval-v1\n"
	ownerMandatePrefix  = "mandate-"
	ownerApprovalTTL    = 5 * time.Minute
	ownerPayloadLimit   = 4096
	ownerSafeInteger    = 1<<53 - 1
)

var (
	ownerID              = regexp.MustCompile(`^[A-Za-z0-9_-]{1,128}$`)
	ownerRepository      = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9-]{0,38}/[A-Za-z0-9_-][A-Za-z0-9_.-]{0,99}$`)
	ownerAuthor          = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9-]{0,38}(\[bot\])?$`)
	ownerThread          = regexp.MustCompile(`^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$`)
	ownerRef             = regexp.MustCompile(`^[A-Za-z0-9_-][A-Za-z0-9_.-]*(/[A-Za-z0-9_-][A-Za-z0-9_.-]*)*$`)
	ownerWorkflow        = regexp.MustCompile(`^[A-Za-z0-9_-][A-Za-z0-9_.-]{0,123}\.ya?ml$`)
	ownerInput           = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_-]{0,63}$`)
	ownerInputText       = regexp.MustCompile(`^[ -~]{0,256}$`)
	ownerApprovalRefused = &ownerDeviceError{403, "approval_refused", "expired, superseded or invalid owner approval"}
)

type ownerApproval struct {
	Kind       string          `json:"kind"`
	Host       string          `json:"host,omitempty"`
	Challenge  string          `json:"challenge,omitempty"`
	MandateID  string          `json:"mandateId"`
	Version    int64           `json:"version"`
	Repository string          `json:"repository"`
	Thread     string          `json:"thread"`
	Operation  string          `json:"operation"`
	ExpiresAt  int64           `json:"expiresAt"`
	Base       string          `json:"base,omitempty"`
	Method     string          `json:"method,omitempty"`
	Authors    []string        `json:"authors,omitempty"`
	Author     string          `json:"author,omitempty"`
	PR         int64           `json:"pr,omitempty"`
	Head       string          `json:"head,omitempty"`
	Workflow   string          `json:"workflow,omitempty"`
	Ref        string          `json:"ref,omitempty"`
	RefKind    string          `json:"refKind,omitempty"`
	Inputs     *map[string]any `json:"inputs,omitempty"`
}

type ownerApprovalChallenge struct {
	payload string
	expires time.Time
}

type signedOwnerApproval struct {
	Payload string `json:"payload"`
	Signer  string `json:"signer"`
	Proof   string `json:"proof"`
}

func validOwnerRef(ref string) bool {
	return len(ref) <= 128 && ownerRef.MatchString(ref) && !strings.Contains(ref, "..") &&
		!strings.HasSuffix(ref, ".") && !strings.HasSuffix(ref, ".lock") && !strings.Contains(ref, ".lock/")
}

func parseOwnerApproval(data []byte) (ownerApproval, bool) {
	var p ownerApproval
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	decoder.UseNumber()
	if len(data) > ownerPayloadLimit || decoder.Decode(&p) != nil ||
		(p.Kind != "mandate" && p.Kind != "approval") || !ownerID.MatchString(p.MandateID) ||
		p.Version < 1 || p.Version > ownerSafeInteger || !ownerRepository.MatchString(p.Repository) ||
		len(p.Thread) > 128 || !ownerThread.MatchString(p.Thread) || p.ExpiresAt < 1 || p.ExpiresAt > 253402300799 {
		return p, false
	}
	switch p.Operation {
	case "merge":
		if p.Workflow != "" || p.Ref != "" || p.RefKind != "" || p.Inputs != nil || !validOwnerRef(p.Base) ||
			(p.Method != "merge" && p.Method != "squash" && p.Method != "rebase") {
			return p, false
		}
		if p.Kind == "approval" {
			return p, len(p.Authors) == 0 && ownerAuthor.MatchString(p.Author) &&
				p.PR > 0 && p.PR <= ownerSafeInteger && forgeHead.MatchString(p.Head)
		}
		if p.Author != "" || p.PR != 0 || p.Head != "" || len(p.Authors) == 0 || len(p.Authors) > 16 {
			return p, false
		}
		for _, author := range p.Authors {
			if !ownerAuthor.MatchString(author) {
				return p, false
			}
		}
		return p, true
	case "dispatch":
		if p.Base != "" || p.Method != "" || len(p.Authors) != 0 || p.Author != "" || p.PR != 0 || p.Head != "" ||
			!ownerWorkflow.MatchString(p.Workflow) || !validOwnerRef(p.Ref) ||
			(p.RefKind != "branch" && p.RefKind != "tag") || p.Inputs == nil || len(*p.Inputs) > 10 {
			return p, false
		}
		for key, value := range *p.Inputs {
			if !ownerInput.MatchString(key) || key == "niwa_op" {
				return p, false
			}
			switch value := value.(type) {
			case bool:
			case string:
				if !ownerInputText.MatchString(value) {
					return p, false
				}
			case json.Number:
				n, err := value.Int64()
				if err != nil || n < -ownerSafeInteger || n > ownerSafeInteger {
					return p, false
				}
				(*p.Inputs)[key] = n
			default:
				return p, false
			}
		}
		return p, true
	}
	return p, false
}

func verifyOwnerApproval(signer, payload, proof string) bool {
	return verifyOwnerSignature(signer, proof, []byte(ownerApprovalPrefix+payload))
}

func (d *ownerDevices) mandatePath(id string) string {
	return filepath.Join(filepath.Dir(d.path), fmt.Sprintf("%s%x.json", ownerMandatePrefix, sha256.Sum256([]byte(id))))
}

// The carrier holds the registry lock from checking the version through consuming the challenge.
func (d *ownerDevices) checkApproval(p ownerApproval, now time.Time) *ownerDeviceError {
	if p.ExpiresAt <= now.Unix() || len(d.registry.Keys) == 0 {
		return ownerApprovalRefused
	}
	var signed signedOwnerApproval
	err := readBrokerJSON(d.mandatePath(p.MandateID), &signed)
	if errors.Is(err, os.ErrNotExist) && p.Kind == "mandate" {
		return nil
	}
	if errors.Is(err, os.ErrNotExist) {
		return ownerApprovalRefused
	}
	m, ok := parseOwnerApproval([]byte(signed.Payload))
	if err != nil || !ok || m.Kind != "mandate" || m.MandateID != p.MandateID || m.Host != d.registry.Host ||
		!verifyOwnerApproval(signed.Signer, signed.Payload, signed.Proof) {
		return ownerUnavailable
	}
	if p.Kind == "mandate" && p.Version > m.Version {
		return nil
	}
	if p.Kind == "approval" && p.Version == m.Version && p.ExpiresAt <= m.ExpiresAt &&
		slices.Contains(d.registry.Keys, signed.Signer) && p.Repository == m.Repository && p.Thread == m.Thread && p.Operation == m.Operation {
		switch p.Operation {
		case "merge":
			if p.Base == m.Base && p.Method == m.Method && slices.Contains(m.Authors, p.Author) {
				return nil
			}
		case "dispatch":
			if p.Workflow == m.Workflow && p.Ref == m.Ref && p.RefKind == m.RefKind &&
				bytes.Equal(ownerInputJSON(p), ownerInputJSON(m)) {
				return nil
			}
		}
	}
	return ownerApprovalRefused
}

func ownerInputJSON(p ownerApproval) []byte {
	b, _ := json.Marshal(p.Inputs)
	return b
}

func (d *ownerDevices) prepareApproval(data []byte, now time.Time) (any, *ownerDeviceError) {
	p, ok := parseOwnerApproval(data)
	if !ok || p.Host != "" || p.Challenge != "" {
		return nil, ownerInvalid
	}
	until := now.Add(ownerApprovalTTL)
	if p.Kind == "approval" && p.ExpiresAt > until.Unix() {
		return nil, ownerInvalid
	}
	if failure := d.checkApproval(p, now); failure != nil {
		return nil, failure
	}
	for nonce, c := range d.approvals {
		if !c.expires.After(now) {
			delete(d.approvals, nonce)
		}
	}
	if len(d.approvals) >= ownerDeviceLimit {
		return nil, ownerLimit
	}
	p.Host, p.Challenge = d.registry.Host, ownerRandom(32)
	wire, err := json.Marshal(p)
	if err != nil || len(wire) > ownerPayloadLimit {
		return nil, ownerInvalid
	}
	payload := string(wire)
	d.approvals[p.Challenge] = ownerApprovalChallenge{payload, until}
	return map[string]string{"payload": payload}, nil
}

func (d *ownerDevices) submitApproval(req ownerDeviceRequest, now time.Time) *ownerDeviceError {
	var payload string
	if json.Unmarshal(req.Payload, &payload) != nil {
		return ownerInvalid
	}
	p, ok := parseOwnerApproval([]byte(payload))
	c := d.approvals[p.Challenge]
	if !ok || p.Host != d.registry.Host || c.payload != payload || !c.expires.After(now) ||
		!slices.Contains(d.registry.Keys, req.Signer) || !verifyOwnerApproval(req.Signer, payload, req.Proof) {
		return ownerApprovalRefused
	}
	if failure := d.checkApproval(p, now); failure != nil {
		return failure
	}
	delete(d.approvals, p.Challenge)
	if p.Kind == "mandate" {
		signed := signedOwnerApproval{payload, req.Signer, req.Proof}
		if err := writeJSON(filepath.Dir(d.path), d.mandatePath(p.MandateID), signed); err != nil {
			d.failed = true // An unsuccessful sync may still have installed the new version.
			return ownerUnavailable
		}
	}
	return nil
}
