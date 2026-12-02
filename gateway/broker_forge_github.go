package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

const githubGit = "https://github.com"

// githubForge is the broker's GitHub adapter: REST requests with the propose PAT and GitHub App tokens.
type githubForge struct {
	*forgeEndpoint
	pat   string
	app   *forgeApp
	repos map[string]forgeRepository
	now   func() time.Time
}

func newGitHubForge(b *broker, e *forgeEndpoint, pat string, hasApp bool, shared []string) (*githubForge, error) {
	if e.api == "" {
		e.api, e.git = githubAPI, githubGit
	}
	g := &githubForge{forgeEndpoint: e, pat: pat, repos: b.config.Forge.Repositories, now: b.now}
	if hasApp {
		var err error
		if g.app, err = loadForgeApp(b.config.Forge, b, shared); err != nil {
			return nil, err
		}
	}
	return g, nil
}

func (g *githubForge) writeConfigured() bool { return g.app != nil }

func (g *githubForge) request(ctx context.Context, token, method, path string, body []byte) (*http.Response, error) {
	u := g.api + path
	r, err := http.NewRequestWithContext(ctx, method, u, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	r.Header.Set("Authorization", "Bearer "+token)
	r.Header.Set("Accept", "application/vnd.github+json")
	r.Header.Set("X-GitHub-Api-Version", "2022-11-28")
	if body != nil {
		r.Header.Set("Content-Type", "application/json")
	}
	return g.client.Do(r)
}

func forkOwner(fork string) string { owner, _, _ := strings.Cut(fork, "/"); return owner }

// ref uses a successful matching-refs read to distinguish absence from a failed lookup.
func (g *githubForge) ref(ctx context.Context, repo, branch string) string {
	gitRef := forgeOperation{Branch: branch}.gitRef()
	response, err := g.request(ctx, g.pat, http.MethodGet, "/repos/"+repo+"/git/matching-refs/heads/"+branch, nil)
	if err != nil {
		return ""
	}
	defer response.Body.Close()
	var refs []struct {
		Ref    string
		Object struct{ SHA, Type string }
	}
	if response.StatusCode != 200 || response.Header.Get("Link") != "" || readBoundedJSON(response.Body, 1<<20, &refs) != nil || refs == nil {
		return ""
	}
	sha := gitZero
	for _, ref := range refs {
		if ref.Ref == gitRef {
			if sha != gitZero || ref.Object.Type != "commit" || !forgeHead.MatchString(ref.Object.SHA) || ref.Object.SHA == gitZero {
				return ""
			}
			sha = ref.Object.SHA
		} else if !strings.HasPrefix(ref.Ref, gitRef) {
			return ""
		}
	}
	return sha
}

func (g *githubForge) receivePack(ctx context.Context, fork string, body io.Reader) (*http.Request, error) {
	r, err := http.NewRequestWithContext(ctx, http.MethodPost, g.git+"/"+fork+".git/"+gitReceive, body)
	if err != nil {
		return nil, err
	}
	r.SetBasicAuth(forkOwner(fork), g.pat)
	return r, nil
}

func (g *githubForge) readPR(ctx context.Context, repo string, number int64) (*forgePR, int) {
	r, err := g.request(ctx, g.pat, http.MethodGet, fmt.Sprintf("/repos/%s/pulls/%d", repo, number), nil)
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

// branchPR returns the agent's only PR from its fork branch into repo, nil for none, and ok=false when unverifiable.
func (g *githubForge) branchPR(ctx context.Context, repo, fork, branch string) (pr *forgePR, ok bool) {
	query := url.Values{"state": {"all"}, "per_page": {"100"}, "head": {forkOwner(fork) + ":" + branch}}
	r, err := g.request(ctx, g.pat, http.MethodGet, "/repos/"+repo+"/pulls?"+query.Encode(), nil)
	if err != nil {
		return nil, false
	}
	defer r.Body.Close()
	var prs []forgePR
	if r.StatusCode != 200 || r.Header.Get("Link") != "" || readBoundedJSON(r.Body, 1<<20, &prs) != nil || prs == nil || len(prs) > 1 {
		return nil, false
	}
	if len(prs) == 0 {
		return nil, true
	}
	pr = &prs[0]
	if pr.Number <= 0 || pr.Head.Ref != branch || !strings.EqualFold(pr.Head.Repo.Name, fork) || !strings.EqualFold(pr.Base.Repo.Name, repo) {
		return nil, false
	}
	return pr, true
}

func (g *githubForge) openPR(ctx context.Context, o forgeOperation) bool {
	payload, _ := json.Marshal(map[string]any{"title": o.Approved.Title, "body": *o.Approved.Body,
		"head": forkOwner(o.Fork) + ":" + o.Branch, "base": o.Base, "maintainer_can_modify": false})
	response, err := g.request(context.WithoutCancel(ctx), g.pat, http.MethodPost, "/repos/"+o.Repository+"/pulls", payload)
	if err != nil {
		return false
	}
	response.Body.Close()
	return forgeHTTPRejection(response.StatusCode)
}

func (g *githubForge) updatePR(ctx context.Context, o forgeOperation) bool {
	payload, _ := json.Marshal(o.Approved)
	response, err := g.request(context.WithoutCancel(ctx), g.pat, http.MethodPatch, fmt.Sprintf("/repos/%s/pulls/%d", o.Repository, o.PullRequest), payload)
	if err != nil {
		return false
	}
	response.Body.Close()
	return forgeHTTPRejection(response.StatusCode)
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

func (g *githubForge) readRepo(ctx context.Context, repo string, out *githubRepo) int {
	r, err := g.request(ctx, g.pat, http.MethodGet, "/repos/"+repo, nil)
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
func (g *githubForge) check(ctx context.Context, repo string, p forgeRepository) map[string]any {
	refuse := func(reason string) map[string]any { return map[string]any{"ok": false, "reason": reason} }
	r, err := g.request(ctx, g.pat, http.MethodGet, "/user", nil)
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
	public, workflow, repoScope, extra := false, false, false, false
	for _, s := range scopes {
		public = public || s == "public_repo"
		workflow = workflow || s == "workflow"
		repoScope = repoScope || s == "repo"
		extra = extra || (s != "public_repo" && s != "workflow")
	}
	if !public && !repoScope {
		return refuse("token-scope")
	}
	var up githubRepo
	if g.readRepo(ctx, repo, &up) != 200 || !strings.EqualFold(up.FullName, repo) || up.ID <= 0 || up.DefaultBranch == "" {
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
	case !public || !workflow || extra:
		return refuse("token-scope")
	}
	var fork githubRepo
	status := g.readRepo(ctx, p.Fork, &fork)
	// A missing fork is created by the first approved publication.
	needed := status == 404
	switch {
	case needed && isFalse(up.AllowForking):
		return refuse("fork-policy")
	case needed:
	case status != 200 || !strings.EqualFold(fork.FullName, p.Fork) || !isTrue(fork.Fork) ||
		fork.Owner.ID != user.ID || !strings.EqualFold(fork.Owner.Login, user.Login):
		return refuse("agent-fork")
	case fork.Parent == nil || fork.Parent.ID != up.ID || !strings.EqualFold(fork.Parent.FullName, up.FullName):
		return refuse("fork-parent")
	case fork.Permissions == nil || !isTrue(fork.Permissions.Push):
		return refuse("fork-permissions")
	}
	if up.DefaultBranch != p.Base {
		return refuse("base-mismatch")
	}
	facts := map[string]any{"ok": true, "repository": up.FullName, "fork": fork.FullName,
		"default_branch": up.DefaultBranch, "agent_login": user.Login, "agent_id": user.ID}
	if needed {
		facts["fork"], facts["fork_needed"] = p.Fork, true
	}
	return facts
}

func mergePath(o forgeOperation) string {
	return fmt.Sprintf("/repos/%s/pulls/%d", o.Repository, o.PullRequest)
}

func (g *githubForge) readMerge(ctx context.Context, token string, o forgeOperation) (mergePull, bool) {
	var pr mergePull
	status := g.appJSON(ctx, token, http.MethodGet, mergePath(o), nil, 200, &pr)
	return pr, status == 200 && pr.Number == o.PullRequest && pr.Merged != nil &&
		strings.EqualFold(pr.Base.Repo.Name, o.Repository) && pr.Base.Ref != "" && len(pr.Base.Ref) <= 1024 &&
		!strings.ContainsAny(pr.Base.Ref, "\x00\r\n") && forgeHead.MatchString(pr.Head.SHA)
}

func (g *githubForge) merge(ctx context.Context, token string, o forgeOperation) string {
	body, _ := json.Marshal(map[string]string{"sha": o.Head, "merge_method": o.Method})
	res, err := g.request(ctx, token, http.MethodPut, mergePath(o)+"/merge", body)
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
