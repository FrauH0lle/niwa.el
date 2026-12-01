package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
)

const forgeReadRoute = "/v1/forge/read"

// forgeRead is a host-only, read-only request against one configured repository with the gateway PAT.
type forgeRead struct {
	Schema     int    `json:"schema"`
	Kind       string `json:"kind"`
	Repository string `json:"repository"`
	Side       string `json:"side,omitempty"`
	Branch     string `json:"branch,omitempty"`
	Number     int64  `json:"number,omitempty"`
}

type githubRepo struct {
	FullName      string  `json:"full_name"`
	ID            int64   `json:"id"`
	DefaultBranch string  `json:"default_branch"`
	Fork          *bool   `json:"fork"`
	Private       *bool   `json:"private"`
	Archived      *bool   `json:"archived"`
	Disabled      *bool   `json:"disabled"`
	AllowForking  *bool   `json:"allow_forking"`
	HasPRs        *bool   `json:"has_pull_requests"`
	PRPolicy      *string `json:"pull_request_creation_policy"`
	Owner         struct {
		Login string `json:"login"`
		ID    int64  `json:"id"`
		Type  string `json:"type"`
	} `json:"owner"`
	Parent *struct {
		FullName string `json:"full_name"`
		ID       int64  `json:"id"`
	} `json:"parent"`
	Permissions *struct {
		Admin, Maintain, Push, Pull *bool
	} `json:"permissions"`
}

func (f *forgeBroker) serveRead(w http.ResponseWriter, r *http.Request) {
	var q forgeRead
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<10))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&q) != nil || decoder.More() || q.Schema != schema || !validRepository(q.Repository) {
		modelError(w, 400, "invalid_request_error", "invalid forge read")
		return
	}
	q.Repository = strings.ToLower(q.Repository)
	p, ok := f.broker.config.Forge.Repositories[q.Repository]
	if !ok || p.Fork == "" || f.pat == "" {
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
		result = f.check(r.Context(), q.Repository, p)
	case "ref":
		target := q.Repository
		if q.Side == "fork" {
			target = p.Fork
		}
		sha := f.pushRef(r.Context(), forgeOperation{Fork: target, Branch: q.Branch})
		result = map[string]any{"sha": sha}
		if sha == gitZero {
			result = map[string]any{"sha": nil}
		} else if sha == "" {
			status = 503
		}
	case "pull_request":
		pr, code := f.readPR(r.Context(), q.Repository, q.Number)
		result, status = pr, code
	case "branch_pull_request":
		pr, ok := f.branchPR(r.Context(), q.Repository, q.Branch)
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

func (f *forgeBroker) readPR(ctx context.Context, repo string, number int64) (*forgePR, int) {
	r, err := f.github(ctx, f.pat, http.MethodGet, fmt.Sprintf("/repos/%s/pulls/%d", repo, number), nil)
	if err != nil {
		return nil, 503
	}
	defer r.Body.Close()
	if r.StatusCode == 404 {
		return nil, 404
	}
	var pr forgePR
	if r.StatusCode != 200 || readBoundedJSON(r.Body, 1<<20, &pr) != nil || pr.Number != number || !strings.EqualFold(pr.Base.Repo.Name, repo) {
		return nil, 503
	}
	return &pr, 200
}

func (f *forgeBroker) readRepo(ctx context.Context, repo string, out *githubRepo) int {
	r, err := f.github(ctx, f.pat, http.MethodGet, "/repos/"+repo, nil)
	if err != nil {
		return 0
	}
	defer r.Body.Close()
	if r.StatusCode == 200 && readBoundedJSON(r.Body, 1<<20, out) != nil {
		return 0
	}
	return r.StatusCode
}

func isTrue(b *bool) bool  { return b != nil && *b }
func isFalse(b *bool) bool { return b != nil && !*b }

// check mirrors the Emacs publisher's propose checks for the gateway PAT; it never writes.
func (f *forgeBroker) check(ctx context.Context, repo string, p forgeRepository) map[string]any {
	refuse := func(reason string) map[string]any { return map[string]any{"ok": false, "reason": reason} }
	r, err := f.github(ctx, f.pat, http.MethodGet, "/user", nil)
	if err != nil {
		return refuse("identity-unavailable")
	}
	defer r.Body.Close()
	var user struct {
		Login string `json:"login"`
		ID    int64  `json:"id"`
	}
	switch {
	case r.StatusCode == 401:
		return refuse("token-rejected")
	case r.StatusCode != 200 || readBoundedJSON(r.Body, 64<<10, &user) != nil || user.ID <= 0:
		return refuse("identity-unavailable")
	case user.ID != p.AgentID || !strings.EqualFold(user.Login, forkOwner(p.Fork)):
		return refuse("wrong-token-owner")
	}
	scopes := strings.FieldsFunc(r.Header.Get("X-OAuth-Scopes"), func(c rune) bool { return c == ',' || c == ' ' })
	public, repoScope, extra := false, false, false
	for _, s := range scopes {
		public = public || s == "public_repo"
		repoScope = repoScope || s == "repo"
		extra = extra || (s != "public_repo" && s != "workflow")
	}
	if !public && !repoScope {
		return refuse("token-scope")
	}
	var up githubRepo
	if f.readRepo(ctx, repo, &up) != 200 || !strings.EqualFold(up.FullName, repo) || up.ID <= 0 || up.DefaultBranch == "" {
		return refuse("upstream-unavailable")
	}
	perm := up.Permissions
	switch {
	case perm == nil || !isFalse(perm.Push) || !isFalse(perm.Admin) || isTrue(perm.Maintain):
		return refuse("upstream-permissions")
	case isTrue(up.Archived) || isTrue(up.Disabled) || isFalse(up.HasPRs) || (up.PRPolicy != nil && *up.PRPolicy != "all"):
		return refuse("pr-policy")
	case isTrue(up.Private) && up.Owner.Type == "Organization" && isTrue(up.AllowForking) && isTrue(perm.Pull):
		return refuse("private-scope")
	case !isFalse(up.Private):
		return refuse("fork-policy")
	case !public || extra:
		return refuse("token-scope")
	}
	var fork githubRepo
	switch status := f.readRepo(ctx, p.Fork, &fork); {
	case status == 404:
		return refuse("fork-missing")
	case status != 200 || !strings.EqualFold(fork.FullName, p.Fork) || !isTrue(fork.Fork) ||
		fork.Owner.ID != user.ID || !strings.EqualFold(fork.Owner.Login, user.Login):
		return refuse("agent-fork")
	case fork.Parent == nil || fork.Parent.ID != up.ID || !strings.EqualFold(fork.Parent.FullName, up.FullName):
		return refuse("fork-parent")
	case fork.Permissions == nil || !isTrue(fork.Permissions.Push):
		return refuse("fork-permissions")
	case up.DefaultBranch != p.Base:
		return refuse("base-mismatch")
	}
	return map[string]any{"ok": true, "repository": up.FullName, "fork": fork.FullName,
		"default_branch": up.DefaultBranch, "agent_login": user.Login, "agent_id": user.ID}
}
