package main

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"
)

var commitAddress = regexp.MustCompile(`^[^<>@\s\x00-\x1f\x7f]+@[^<>@\s\x00-\x1f\x7f]+$`)

// gitlabForge is the broker's GitLab adapter for one configured instance. Propose uses the bot's personal
// token; merge and operate use each repository's project access token, never for a push.
type gitlabForge struct {
	*forgeEndpoint
	base, token string
	repos       map[string]forgeRepository
	apply       map[string]string // project path -> project access token
	now         func() time.Time
}

func openGitLabForges(b *broker, instances map[string]forgeInstance, shared []string, pat string) (map[string]*gitlabForge, error) {
	forges := make(map[string]*gitlabForge)
	seen := map[string]bool{pat: pat != ""}
	distinct := func(file, label string) (string, error) {
		if !filepath.IsAbs(file) {
			return "", errors.New("forge GitLab instances require absolute token file paths")
		}
		token, err := readForgeCredential(b, file, label, shared)
		if err != nil {
			return "", err
		}
		if seen[token] {
			return "", errors.New("invalid or shared broker credential material")
		}
		seen[token] = true
		return token, nil
	}
	for name, instance := range instances {
		i := slices.IndexFunc(b.config.sources, func(s sourceConfig) bool { return s.Name == name })
		// github.com would collide with GitHub's name in Emacs's niwa-propose-broker-forges.
		if i < 0 || b.config.sources[i].Kind != "gitlab" || !validGitLabInstance(name) ||
			len(instance.Repositories) == 0 && len(instance.ApplyTokenFiles) == 0 {
			return nil, errors.New("forge instances must name a configured GitLab source and a repository policy")
		}
		source := b.config.sources[i]
		for repo, p := range instance.Repositories {
			if !validGitLabProject(repo) || repo != strings.ToLower(repo) {
				return nil, errors.New("invalid forge repository policy")
			}
			if err := p.validPropose(repo, validGitLabProject); err != nil {
				return nil, err
			}
		}
		var token string
		if len(instance.Repositories) > 0 || instance.TokenFile != "" {
			var err error
			if token, err = distinct(instance.TokenFile, "forge GitLab token"); err != nil {
				return nil, err
			}
		}
		apply := make(map[string]string)
		for repo, file := range instance.ApplyTokenFiles {
			if !validGitLabProject(repo) || repo != strings.ToLower(repo) {
				return nil, errors.New("invalid forge apply token policy")
			}
			var err error
			if apply[repo], err = distinct(file, "forge GitLab apply token"); err != nil {
				return nil, err
			}
		}
		// A separate client per instance: its CA trust only, never the poller's client.
		client, err := sourceHTTPClient(source.CABundle)
		if err != nil {
			return nil, err
		}
		client.Timeout = 10 * time.Second
		forges[name] = &gitlabForge{forgeEndpoint: &forgeEndpoint{client: *client, api: source.BaseURL + "/api/v4", git: source.BaseURL},
			base: source.BaseURL, token: token, repos: instance.Repositories, apply: apply, now: b.now}
	}
	return forges, nil
}

func (g *gitlabForge) request(ctx context.Context, method, path string, body []byte) (*http.Response, error) {
	return g.requestAs(ctx, g.token, method, path, body)
}

func (g *gitlabForge) requestAs(ctx context.Context, token, method, path string, body []byte) (*http.Response, error) {
	r, err := http.NewRequestWithContext(ctx, method, g.api+path, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	r.Header.Set("PRIVATE-TOKEN", token)
	r.Header.Set("Accept", "application/json")
	if body != nil {
		r.Header.Set("Content-Type", "application/json")
	}
	return g.client.Do(r)
}

// get decodes a bounded 200 response into out; it returns the status, or 0 when unverifiable.
func (g *gitlabForge) get(ctx context.Context, path string, out any) (int, http.Header) {
	return g.getAs(ctx, g.token, path, out)
}

func (g *gitlabForge) getAs(ctx context.Context, token, path string, out any) (int, http.Header) {
	r, err := g.requestAs(ctx, token, http.MethodGet, path, nil)
	if err != nil {
		return 0, nil
	}
	defer r.Body.Close()
	if r.StatusCode == 200 && readBoundedJSON(r.Body, 1<<20, out) != nil {
		return 0, nil
	}
	return r.StatusCode, r.Header
}

// writeRejected sends a write and reports whether it is known not to have landed.
func (g *gitlabForge) writeRejected(ctx context.Context, method, path string, payload []byte) bool {
	response, err := g.request(context.WithoutCancel(ctx), method, path, payload)
	if err != nil {
		return false
	}
	response.Body.Close()
	// GitLab answers 409 when another open merge request already uses the source branch.
	return response.StatusCode == 409 || forgeHTTPRejection(response.StatusCode)
}

func gitlabProjectPath(project string) string { return "/projects/" + url.PathEscape(project) }

type gitlabProject struct {
	ID            int64   `json:"id"`
	Path          string  `json:"path_with_namespace"`
	DefaultBranch string  `json:"default_branch"`
	Archived      *bool   `json:"archived"`
	ForkingAccess string  `json:"forking_access_level"`
	CIPath        *string `json:"ci_config_path"`
	ForkedFrom    *struct {
		ID int64 `json:"id"`
	} `json:"forked_from_project"`
	Permissions map[string]json.RawMessage `json:"permissions"`
}

// project reads a project by path; a 200 for another path is unverifiable (0).
func (g *gitlabForge) project(ctx context.Context, project string) (gitlabProject, int) {
	var p gitlabProject
	status, _ := g.get(ctx, gitlabProjectPath(project), &p)
	if status == 200 && (p.ID <= 0 || !strings.EqualFold(p.Path, project)) {
		status = 0
	}
	return p, status
}

func reporterAtMost(level *int) bool        { return level != nil && *level >= 0 && *level <= 20 }
func absentOrNull(raw json.RawMessage) bool { return len(raw) == 0 || string(raw) == "null" }

// explicitlyReporter requires both permission rows to be present and at most Reporter (null passes).
func (p gitlabProject) explicitlyReporter() bool {
	for _, key := range []string{"project_access", "group_access"} {
		raw, ok := p.Permissions[key]
		var row struct {
			Level *int `json:"access_level"`
		}
		if !ok || (string(raw) != "null" && (json.Unmarshal(raw, &row) != nil || !reporterAtMost(row.Level))) {
			return false
		}
	}
	return true
}

// check mirrors the Emacs GitLab propose checks for the gateway's bot token; it never writes.
// Facts Emacs needs for notices (token expiry, rejection) are returned even on refusal.
func (g *gitlabForge) check(ctx context.Context, repo string, p forgeRepository) map[string]any {
	facts := map[string]any{"ok": false}
	refuse := func(reason string) map[string]any { facts["reason"] = reason; return facts }
	var user struct {
		ID          int64  `json:"id"`
		Username    string `json:"username"`
		State       string `json:"state"`
		Locked      *bool  `json:"locked"`
		External    *bool  `json:"external"`
		IsAdmin     *bool  `json:"is_admin"`
		Email       string `json:"email"`
		CommitEmail string `json:"commit_email"`
		CanCreate   *bool  `json:"can_create_project"`
	}
	switch status, _ := g.get(ctx, "/user", &user); {
	case status == 401 || status == 403:
		facts["credential_rejected"] = true
		return refuse("token-evidence")
	case status != 200 || user.ID != p.AgentID || !strings.EqualFold(user.Username, forkOwner(p.Fork)) ||
		user.State != "active" || !isFalse(user.Locked) || !isFalse(user.External) || isTrue(user.IsAdmin):
		// GitLab's non-admin self serializer omits is_admin; an explicit true refuses.
		return refuse("identity-evidence")
	case !strings.EqualFold(p.Fork, user.Username+"/"+path.Base(repo)):
		return refuse("fork-evidence")
	}
	var token struct {
		ID        int64    `json:"id"`
		UserID    int64    `json:"user_id"`
		Active    *bool    `json:"active"`
		Revoked   *bool    `json:"revoked"`
		Scopes    []string `json:"scopes"`
		ExpiresAt *string  `json:"expires_at"`
	}
	status, _ := g.get(ctx, "/personal_access_tokens/self", &token)
	expires := ""
	if status == 200 && token.ID > 0 {
		facts["token_id"] = token.ID
		if token.ExpiresAt != nil {
			if _, err := time.Parse(time.DateOnly, *token.ExpiresAt); err == nil {
				expires = *token.ExpiresAt
				facts["token_expires_at"] = expires
			}
		}
	}
	if status == 401 || status == 403 {
		facts["credential_rejected"] = true
	}
	if status != 200 || token.ID <= 0 || token.UserID != user.ID || !isTrue(token.Active) || !isFalse(token.Revoked) ||
		!slices.Contains(token.Scopes, "api") || slices.Contains(token.Scopes, "sudo") || slices.Contains(token.Scopes, "admin_mode") ||
		expires == "" || expires <= g.now().UTC().Format(time.DateOnly) {
		return refuse("token-evidence")
	}
	// Never the primary address: Emacs uses this only without an explicit per-account override.
	facts["commit_email"] = nil
	if commitAddress.MatchString(user.CommitEmail) && user.Email != "" && !strings.EqualFold(user.Email, user.CommitEmail) {
		facts["commit_email"] = user.CommitEmail
	}
	up, status := g.project(ctx, repo)
	if status != 200 || strings.TrimSpace(up.DefaultBranch) == "" || !isFalse(up.Archived) {
		return refuse("upstream-evidence")
	}
	var meta struct {
		Enterprise *bool `json:"enterprise"`
	}
	if status, _ := g.get(ctx, "/metadata", &meta); status != 200 || !isFalse(meta.Enterprise) {
		return refuse("custom-role-evidence")
	}
	var member struct {
		ID     int64           `json:"id"`
		Level  *int            `json:"access_level"`
		Role   json.RawMessage `json:"member_role"`
		RoleID json.RawMessage `json:"member_role_id"`
	}
	status, _ = g.get(ctx, fmt.Sprintf("/projects/%d/members/all/%d", up.ID, user.ID), &member)
	if !up.explicitlyReporter() || !(status == 404 || status == 200 && member.ID == user.ID &&
		reporterAtMost(member.Level) && absentOrNull(member.Role) && absentOrNull(member.RoleID)) {
		return refuse("upstream-permissions")
	}
	var branch struct {
		Name      string `json:"name"`
		Protected *bool  `json:"protected"`
		CanPush   *bool  `json:"can_push"`
	}
	status, _ = g.get(ctx, fmt.Sprintf("/projects/%d/repository/branches/%s", up.ID, url.PathEscape(up.DefaultBranch)), &branch)
	if status != 200 || branch.Name != up.DefaultBranch || !isTrue(branch.Protected) || !isFalse(branch.CanPush) {
		return refuse("branch-protection")
	}
	fork, status := g.project(ctx, p.Fork)
	// A missing fork is created by the first approved publication; can_create_project includes quota.
	needed := status == 404
	switch {
	case needed && (up.ForkingAccess != "enabled" || !isTrue(user.CanCreate)):
		return refuse("fork-policy")
	case needed:
	case status != 200:
		return refuse("fork-evidence")
	case fork.ForkedFrom == nil || fork.ForkedFrom.ID != up.ID:
		return refuse("fork-parent")
	}
	if up.DefaultBranch != p.Base {
		return refuse("base-mismatch")
	}
	var ci, version any
	if up.CIPath != nil {
		ci = *up.CIPath
		if *up.CIPath == "" {
			ci = ".gitlab-ci.yml"
		}
	}
	var v struct {
		Version string `json:"version"`
	}
	if status, _ := g.get(ctx, "/version", &v); status == 200 && v.Version != "" && len(v.Version) <= 64 &&
		!strings.ContainsFunc(v.Version, func(c rune) bool { return c < ' ' || c == 127 }) {
		version = v.Version
	}
	for key, value := range map[string]any{"ok": true, "repository": up.Path, "repository_id": up.ID,
		"default_branch": up.DefaultBranch, "agent_login": user.Username, "agent_id": user.ID,
		"ci_config_path": ci, "version": version} {
		facts[key] = value
	}
	if needed {
		facts["fork"], facts["fork_needed"] = p.Fork, true
	} else {
		facts["fork"], facts["fork_id"] = fork.Path, fork.ID
	}
	return facts
}

// ref distinguishes a missing branch from an unreadable project with a second, project read.
func (g *gitlabForge) ref(ctx context.Context, repo, branch string) string {
	var b struct {
		Name   string `json:"name"`
		Commit struct {
			ID string `json:"id"`
		} `json:"commit"`
	}
	switch status, _ := g.get(ctx, gitlabProjectPath(repo)+"/repository/branches/"+url.PathEscape(branch), &b); status {
	case 200:
		if b.Name == branch && forgeHead.MatchString(b.Commit.ID) && b.Commit.ID != gitZero {
			return b.Commit.ID
		}
	case 404:
		if _, status := g.project(ctx, repo); status == 200 {
			return gitZero
		}
	}
	return ""
}

// receivePack authenticates with Basic: GitLab's Git endpoint has no Bearer path.
func (g *gitlabForge) receivePack(ctx context.Context, fork string, body io.Reader) (*http.Request, error) {
	r, err := http.NewRequestWithContext(ctx, http.MethodPost, g.git+"/"+fork+".git/"+gitReceive, body)
	if err != nil {
		return nil, err
	}
	r.SetBasicAuth("oauth2", g.token)
	return r, nil
}

type gitlabChange struct {
	IID             int64   `json:"iid"`
	Title           string  `json:"title"`
	Description     *string `json:"description"`
	State           string  `json:"state"`
	SourceProjectID int64   `json:"source_project_id"`
	TargetProjectID int64   `json:"target_project_id"`
	SourceBranch    string  `json:"source_branch"`
	TargetBranch    string  `json:"target_branch"`
	SHA             string  `json:"sha"`
	WebURL          string  `json:"web_url"`
	MergeCommitSHA  *string `json:"merge_commit_sha"`
	ClosedAt        *string `json:"closed_at"`
	MergedAt        *string `json:"merged_at"`
	Author          struct {
		ID int64 `json:"id"`
	} `json:"author"`
}

// view translates an MR into the neutral change-request view; projects name its source and target.
func (m gitlabChange) view(projects ...gitlabProject) (*forgePR, bool) {
	state := map[string]string{"opened": "open", "closed": "closed", "merged": "closed"}[m.State]
	if m.IID <= 0 || state == "" {
		return nil, false
	}
	merged := m.State == "merged"
	pr := &forgePR{forgeText: forgeText{Title: m.Title, Body: m.Description}, Number: m.IID, State: state, HTMLURL: m.WebURL,
		Merged: &merged, MergeCommitSHA: m.MergeCommitSHA, ClosedAt: m.ClosedAt, MergedAt: m.MergedAt}
	pr.User.ID = m.Author.ID
	pr.Head.Ref, pr.Head.SHA, pr.Base.Ref = m.SourceBranch, m.SHA, m.TargetBranch
	for _, p := range projects {
		if p.ID == m.SourceProjectID {
			pr.Head.Repo.Name = p.Path
		}
		if p.ID == m.TargetProjectID {
			pr.Base.Repo.Name = p.Path
		}
	}
	return pr, true
}

func (g *gitlabForge) readPR(ctx context.Context, repo string, number int64) (*forgePR, int) {
	up, status := g.project(ctx, repo)
	if status != 200 {
		return nil, 503
	}
	var m gitlabChange
	switch status, _ := g.get(ctx, fmt.Sprintf("/projects/%d/merge_requests/%d", up.ID, number), &m); {
	case status == 404:
		return nil, 404
	case status != 200 || m.IID != number || m.TargetProjectID != up.ID:
		return nil, 503
	}
	projects := []gitlabProject{up}
	if p, ok := g.repos[repo]; ok && m.SourceProjectID != up.ID {
		if fork, status := g.project(ctx, p.Fork); status == 200 {
			projects = append(projects, fork)
		}
	}
	pr, ok := m.view(projects...)
	if !ok {
		return nil, 503
	}
	return pr, 200
}

// branchPR finds the only MR by source project and branch into repo; listing filters by source project are undocumented.
func (g *gitlabForge) branchPR(ctx context.Context, repo, fork, branch string) (*forgePR, bool) {
	up, upStatus := g.project(ctx, repo)
	source, sourceStatus := g.project(ctx, fork)
	if upStatus == 200 && sourceStatus == 404 {
		return nil, true // no merge request can come from a fork that does not exist yet
	}
	if upStatus != 200 || sourceStatus != 200 {
		return nil, false
	}
	query := url.Values{"state": {"all"}, "per_page": {"100"}, "source_branch": {branch}}
	var mrs []gitlabChange
	status, header := g.get(ctx, fmt.Sprintf("/projects/%d/merge_requests?%s", up.ID, query.Encode()), &mrs)
	if status != 200 || mrs == nil || header.Get("X-Next-Page") != "" || strings.Contains(header.Get("Link"), `rel="next"`) {
		return nil, false
	}
	var found *gitlabChange
	for i := range mrs {
		m := &mrs[i]
		if m.SourceProjectID <= 0 || m.SourceBranch == "" {
			return nil, false
		}
		if m.SourceProjectID == source.ID && m.SourceBranch == branch {
			if found != nil {
				return nil, false
			}
			found = m
		}
	}
	if found == nil {
		return nil, true
	}
	pr, ok := found.view(up, source)
	if !ok || found.TargetProjectID != up.ID {
		return nil, false
	}
	return pr, true
}

func (g *gitlabForge) openPR(ctx context.Context, o forgeOperation) bool {
	up, upStatus := g.project(ctx, o.Repository)
	fork, forkStatus := g.project(ctx, o.Fork)
	if upStatus != 200 || forkStatus != 200 {
		return true // nothing was sent
	}
	payload, _ := json.Marshal(map[string]any{"title": o.Approved.Title, "description": *o.Approved.Body,
		"source_branch": o.Branch, "target_branch": o.Base, "target_project_id": up.ID, "allow_collaboration": false})
	return g.writeRejected(ctx, http.MethodPost, fmt.Sprintf("/projects/%d/merge_requests", fork.ID), payload)
}

// updatePR sends the approved text at the lock_version it verified where GitLab reports one
// (19.7 and later); GitLab answers 409 if the title or description changed since, keeping that
// edit. Older instances get the same detection as GitHub, from the title and description system
// notes written around the update.
func (g *gitlabForge) updatePR(ctx context.Context, o forgeOperation) string {
	up, status := g.project(ctx, o.Repository)
	if status != 200 {
		return forgeRejected // nothing was sent
	}
	path := fmt.Sprintf("/projects/%d/merge_requests/%d", up.ID, o.PullRequest)
	before, notesOK := g.textNotes(ctx, path)
	var m struct {
		gitlabChange
		LockVersion *int64 `json:"lock_version"`
	}
	if status, _ := g.get(ctx, path, &m); status != 200 || m.IID != o.PullRequest ||
		!(forgeText{Title: m.Title, Body: m.Description}).same(o.Previous) {
		return forgeRejected
	}
	fields := map[string]any{"title": o.Approved.Title, "description": *o.Approved.Body}
	if m.LockVersion != nil {
		fields["lock_version"] = *m.LockVersion
	} else if !notesOK {
		return forgeRejected
	}
	payload, _ := json.Marshal(fields)
	response, err := g.request(context.WithoutCancel(ctx), http.MethodPut, path, payload)
	if err != nil {
		return ""
	}
	response.Body.Close()
	switch {
	case response.StatusCode == 409 && m.LockVersion != nil:
		return forgeCollision + ":" + collisionKept
	case forgeHTTPRejection(response.StatusCode):
		return forgeRejected
	case m.LockVersion != nil:
		return ""
	}
	after, ok := g.textNotes(context.WithoutCancel(ctx), path)
	switch {
	case !ok:
		return forgeUnknown
	case after.collided(before, g.repos[o.Repository].AgentID):
		return forgeCollision // the owner restores the edit from the merge request's history
	}
	return ""
}

// gitlabNotes is a merge request's latest notes.
type gitlabNotes []gitlabTextNote

type gitlabTextNote struct {
	ID     int64  `json:"id"`
	System bool   `json:"system"`
	Body   string `json:"body"`
	Author struct {
		ID int64 `json:"id"`
	} `json:"author"`
}

func (g *gitlabForge) textNotes(ctx context.Context, mr string) (gitlabNotes, bool) {
	var notes gitlabNotes
	status, _ := g.get(ctx, mr+"/notes?sort=desc&order_by=created_at&per_page=50", &notes)
	return notes, status == 200 && notes != nil
}

// collided reports a title or description change by someone other than agent that preceded the
// agent's own change among the notes new since before. GitLab writes "changed title from ..."
// and "changed the description" (app/services/system_notes/issuables_service.rb).
func (after gitlabNotes) collided(before gitlabNotes, agent int64) bool {
	seen := map[int64]bool{}
	for _, n := range before {
		seen[n.ID] = true
	}
	fresh := slices.Clone(after)
	slices.SortFunc(fresh, func(a, b gitlabTextNote) int { return cmp.Compare(a.ID, b.ID) })
	human := false
	for _, n := range fresh {
		if seen[n.ID] || !n.System || !(strings.Contains(n.Body, "changed title from") || strings.Contains(n.Body, "changed the description")) {
			continue
		}
		if n.Author.ID != agent {
			human = true
		} else if human {
			return true
		}
	}
	return false
}
