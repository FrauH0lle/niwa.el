package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"path/filepath"
	"reflect"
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
	ownerGitHubThread    = regexp.MustCompile(`^github:([A-Za-z0-9-]+/[A-Za-z0-9_.-]+)(:|/pull/|/issues/)[1-9][0-9]*$`)
	ownerGitLabThread    = regexp.MustCompile(`^([a-z0-9][a-z0-9.-]*):(.+)/(merge_requests|issues)/[1-9][0-9]*$`)
	ownerGitLabUser      = regexp.MustCompile(`^[1-9][0-9]{0,15}$`)
	ownerRef             = regexp.MustCompile(`^[A-Za-z0-9_-][A-Za-z0-9_.-]*(/[A-Za-z0-9_-][A-Za-z0-9_.-]*)*$`)
	ownerWorkflow        = regexp.MustCompile(`^[A-Za-z0-9_-][A-Za-z0-9_.-]{0,123}\.ya?ml$`)
	ownerInput           = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_-]{0,63}$`)
	ownerInputText       = regexp.MustCompile(`^[ -~]{0,256}$`)
	ownerApprovalRefused = &ownerDeviceError{403, "approval_refused", "expired, superseded or invalid owner approval"}
)

type ownerApproval struct {
	Kind         string               `json:"kind"`
	Format       json.RawMessage      `json:"format,omitempty"`
	Binding      json.RawMessage      `json:"binding,omitempty"`
	Host         string               `json:"host,omitempty"`
	Challenge    string               `json:"challenge,omitempty"`
	Build        string               `json:"build,omitempty"`
	ViewerOrigin string               `json:"viewerOrigin,omitempty"`
	MandateID    string               `json:"mandateId"`
	Version      int64                `json:"version"`
	Repository   string               `json:"repository"`
	Thread       string               `json:"thread"`
	Operation    string               `json:"operation"`
	ExpiresAt    int64                `json:"expiresAt"`
	Base         string               `json:"base,omitempty"`
	Method       string               `json:"method,omitempty"`
	Authors      []string             `json:"authors,omitempty"`
	Author       string               `json:"author,omitempty"`
	PR           int64                `json:"pr,omitempty"`
	Head         string               `json:"head,omitempty"`
	Workflow     string               `json:"workflow,omitempty"`
	Ref          string               `json:"ref,omitempty"`
	RefKind      string               `json:"refKind,omitempty"`
	RefMode      string               `json:"refMode,omitempty"`
	Inputs       *map[string]any      `json:"inputs,omitempty"`
	Workflows    []ownerWorkflowScope `json:"workflows,omitempty"`
	Standing     *ownerStanding       `json:"standing,omitempty"`
}

type ownerApprovalChallenge struct {
	payload, mandateID string
	expires            time.Time
}

func validOwnerRef(ref string) bool {
	return len(ref) <= 128 && ownerRef.MatchString(ref) && !strings.Contains(ref, "..") &&
		!strings.HasSuffix(ref, ".") && !strings.HasSuffix(ref, ".lock") && !strings.Contains(ref, ".lock/")
}

func validOwnerThread(thread, repository string) bool {
	if len(thread) > 128 {
		return false
	}
	m := ownerGitHubThread.FindStringSubmatch(thread)
	return ownerThread.MatchString(thread) || m != nil && strings.EqualFold(m[1], repository)
}

// validGitLabInstance reports whether name can be a GitLab instance; github's names stay reserved.
func validGitLabInstance(name string) bool {
	return sourceName.MatchString(name) && name != defaultSourceName && name != "github.com"
}

// threadInstance returns the GitLab instance a thread key names, or "" for github's and plain threads.
func threadInstance(thread string) string {
	if m := ownerGitLabThread.FindStringSubmatch(thread); m != nil && validGitLabInstance(m[1]) {
		return m[1]
	}
	return ""
}

// validForgeThread checks a repository and its thread key for instance; "" is github.
func validForgeThread(instance, thread, repository string) bool {
	if instance == "" {
		return ownerRepository.MatchString(repository) && validOwnerThread(thread, repository)
	}
	m := ownerGitLabThread.FindStringSubmatch(thread)
	return len(thread) <= 512 && validGitLabInstance(instance) && validGitLabProject(repository) &&
		repository == strings.ToLower(repository) && m != nil && m[1] == instance && strings.EqualFold(m[2], repository)
}

func validMergeAuthor(instance, author string) bool {
	if instance == "" {
		return ownerAuthor.MatchString(author)
	}
	return ownerGitLabUser.MatchString(author) // GitLab matches numeric user IDs, never renameable usernames
}

func validMergeMethod(instance, method string) bool {
	// GitLab's rebase is a separate write that moves the signed head.
	return method == "merge" || method == "squash" || method == "rebase" && instance == ""
}

// forgeBinding returns the GitLab instance and base URL p is bound to; both are empty for github.
// V1 has no format or binding fields: its only possible destination was GitHub.com, so a legacy
// signature never authorizes GitLab. V2 names the destination; approvals inherit github from their mandate.
func (p ownerApproval) forgeBinding() (instance, base string, ok bool) {
	if len(p.Format) == 0 && len(p.Binding) == 0 {
		return "", "", true
	}
	var binding brokerObject
	if !bytes.Equal(p.Format, []byte("2")) || json.Unmarshal(p.Binding, &binding) != nil || len(binding) != 3 {
		return "", "", false
	}
	name, kind, url := binding.text("name"), binding.text("kind"), binding.text("baseUrl")
	if kind == "github" {
		return "", "", p.Kind == "mandate" && name == defaultSourceName && url == "https://github.com"
	}
	canonical, err := canonicalSourceURL(url)
	return name, url, kind == "gitlab" && validGitLabInstance(name) && err == nil && canonical == url
}

// Match the JSON tags exactly: encoding/json otherwise accepts case-folded names.
func exactOwnerFields[T any](fields brokerObject) bool {
	typ := reflect.TypeFor[T]()
	remaining := len(fields)
	for i := 0; i < typ.NumField(); i++ {
		name, _, _ := strings.Cut(typ.Field(i).Tag.Get("json"), ",")
		if _, present := fields[name]; present {
			remaining--
		}
	}
	return remaining == 0
}

func validOwnerApprovalFields(data []byte, p ownerApproval) bool {
	var fields, standing, inputs brokerObject
	var workflows []brokerObject
	if json.Unmarshal(data, &fields) != nil || !exactOwnerFields[ownerApproval](fields) ||
		(p.Standing != nil && (json.Unmarshal(fields["standing"], &standing) != nil || !exactOwnerFields[ownerStanding](standing))) ||
		(p.Inputs != nil && json.Unmarshal(fields["inputs"], &inputs) != nil) ||
		(len(p.Workflows) > 0 && json.Unmarshal(fields["workflows"], &workflows) != nil) {
		return false
	}
	for i, scope := range workflows {
		if !exactOwnerFields[ownerWorkflowScope](scope) ||
			(p.Workflows[i].Inputs != nil && json.Unmarshal(scope["inputs"], &inputs) != nil) {
			return false
		}
	}
	return true
}

func parseOwnerApproval(data []byte) (ownerApproval, bool) {
	var p ownerApproval
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	decoder.UseNumber()
	if len(data) > ownerPayloadLimit || decoder.Decode(&p) != nil || !validOwnerApprovalFields(data, p) {
		return p, false
	}
	instance, _, bound := p.forgeBinding()
	if (p.Kind != "mandate" && p.Kind != "approval") || !bound || !ownerID.MatchString(p.MandateID) ||
		p.Version < 1 || p.Version > ownerSafeInteger || !validForgeThread(instance, p.Thread, p.Repository) ||
		p.ExpiresAt < 1 || p.ExpiresAt > 253402300799 ||
		(p.Standing != nil && (p.Kind != "mandate" || !p.Standing.valid())) {
		return p, false
	}
	switch p.Operation {
	case "merge":
		if !p.dispatchFieldsEmpty() || len(p.Workflows) != 0 || !validOwnerRef(p.Base) || !validMergeMethod(instance, p.Method) {
			return p, false
		}
		if p.Kind == "approval" {
			return p, len(p.Authors) == 0 && validMergeAuthor(instance, p.Author) &&
				p.PR > 0 && p.PR <= ownerSafeInteger && forgeHead.MatchString(p.Head)
		}
		if p.Author != "" || p.PR != 0 || p.Head != "" || len(p.Authors) == 0 || len(p.Authors) > 16 {
			return p, false
		}
		for _, author := range p.Authors {
			if !validMergeAuthor(instance, author) {
				return p, false
			}
		}
		return p, true
	case "dispatch":
		return p, p.Base == "" && p.Method == "" && len(p.Authors) == 0 && p.Author == "" && p.PR == 0 && p.Head == "" &&
			p.validDispatch(instance != "")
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
	if p.ExpiresAt <= now.Unix() || !d.matchesDeployment(p) {
		return ownerApprovalRefused
	}
	m, saved, failure := d.loadMandate(p.MandateID)
	if failure != nil {
		return failure
	}
	if p.Kind == "mandate" && p.Version > m.Version {
		return nil
	}
	if p.Kind == "approval" && saved.State == "" && d.activeMandate(m, saved, now) && m.coversApproval(p) {
		return nil
	}
	return ownerApprovalRefused
}

func (m ownerApproval) coversApproval(p ownerApproval) bool {
	approved, approvedBase, _ := m.forgeBinding()
	instance, base, _ := p.forgeBinding()
	if p.Version != m.Version || p.ExpiresAt > m.ExpiresAt || p.Repository != m.Repository || p.Thread != m.Thread || p.Operation != m.Operation ||
		instance != approved || base != approvedBase {
		return false
	}
	if p.Operation == "merge" {
		return p.Base == m.Base && p.Method == m.Method && slices.Contains(m.Authors, p.Author)
	}
	return slices.ContainsFunc(m.Workflows, p.dispatchScope().within)
}

func (d *ownerDevices) prepareApproval(data []byte, now time.Time) (any, *ownerDeviceError) {
	p, ok := parseOwnerApproval(data)
	if !ok || p.Kind == "mandate" && len(p.Binding) == 0 || p.Host != "" || p.Challenge != "" || p.Build != "" || p.ViewerOrigin != "" {
		return nil, ownerInvalid
	}
	if failure := d.mandateSupport(); failure != nil {
		return nil, failure
	}
	p.Build, p.ViewerOrigin = d.config.Build, d.config.ViewerOrigin
	until := now.Add(ownerApprovalTTL)
	if p.Kind == "approval" && p.ExpiresAt > until.Unix() {
		return nil, ownerInvalid
	}
	if failure := d.checkApproval(p, now); failure != nil {
		return nil, failure
	}
	if failure := d.checkCard(p); failure != nil {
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
	d.approvals[p.Challenge] = ownerApprovalChallenge{payload, p.MandateID, until}
	return map[string]string{"payload": payload}, nil
}

func (d *ownerDevices) submitApproval(req ownerDeviceRequest, now time.Time) *ownerDeviceError {
	var payload string
	if json.Unmarshal(req.Payload, &payload) != nil {
		return ownerInvalid
	}
	p, ok := parseOwnerApproval([]byte(payload))
	c := d.approvals[p.Challenge]
	if !ok || (p.Kind == "approval" && p.Operation == forgeDispatch) || p.Host != d.registry.Host || c.payload != payload || !c.expires.After(now) ||
		!slices.Contains(d.registry.Keys, req.Signer) || !verifyOwnerApproval(req.Signer, payload, req.Proof) {
		return ownerApprovalRefused
	}
	delete(d.approvals, p.Challenge)
	if failure := d.mandateSupport(); failure != nil {
		return failure
	}
	if failure := d.checkApproval(p, now); failure != nil {
		return failure
	}
	if p.Kind == "mandate" {
		// The host attaches the signed version before activating it.
		return d.saveMandate(p.MandateID, storedMandate{Payload: payload, Signer: req.Signer, Proof: req.Proof, State: "paused"})
	}
	return nil
}
