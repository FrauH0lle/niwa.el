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
	pat     string
	app     *forgeApp
	repos   map[string]forgeRepository
	now     func() time.Time
	restore bool // restore_github_collisions
}

func newGitHubForge(b *broker, e *forgeEndpoint, pat string, hasApp bool, shared []string) (*githubForge, error) {
	if e.api == "" {
		e.api, e.git = githubAPI, githubGit
	}
	g := &githubForge{forgeEndpoint: e, pat: pat, repos: b.config.Forge.Repositories, now: b.now,
		restore: b.config.Forge.RestoreGitHubCollisions}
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

// updatePR PATCHes the approved text. GitHub has no conditional PATCH, so it compares the title
// and body edit history around the write to detect an unapproved edit it overwrote. It restores
// that edit only with restore_github_collisions, since the body comes from the undocumented `diff`.
func (g *githubForge) updatePR(ctx context.Context, o forgeOperation) string {
	ctx = context.WithoutCancel(ctx)
	before, ok := g.textHistory(ctx, o)
	if !ok {
		return forgeRejected // nothing was sent
	}
	if pr, status := g.readPR(ctx, o.Repository, o.PullRequest); status != 200 || !pr.forgeText.same(o.Previous) {
		return forgeRejected
	}
	if status := g.patchPR(ctx, o, o.Approved); status == 0 {
		return ""
	} else if forgeHTTPRejection(status) {
		return forgeRejected
	}
	after, ok := g.textHistory(ctx, o)
	if !ok {
		return forgeUnknown
	}
	restore, collided, ok := after.collision(before, forkOwner(g.repos[o.Repository].Fork), o)
	switch {
	case !collided:
		return ""
	case !g.restore:
		return forgeCollision // the owner restores the edit from GitHub's edit history
	case !ok || g.patchPR(ctx, o, restore) != 200:
		return forgeUnknown
	}
	return forgeCollision + ":" + collisionRestored
}

func (g *githubForge) patchPR(ctx context.Context, o forgeOperation, text forgeText) int {
	payload, _ := json.Marshal(text)
	response, err := g.request(ctx, g.pat, http.MethodPatch, fmt.Sprintf("/repos/%s/pulls/%d", o.Repository, o.PullRequest), payload)
	if err != nil {
		return 0
	}
	response.Body.Close()
	return response.StatusCode
}

// githubTextHistory is the PR's latest body edits and title renames, oldest first.
type githubTextHistory struct {
	Edits []struct {
		ID     string `json:"id"`
		Editor *struct{ Login string }
		Diff   *string `json:"diff"` // the body as of this edit
	}
	Renames []struct {
		ID            string `json:"id"`
		Actor         *struct{ Login string }
		PreviousTitle string `json:"previousTitle"`
	}
}

const githubTextHistoryQuery = `query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){pullRequest(number:$number){` +
	`userContentEdits(last:50){nodes{id editor{login} diff}} ` +
	`timelineItems(last:50,itemTypes:[RENAMED_TITLE_EVENT]){nodes{... on RenamedTitleEvent{id actor{login} previousTitle}}}}}}`

func (g *githubForge) textHistory(ctx context.Context, o forgeOperation) (githubTextHistory, bool) {
	owner, name, _ := strings.Cut(o.Repository, "/")
	var output struct {
		Errors []json.RawMessage `json:"errors"`
		Data   struct {
			Repository *struct {
				PullRequest *struct {
					Edits   struct{ Nodes *json.RawMessage } `json:"userContentEdits"`
					Renames struct{ Nodes *json.RawMessage } `json:"timelineItems"`
				} `json:"pullRequest"`
			} `json:"repository"`
		} `json:"data"`
	}
	input := map[string]any{"query": githubTextHistoryQuery, "variables": map[string]any{"owner": owner, "name": name, "number": o.PullRequest}}
	var h githubTextHistory
	if g.appJSON(ctx, g.pat, http.MethodPost, "/graphql", input, 200, &output) != 200 || len(output.Errors) != 0 ||
		output.Data.Repository == nil || output.Data.Repository.PullRequest == nil {
		return h, false
	}
	pr := output.Data.Repository.PullRequest
	return h, pr.Edits.Nodes != nil && pr.Renames.Nodes != nil &&
		json.Unmarshal(*pr.Edits.Nodes, &h.Edits) == nil && json.Unmarshal(*pr.Renames.Nodes, &h.Renames) == nil
}

// collision finds an edit by someone other than agent that preceded the agent's write among the
// entries new since before, and returns the title and body that were in place just before the write.
func (h githubTextHistory) collision(before githubTextHistory, agent string, o forgeOperation) (forgeText, bool, bool) {
	seen := map[string]bool{}
	for _, e := range before.Edits {
		seen[e.ID] = true
	}
	for _, r := range before.Renames {
		seen[r.ID] = true
	}
	isAgent := func(actor *struct{ Login string }) bool { return actor != nil && strings.EqualFold(actor.Login, agent) }
	restore := forgeText{Title: o.Approved.Title, Body: o.Previous.Body}
	collided, ok := false, true
	var human *string // the latest unapproved body; nil until one is seen
	unreadable := false
	for _, e := range h.Edits {
		switch {
		case seen[e.ID]:
		case isAgent(e.Editor):
			if human != nil || unreadable {
				collided, restore.Body, ok = true, human, !unreadable
			}
		default:
			human, unreadable = e.Diff, e.Diff == nil
		}
	}
	humanRename := false
	for _, r := range h.Renames {
		switch {
		case seen[r.ID]:
		case isAgent(r.Actor):
			restore.Title = r.PreviousTitle
			collided = collided || humanRename
		default:
			humanRename = true
		}
	}
	return restore, collided, ok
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
