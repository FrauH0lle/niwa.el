package main

import (
	"encoding/json"
	"net/http"
	"strings"
)

const forgeReadRoute = "/v1/forge/read"

// forgeRead is a host-only, read-only request against one configured repository with the gateway PAT.
type forgeRead struct {
	Schema     int    `json:"schema"`
	Kind       string `json:"kind"`
	Instance   string `json:"instance,omitempty"`
	Repository string `json:"repository"`
	Side       string `json:"side,omitempty"`
	Branch     string `json:"branch,omitempty"`
	Number     int64  `json:"number,omitempty"`
}

func (f *forgeBroker) serveRead(w http.ResponseWriter, r *http.Request) {
	var q forgeRead
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<10))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&q) != nil || decoder.More() || q.Schema != schema ||
		!(forgeOperation{Instance: q.Instance}).validRepo(q.Repository) {
		modelError(w, 400, "invalid_request_error", "invalid forge read")
		return
	}
	q.Repository = strings.ToLower(q.Repository)
	if q.Kind == "apply_check" {
		f.serveApplyCheck(w, r, q)
		return
	}
	adapter, p, ok := f.proposer(q.Instance, q.Repository)
	if !ok || p.Fork == "" || (q.Instance == "" && f.pat == "") {
		modelError(w, 403, "permission_error", "forge read not authorized")
		return
	}
	shape := map[string]bool{"check": q.Side == "" && q.Branch == "" && q.Number == 0,
		"ref":                 q.Number == 0 && ((q.Side == "upstream" && q.Branch == p.Base) || (q.Side == "fork" && p.branchAllowed(q.Branch))),
		"pull_request":        q.Side == "" && q.Branch == "" && q.Number > 0,
		"branch_pull_request": q.Side == "" && q.Number == 0 && p.branchAllowed(q.Branch)}
	if !shape[q.Kind] {
		modelError(w, 400, "invalid_request_error", "invalid forge read")
		return
	}
	var result any
	status := 200
	switch q.Kind {
	case "check":
		result = adapter.check(r.Context(), q.Repository, p)
	case "ref":
		target := q.Repository
		if q.Side == "fork" {
			target = p.Fork
		}
		sha := adapter.ref(r.Context(), target, q.Branch)
		result = map[string]any{"sha": sha}
		if sha == gitZero {
			result = map[string]any{"sha": nil}
		} else if sha == "" {
			status = 503
		}
	case "pull_request":
		pr, code := adapter.readPR(r.Context(), q.Repository, q.Number)
		result, status = pr, code
	case "branch_pull_request":
		pr, ok := adapter.branchPR(r.Context(), q.Repository, p.Fork, q.Branch)
		result = map[string]*forgePR{"pull_request": pr}
		if !ok {
			status = 503
		}
	}
	switch status {
	case 200:
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(result)
	case 404:
		modelError(w, 404, "not_found_error", "forge read found nothing")
	default:
		modelError(w, 503, "forge_unavailable", "cannot verify current forge state")
	}
}

// serveApplyCheck reports a GitLab apply token's validity and expiry for Emacs's credential notice.
// The full target checks run when a card is signed or resumed and before every write.
func (f *forgeBroker) serveApplyCheck(w http.ResponseWriter, r *http.Request, q forgeRead) {
	g := f.gitlab[q.Instance]
	if q.Side != "" || q.Branch != "" || q.Number != 0 {
		modelError(w, 400, "invalid_request_error", "invalid forge read")
		return
	}
	if g == nil || g.apply[q.Repository] == "" {
		modelError(w, 403, "permission_error", "forge read not authorized")
		return
	}
	facts, err := g.selfToken(r.Context(), g.apply[q.Repository])
	result := map[string]any{"ok": err == nil, "credential_rejected": facts.Rejected}
	if facts.ID > 0 {
		result["token_id"] = facts.ID
	}
	if facts.Expires != "" {
		result["token_expires_at"] = facts.Expires
	}
	if issue, ok := err.(forgeAppIssue); ok {
		result["reason"], result["fix"] = issue.code, issue.message
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(result)
}
