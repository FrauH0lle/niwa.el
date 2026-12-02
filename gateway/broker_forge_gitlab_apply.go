package main

import (
	"context"
	"encoding/json"
	"fmt"
	"maps"
	"math"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
)

// GitLab merge and operate use one standing project access token per repository, not one per operation.
// Before setup and every write the broker proves, with that token, that the token cannot push to the
// target and its bot is named in no protected branch rule; anything it cannot read refuses. The scope
// still allows other api calls (pushes to unprotected branches, pipelines on unprotected refs, MR and
// issue edits, and for Maintainer rule and CI changes); the broker never makes them.

const gitlabOperationVariable = "NIWA_OP"

var (
	gitlabUsername = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_.-]{0,254}$`)

	gitlabApplyMissing    = forgeAppIssue{409, "apply_token_missing", "Install this project's access token under the gateway's forge.instances apply_token_files, then check again."}
	gitlabApplyRejected   = forgeAppIssue{409, "apply_token_rejected", "GitLab rejected the project access token: create a replacement, swap its file and revoke the old one."}
	gitlabTokenInvalid    = forgeAppIssue{409, "apply_token_invalid", "Use an active, unexpired project access token with only the api scope."}
	gitlabRoleInvalid     = forgeAppIssue{409, "apply_role_invalid", "Give the project access token the Developer role, or Maintainer only where the target's merge rule requires it."}
	gitlabRoleTooHigh     = forgeAppIssue{409, "apply_role_too_high", "Recreate the project access token with the Developer role: the target's merge rule allows Developers."}
	gitlabUnprotected     = forgeAppIssue{409, "target_unprotected", "Protect the target branch in the project's repository settings."}
	gitlabPushable        = forgeAppIssue{409, "target_pushable", "Remove push and force push for the token's role from every protected branch rule matching the target."}
	gitlabBotNamed        = forgeAppIssue{409, "bot_in_branch_rule", "Remove the project access token's bot user from every protected branch rule."}
	gitlabMergeDenied     = forgeAppIssue{409, "merge_not_allowed", "Allow the token's role to merge into the target branch."}
	gitlabVariablesRole   = forgeAppIssue{409, "pipeline_variables_role", "Allow the token's role to use pipeline variables in the project's CI/CD settings, or do not operate on this project."}
	gitlabRulesUnreadable = forgeAppIssue{503, "rules_unreadable", "Restore the token's read access to the project, its membership, protected branches and CI/CD settings; the gateway refuses what it cannot read."}

	// Roles allowed to set pipeline variables, by the project's minimum override role.
	gitlabVariableRoles = map[string]int{"developer": 30, "maintainer": 40, "owner": 50, "no_one_allowed": math.MaxInt}
)

func (g *gitlabForge) writeConfigured() bool { return len(g.apply) > 0 }

// withWriteToken passes the repository's standing project access token; the gateway never mints or rotates it.
func (g *gitlabForge) withWriteToken(_ context.Context, repo, kind string, use func(string) error) error {
	token := g.apply[repo]
	if token == "" || (kind != "merge" && kind != forgeDispatch) {
		return gitlabApplyMissing
	}
	if use == nil {
		return nil
	}
	return use(token)
}

type gitlabTokenFacts struct {
	ID, UserID int64
	Expires    string
	Rejected   bool
}

// selfToken verifies the token's own record; facts for the expiry notice are returned even on refusal.
func (g *gitlabForge) selfToken(ctx context.Context, token string) (gitlabTokenFacts, error) {
	var t struct {
		ID        int64    `json:"id"`
		UserID    int64    `json:"user_id"`
		Active    *bool    `json:"active"`
		Revoked   *bool    `json:"revoked"`
		Scopes    []string `json:"scopes"`
		ExpiresAt *string  `json:"expires_at"`
	}
	var facts gitlabTokenFacts
	status, _ := g.getAs(ctx, token, "/personal_access_tokens/self", &t)
	if status == 401 || status == 403 {
		facts.Rejected = true
		return facts, gitlabApplyRejected
	}
	if status == 200 && t.ID > 0 {
		facts.ID, facts.UserID = t.ID, t.UserID
		if t.ExpiresAt != nil {
			if _, err := time.Parse(time.DateOnly, *t.ExpiresAt); err == nil {
				facts.Expires = *t.ExpiresAt
			}
		}
	}
	// An unknown expiry is unknown, never "never expires".
	if status != 200 || t.ID <= 0 || !isTrue(t.Active) || !isFalse(t.Revoked) || !slices.Equal(t.Scopes, []string{"api"}) ||
		facts.Expires == "" || facts.Expires <= g.now().UTC().Format(time.DateOnly) {
		return facts, gitlabTokenInvalid
	}
	return facts, nil
}

// gitlabAccess is one entry of a protected branch rule.
type gitlabAccess struct {
	Level     *int   `json:"access_level"`
	UserID    *int64 `json:"user_id"`
	GroupID   *int64 `json:"group_id"`
	DeployKey *int64 `json:"deploy_key_id"`
}

// role is the role an entry admits by role alone, or 0 for no one and for named users, groups and keys.
func (a gitlabAccess) role() int {
	if a.Level == nil || a.UserID != nil || a.GroupID != nil || a.DeployKey != nil {
		return 0
	}
	return *a.Level
}

type gitlabBranchRule struct {
	Name      string          `json:"name"`
	Push      *[]gitlabAccess `json:"push_access_levels"`
	Merge     *[]gitlabAccess `json:"merge_access_levels"`
	Unprotect []gitlabAccess  `json:"unprotect_access_levels"` // Premium only
}

// matches applies GitLab's wildcard rule names, where * matches any characters, slashes included.
func (r gitlabBranchRule) matches(branch string) bool {
	parts := strings.Split(r.Name, "*")
	for i := range parts {
		parts[i] = regexp.QuoteMeta(parts[i])
	}
	return regexp.MustCompile("^" + strings.Join(parts, ".*") + "$").MatchString(branch)
}

func noNextPage(header http.Header) bool {
	return header.Get("X-Next-Page") == "" && !strings.Contains(header.Get("Link"), `rel="next"`)
}

// guard refuses unless the token's bot can merge into target by its role, while neither its role nor the
// bot itself may push or force-push there or is named in a rule. Operate also needs the token's role to
// set pipeline variables. When several rules match, GitLab applies the most permissive one.
func (g *gitlabForge) guard(ctx context.Context, token, repo, target string, operate bool) error {
	facts, err := g.selfToken(ctx, token)
	if err != nil {
		return err
	}
	var user struct {
		ID       int64  `json:"id"`
		Username string `json:"username"`
		State    string `json:"state"`
		Bot      *bool  `json:"bot"`
	}
	if status, _ := g.getAs(ctx, token, "/user", &user); status != 200 || user.ID != facts.UserID || user.State != "active" ||
		!isTrue(user.Bot) || !gitlabUsername.MatchString(user.Username) {
		return gitlabTokenInvalid
	}
	var project struct {
		ID            int64   `json:"id"`
		Path          string  `json:"path_with_namespace"`
		Archived      *bool   `json:"archived"`
		VariablesRole *string `json:"ci_pipeline_variables_minimum_override_role"`
	}
	if status, _ := g.getAs(ctx, token, gitlabProjectPath(repo), &project); status != 200 || project.ID <= 0 ||
		!strings.EqualFold(project.Path, repo) || !isFalse(project.Archived) {
		return gitlabRulesUnreadable
	}
	var member struct {
		ID    int64           `json:"id"`
		Level *int            `json:"access_level"`
		Role  json.RawMessage `json:"member_role"`
	}
	status, _ := g.getAs(ctx, token, fmt.Sprintf("/projects/%d/members/all/%d", project.ID, user.ID), &member)
	if status != 200 || member.ID != user.ID || member.Level == nil || !absentOrNull(member.Role) {
		return gitlabRulesUnreadable
	}
	role := *member.Level
	if role != 30 && role != 40 {
		return gitlabRoleInvalid
	}
	var branch struct {
		Name      string `json:"name"`
		Protected *bool  `json:"protected"`
		CanPush   *bool  `json:"can_push"`
	}
	status, _ = g.getAs(ctx, token, fmt.Sprintf("/projects/%d/repository/branches/%s", project.ID, url.PathEscape(target)), &branch)
	switch {
	case status != 200 || branch.Name != target || branch.Protected == nil || branch.CanPush == nil:
		return gitlabRulesUnreadable
	case !*branch.Protected:
		return gitlabUnprotected
	case *branch.CanPush:
		return gitlabPushable
	}
	// shortcut: one page of 100 rules; a longer list refuses as unreadable until pagination is needed.
	var rules []gitlabBranchRule
	status, header := g.getAs(ctx, token, fmt.Sprintf("/projects/%d/protected_branches?per_page=100", project.ID), &rules)
	if status != 200 || rules == nil || !noNextPage(header) {
		return gitlabRulesUnreadable
	}
	merge, matched := math.MaxInt, false
	for _, rule := range rules {
		// The bot is named nowhere: a rule on another branch would let the token write there.
		for _, entries := range [][]gitlabAccess{deref(rule.Push), deref(rule.Merge), rule.Unprotect} {
			if slices.ContainsFunc(entries, func(a gitlabAccess) bool { return a.UserID != nil && *a.UserID == user.ID }) {
				return gitlabBotNamed
			}
		}
		if !rule.matches(target) {
			continue
		}
		matched = true
		if rule.Push == nil || rule.Merge == nil {
			return gitlabRulesUnreadable
		}
		// Force push needs push access, so refusing push for the role refuses both.
		if slices.ContainsFunc(*rule.Push, func(a gitlabAccess) bool { return a.role() > 0 && a.role() <= role }) {
			return gitlabPushable
		}
		for _, a := range *rule.Merge {
			if level := a.role(); level > 0 && level < merge {
				merge = level
			}
		}
	}
	switch {
	case !matched:
		return gitlabUnprotected
	case merge > role:
		return gitlabMergeDenied
	case role > 30 && merge <= 30:
		return gitlabRoleTooHigh
	}
	if operate {
		if project.VariablesRole == nil {
			return gitlabRulesUnreadable
		}
		need, known := gitlabVariableRoles[*project.VariablesRole]
		if !known {
			return gitlabRulesUnreadable
		}
		if need > role {
			return gitlabVariablesRole
		}
	}
	return nil
}

func (g *gitlabForge) checkMerge(ctx context.Context, token string, o forgeOperation) error {
	return g.guard(ctx, token, o.Repository, o.Base, false)
}

func deref(entries *[]gitlabAccess) []gitlabAccess {
	if entries == nil {
		return nil
	}
	return *entries
}

func (g *gitlabForge) checkWorkflow(ctx context.Context, token, repo string, scope ownerWorkflowScope) error {
	if !scope.validFor(true, true) {
		return gitlabRulesUnreadable
	}
	return g.guard(ctx, token, repo, scope.Ref, true)
}

// projectID resolves repo with token; a 200 for another path is unverifiable.
func (g *gitlabForge) projectID(ctx context.Context, token, repo string) (int64, bool) {
	var p struct {
		ID   int64  `json:"id"`
		Path string `json:"path_with_namespace"`
	}
	status, _ := g.getAs(ctx, token, gitlabProjectPath(repo), &p)
	return p.ID, status == 200 && p.ID > 0 && strings.EqualFold(p.Path, repo)
}

// readMerge reads the MR in the neutral merge view; its author is the numeric user ID.
// diff_refs must agree with the head, so a half-updated MR is unverifiable rather than merged on.
func (g *gitlabForge) readMerge(ctx context.Context, token string, o forgeOperation) (mergePull, bool) {
	var pr mergePull
	id, ok := g.projectID(ctx, token, o.Repository)
	if !ok {
		return pr, false
	}
	var m struct {
		gitlabChange
		DiffRefs *struct {
			HeadSHA string `json:"head_sha"`
		} `json:"diff_refs"`
	}
	status, _ := g.getAs(ctx, token, fmt.Sprintf("/projects/%d/merge_requests/%d", id, o.PullRequest), &m)
	view, ok := m.view()
	if status != 200 || !ok || m.IID != o.PullRequest || m.TargetProjectID != id || m.Author.ID <= 0 ||
		m.DiffRefs == nil || m.DiffRefs.HeadSHA != m.SHA || !forgeHead.MatchString(m.SHA) {
		return pr, false
	}
	pr.Number, pr.State, pr.Merged = view.Number, view.State, view.Merged
	pr.Base.Ref, pr.Head.SHA = m.TargetBranch, m.SHA
	pr.User.Login = strconv.FormatInt(m.Author.ID, 10)
	return pr, true
}

// merge sends the merge pinned to the signed head. It never asks for auto-merge: a 200 that did not
// merge now (GitLab may have queued one) stays unknown instead of done.
func (g *gitlabForge) merge(ctx context.Context, token string, o forgeOperation) string {
	id, ok := g.projectID(ctx, token, o.Repository)
	if !ok {
		return forgeRejected // nothing was sent
	}
	body, _ := json.Marshal(map[string]any{"sha": o.Head, "squash": o.Method == "squash", "should_remove_source_branch": false})
	res, err := g.requestAs(ctx, token, http.MethodPut, fmt.Sprintf("/projects/%d/merge_requests/%d/merge", id, o.PullRequest), body)
	if err != nil {
		return forgeSent
	}
	defer res.Body.Close()
	var reply struct {
		State string `json:"state"`
	}
	switch {
	case res.StatusCode == 200 && readBoundedJSON(res.Body, 1<<20, &reply) == nil && reply.State == "merged":
		return mergeAccepted
	case res.StatusCode == 405 || res.StatusCode == 406 || res.StatusCode == 409 || forgeHTTPRejection(res.StatusCode):
		return forgeRejected // 409: the head moved from the signed SHA
	default:
		return forgeSent
	}
}

// dispatchActor is the token's bot username, which filters pipelines on reconciliation.
func (g *gitlabForge) dispatchActor(ctx context.Context, token string) string {
	var user struct {
		Username string `json:"username"`
		Bot      *bool  `json:"bot"`
	}
	if status, _ := g.getAs(ctx, token, "/user", &user); status != 200 || !isTrue(user.Bot) || !gitlabUsername.MatchString(user.Username) {
		return ""
	}
	return user.Username
}

// sendDispatch creates one pipeline on the signed ref with the signed variables plus NIWA_OP.
func (g *gitlabForge) sendDispatch(ctx context.Context, token string, e *forgeEntry) {
	o := e.Operation
	id, ok := g.projectID(ctx, token, o.Repository)
	if !ok {
		e.State = forgeNotDone // nothing was sent
		return
	}
	inputs := *o.Dispatch.Inputs
	var variables []map[string]string
	for _, key := range slices.Sorted(maps.Keys(inputs)) {
		value, _ := inputs[key].(string)
		variables = append(variables, map[string]string{"key": key, "value": value, "variable_type": "env_var"})
	}
	variables = append(variables, map[string]string{"key": gitlabOperationVariable, "value": o.dispatchMarker(), "variable_type": "env_var"})
	body, _ := json.Marshal(map[string]any{"ref": o.Dispatch.Ref, "variables": variables})
	res, err := g.requestAs(ctx, token, http.MethodPost, fmt.Sprintf("/projects/%d/pipeline", id), body)
	if err != nil {
		return
	}
	defer res.Body.Close()
	var pipeline struct {
		ID int64 `json:"id"`
	}
	if res.StatusCode == 201 && readBoundedJSON(res.Body, 1<<20, &pipeline) == nil && pipeline.ID > 0 {
		e.Dispatch.RunID, e.State = pipeline.ID, forgeDone
	} else if forgeHTTPRejection(res.StatusCode) {
		e.State = forgeNotDone
	}
}

// observeDispatch reconciles a lost response by exactly one pipeline whose NIWA_OP is this operation's
// marker, among the bot's API pipelines on the ref since the intent; anything else stays unknown.
func (g *gitlabForge) observeDispatch(ctx context.Context, token string, e *forgeEntry) {
	e.State = forgeUnknown
	o, ev := e.Operation, e.Dispatch
	id, ok := g.projectID(ctx, token, o.Repository)
	if !ok {
		return
	}
	query := url.Values{"ref": {o.Dispatch.Ref}, "source": {"api"}, "username": {ev.Actor}, "order_by": {"id"}, "sort": {"desc"},
		"updated_after": {ev.Started.Format(time.RFC3339)}, "per_page": {strconv.Itoa(dispatchRunLimit)}}
	var pipelines []struct {
		ID      int64     `json:"id"`
		Ref     string    `json:"ref"`
		Source  string    `json:"source"`
		Created time.Time `json:"created_at"`
	}
	status, header := g.getAs(ctx, token, fmt.Sprintf("/projects/%d/pipelines?%s", id, query.Encode()), &pipelines)
	if status != 200 || pipelines == nil || len(pipelines) > dispatchRunLimit || !noNextPage(header) {
		return
	}
	var candidates, matches []int64
	complete := true
	for _, p := range pipelines {
		if p.ID <= 0 || p.Ref != o.Dispatch.Ref || p.Source != "api" || p.Created.Before(ev.Started) {
			continue
		}
		candidates = append(candidates, p.ID)
		var variables []struct {
			Key   string `json:"key"`
			Value string `json:"value"`
		}
		status, header := g.getAs(ctx, token, fmt.Sprintf("/projects/%d/pipelines/%d/variables", id, p.ID), &variables)
		if status != 200 || variables == nil || !noNextPage(header) {
			complete = false // an unread candidate could also carry the marker
			continue
		}
		for _, v := range variables {
			if v.Key == gitlabOperationVariable && v.Value == o.dispatchMarker() {
				matches = append(matches, p.ID)
			}
		}
	}
	ev.Candidates = candidates
	if len(matches) == 1 && complete {
		ev.RunID, ev.Candidates, e.State = matches[0], nil, forgeDone
	}
}
