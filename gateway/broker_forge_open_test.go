package main

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"strings"
	"sync"
	"testing"
)

const (
	openBranch = "niwa/a/assignment/issue-12"
	openHead   = "0123456789abcdef0123456789abcdef01234567"
)

func openOperation(mutate func(map[string]any)) []byte {
	o := map[string]any{"schema": 1, "operation_id": "e03-pr-open", "kind": "pr_open", "repository": "owner/project",
		"thread": "github:owner/project/issue/12", "branch": openBranch, "head": openHead, "fork": "agent/project",
		"base": "main", "approved": map[string]any{"title": "Approved title", "body": "Approved body\n"}}
	if mutate != nil {
		mutate(o)
	}
	data, _ := json.Marshal(o)
	return data
}

// fakeOpenGitHub serves the agent's PR listing and accepts one PR creation.
type fakeOpenGitHub struct {
	mu        sync.Mutex
	prs       []map[string]any
	posts     int
	headMoved bool
	// onPost decides the POST status and whether GitHub actually created the PR.
	onPost func() (int, bool)
}

func openPRJSON(state, title string) map[string]any {
	return map[string]any{"number": 43, "state": state, "title": title, "body": "Approved body\n", "user": map[string]any{"id": 123},
		"html_url": "https://github.com/owner/project/pull/43", "merge_commit_sha": nil, "closed_at": nil, "merged_at": nil,
		"head": map[string]any{"ref": openBranch, "sha": openHead, "repo": map[string]any{"full_name": "agent/project"}},
		"base": map[string]any{"ref": "main", "sha": strings.Repeat("a", 40), "repo": map[string]any{"full_name": "owner/project"}}}
}

func (g *fakeOpenGitHub) serve(t *testing.T) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		g.mu.Lock()
		defer g.mu.Unlock()
		if r.Header.Get("Authorization") != "Bearer "+fakeForgePAT {
			t.Error("forge read without the gateway PAT")
		}
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/repos/agent/project/git/matching-refs/heads/"+openBranch:
			head := openHead
			if g.headMoved {
				head = strings.Repeat("d", 40)
			}
			json.NewEncoder(w).Encode([]any{map[string]any{"ref": "refs/heads/" + openBranch, "object": map[string]any{"sha": head, "type": "commit"}}})
		case r.Method == http.MethodGet && r.URL.Path == "/repos/owner/project/pulls":
			q := r.URL.Query()
			if q.Get("head") != "agent:"+openBranch || q.Get("state") != "all" || q.Get("per_page") != "100" {
				t.Errorf("unexpected PR listing query %q", r.URL.RawQuery)
			}
			json.NewEncoder(w).Encode(append([]map[string]any{}, g.prs...))
		case r.Method == http.MethodPost && r.URL.Path == "/repos/owner/project/pulls":
			g.posts++
			var payload map[string]any
			if err := readBoundedJSON(r.Body, 4096, &payload); err != nil || len(payload) != 5 || payload["head"] != "agent:"+openBranch ||
				payload["base"] != "main" || payload["title"] != "Approved title" || payload["body"] != "Approved body\n" || payload["maintainer_can_modify"] != false {
				t.Errorf("POST did not send exactly the approved PR: %v", payload)
			}
			status, created := g.onPost()
			if created {
				g.prs = append(g.prs, openPRJSON("open", "Approved title"))
			}
			w.WriteHeader(status)
			io.WriteString(w, fakeForgePAT) // never relayed
		default:
			t.Errorf("unexpected upstream request %s %s", r.Method, r.URL)
			w.WriteHeader(500)
		}
	}
}

func startOpenBroker(t *testing.T, g *fakeOpenGitHub) (*broker, *http.Client) {
	t.Helper()
	c, inbox := forgeTestConfig(t, g.serve(t))
	p := c.Forge.Repositories["owner/project"]
	p.Operations = []string{forgeKind, forgeOpen}
	c.Forge.Repositories["owner/project"] = p
	grant := bytes.Replace(forgeGolden(t, "forge-grant"), []byte(`["pr_update"]`), []byte(`["pr_open"]`), 1)
	if err := os.WriteFile(grantPath(inbox, fakeNonce), grant, 0640); err != nil {
		t.Fatal(err)
	}
	b, _ := startTestBroker(t, c, inbox, forgeClock)
	return b, brokerClient(t, c.Forge.Socket)
}

func forgeTestRequest(t *testing.T, client *http.Client, route, nonce string, body []byte) (int, []byte) {
	t.Helper()
	r, _ := http.NewRequest(http.MethodPost, "http://forge"+route, bytes.NewReader(body))
	if nonce != "" {
		r.Header.Set("X-Niwa-Run", nonce)
	}
	response, err := client.Do(r)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	data, _ := io.ReadAll(response.Body)
	if bytes.Contains(data, []byte(fakeForgePAT)) {
		t.Fatal("forge response relayed credential or raw provider content")
	}
	return response.StatusCode, data
}

func openOutcome(t *testing.T, forge *http.Client, route string) string {
	t.Helper()
	status, data := forgeTestRequest(t, forge, route, fakeNonce, openOperation(nil))
	var receipt forgeReceipt
	if status != 200 || json.Unmarshal(data, &receipt) != nil || receipt.Kind != forgeOpen {
		t.Fatalf("expected a pr_open receipt, got HTTP %d: %s", status, data)
	}
	return receipt.Outcome
}

func TestForgePROpenRecordsAndRecovers(t *testing.T) {
	g := &fakeOpenGitHub{onPost: func() (int, bool) { return 201, true }}
	_, forge := startOpenBroker(t, g)
	if status, data := forgeTestRequest(t, forge, forgeReceiptRoute, fakeNonce, openOperation(nil)); status != 404 || g.posts != 0 {
		t.Fatalf("receipt route without intent: HTTP %d %s, posts %d", status, data, g.posts)
	}
	for _, tc := range []struct {
		name   string
		status int
		mutate func(map[string]any)
	}{
		{"other base", 403, func(o map[string]any) { o["base"] = "develop" }},
		{"other fork", 403, func(o map[string]any) { o["fork"] = "mallory/project" }},
		{"other head than granted", 403, func(o map[string]any) { o["head"] = strings.Repeat("f", 40) }},
		{"extra field", 400, func(o map[string]any) { o["pull_request"] = 1 }},
		{"missing base", 400, func(o map[string]any) { delete(o, "base") }},
		{"extra text field", 400, func(o map[string]any) { o["approved"] = map[string]any{"title": "t", "body": "b", "x": 1} }},
	} {
		if status, data := forgeTestRequest(t, forge, forgeRoute, fakeNonce, openOperation(tc.mutate)); status != tc.status {
			t.Errorf("%s: HTTP %d %s", tc.name, status, data)
		}
	}
	if g.posts != 0 {
		t.Fatal("refused pr_open reached GitHub")
	}
	if got := openOutcome(t, forge, forgeRoute); got != forgeDone || g.posts != 1 {
		t.Fatalf("pr_open outcome %s after %d posts", got, g.posts)
	}
	// Both the write route and the read-only receipt route replay the ledger without another write.
	for _, route := range []string{forgeRoute, forgeReceiptRoute} {
		if got := openOutcome(t, forge, route); got != forgeDone || g.posts != 1 {
			t.Fatalf("%s replay: %s after %d posts", route, got, g.posts)
		}
	}
}

func TestForgePROpenRequiresReviewedHeadAndRecordedIntent(t *testing.T) {
	t.Run("changed fork head", func(t *testing.T) {
		g := &fakeOpenGitHub{headMoved: true, onPost: func() (int, bool) { return 201, true }}
		_, forge := startOpenBroker(t, g)
		if got := openOutcome(t, forge, forgeRoute); got != forgeUnknown || g.posts != 0 {
			t.Fatalf("changed fork head yielded %s after %d posts", got, g.posts)
		}
	})
	t.Run("matching PR without intent", func(t *testing.T) {
		g := &fakeOpenGitHub{prs: []map[string]any{openPRJSON("open", "Approved title")}}
		_, forge := startOpenBroker(t, g)
		if status, data := forgeTestRequest(t, forge, forgeReceiptRoute, fakeNonce, openOperation(nil)); status != 404 {
			t.Fatalf("minted a receipt without a recorded PR intent: HTTP %d %s", status, data)
		}
	})
}

func TestForgePROpenOutcomes(t *testing.T) {
	for _, tc := range []struct {
		name     string
		existing []map[string]any
		post     func() (int, bool)
		want     string
		posts    int
	}{
		{"lost response after creation", nil, func() (int, bool) { return 502, true }, forgeDone, 1},
		{"lost response without creation", nil, func() (int, bool) { return 502, false }, forgeUnknown, 1},
		{"definite rejection", nil, func() (int, bool) { return 422, false }, forgeNotDone, 1},
		{"already open with approved text", []map[string]any{openPRJSON("open", "Approved title")}, nil, forgeDone, 0},
		{"open with other text", []map[string]any{openPRJSON("open", "Other title")}, nil, forgeUnknown, 0},
		{"closed PR on branch", []map[string]any{openPRJSON("closed", "Approved title")}, nil, forgeUnknown, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			g := &fakeOpenGitHub{prs: tc.existing, onPost: tc.post}
			_, forge := startOpenBroker(t, g)
			if got := openOutcome(t, forge, forgeRoute); got != tc.want || g.posts != tc.posts {
				t.Fatalf("outcome %s after %d posts", got, g.posts)
			}
		})
	}
}

func forgeReadFake(t *testing.T, mutate func(path string, v map[string]any)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.Header.Get("Authorization") != "Bearer "+fakeForgePAT {
			t.Errorf("forge read sent %s without the gateway PAT", r.Method)
		}
		perms := func(push bool) map[string]any {
			return map[string]any{"admin": false, "maintain": false, "push": push, "pull": true}
		}
		responses := map[string]any{
			"/user": map[string]any{"login": "Agent", "id": 123},
			"/repos/owner/project": map[string]any{"full_name": "owner/project", "id": 9, "default_branch": "main", "private": false,
				"archived": false, "disabled": false, "has_pull_requests": true, "owner": map[string]any{"login": "owner", "id": 1, "type": "User"},
				"permissions": perms(false)},
			"/repos/agent/project": map[string]any{"full_name": "agent/project", "id": 10, "fork": true, "private": false,
				"owner": map[string]any{"login": "agent", "id": 123}, "parent": map[string]any{"full_name": "owner/project", "id": 9},
				"permissions": perms(true)},
			"/repos/owner/project/pulls/7": map[string]any{"number": 7, "state": "closed", "merged": true, "title": "Source", "body": nil,
				"merge_commit_sha": strings.Repeat("c", 40), "closed_at": "2026-11-30T00:00:00Z", "merged_at": "2026-11-30T00:00:00Z",
				"user": map[string]any{"id": 5, "login": "someone"}, "head": map[string]any{"ref": "feature", "sha": strings.Repeat("d", 40), "repo": nil},
				"base": map[string]any{"ref": "main", "sha": strings.Repeat("e", 40), "repo": map[string]any{"full_name": "owner/project"}}},
			"/repos/owner/project/git/matching-refs/heads/main":          []any{map[string]any{"ref": "refs/heads/main", "object": map[string]any{"sha": strings.Repeat("b", 40), "type": "commit"}}},
			"/repos/agent/project/git/matching-refs/heads/" + openBranch: []any{},
			"/repos/owner/project/pulls":                                 []any{},
		}
		body, ok := responses[r.URL.Path]
		if !ok {
			w.WriteHeader(404)
			return
		}
		if v, isMap := body.(map[string]any); isMap && mutate != nil {
			mutate(r.URL.Path, v)
			if v["status"] == 404 {
				w.WriteHeader(404)
				return
			}
		}
		if r.URL.Path == "/user" {
			w.Header().Set("X-OAuth-Scopes", "public_repo, workflow")
			if mutate != nil {
				v := map[string]any{"scopes": "public_repo, workflow"}
				mutate("scopes", v)
				w.Header().Set("X-OAuth-Scopes", v["scopes"].(string))
			}
		}
		json.NewEncoder(w).Encode(body)
	}
}

func startReadBroker(t *testing.T, mutate func(string, map[string]any)) *http.Client {
	t.Helper()
	c, inbox := forgeTestConfig(t, forgeReadFake(t, mutate))
	startTestBroker(t, c, inbox, forgeClock)
	return brokerClient(t, c.Forge.Socket)
}

func TestForgeReadTypedFacts(t *testing.T) {
	forge := startReadBroker(t, nil)
	read := func(body string) (int, string) {
		status, data := forgeTestRequest(t, forge, forgeReadRoute, "", []byte(body))
		return status, strings.TrimSpace(string(data))
	}
	for _, tc := range []struct{ body, want string }{
		{`{"schema":1,"kind":"check","repository":"Owner/Project"}`,
			`{"agent_id":123,"agent_login":"Agent","default_branch":"main","fork":"agent/project","ok":true,"repository":"owner/project"}`},
		{`{"schema":1,"kind":"ref","repository":"owner/project","side":"upstream","branch":"main"}`, `{"sha":"` + strings.Repeat("b", 40) + `"}`},
		{`{"schema":1,"kind":"ref","repository":"owner/project","side":"fork","branch":"` + openBranch + `"}`, `{"sha":null}`},
		{`{"schema":1,"kind":"branch_pull_request","repository":"owner/project","branch":"` + openBranch + `"}`, `{"pull_request":null}`},
	} {
		if status, got := read(tc.body); status != 200 || got != tc.want {
			t.Errorf("%s: HTTP %d %s", tc.body, status, got)
		}
	}
	status, got := read(`{"schema":1,"kind":"pull_request","repository":"owner/project","number":7}`)
	var pr map[string]any
	if status != 200 || json.Unmarshal([]byte(got), &pr) != nil || pr["merged"] != true || pr["merge_commit_sha"] != strings.Repeat("c", 40) ||
		pr["body"] != nil || pr["user"].(map[string]any)["id"] != float64(5) || pr["base"].(map[string]any)["repo"].(map[string]any)["full_name"] != "owner/project" {
		t.Errorf("source PR read: HTTP %d %s", status, got)
	}
	if _, leaked := pr["login"]; leaked || strings.Contains(got, "someone") {
		t.Error("PR read relayed untyped fields")
	}
	for body, want := range map[string]int{
		`{"schema":1,"kind":"ref","repository":"owner/project","side":"upstream","branch":"develop"}`: 400,
		`{"schema":1,"kind":"ref","repository":"owner/project","side":"fork","branch":"niwa/other"}`:  400,
		`{"schema":1,"kind":"check","repository":"owner/project","extra":1}`:                          400,
		`{"schema":1,"kind":"write","repository":"owner/project"}`:                                    400,
		`{"schema":1,"kind":"check","repository":"other/project"}`:                                    403,
		`{"schema":1,"kind":"pull_request","repository":"owner/project","number":8}`:                  404,
	} {
		if status, got := read(body); status != want {
			t.Errorf("%s: HTTP %d %s", body, status, got)
		}
	}
}

func TestForgeCheckRefusals(t *testing.T) {
	for reason, mutate := range map[string]func(string, map[string]any){
		"wrong-token-owner":    func(p string, v map[string]any) { setIf(p == "/user", v, "id", 124) },
		"token-scope":          func(p string, v map[string]any) { setIf(p == "scopes", v, "scopes", "repo") },
		"upstream-permissions": func(p string, v map[string]any) { setIf(p == "/repos/owner/project", v, "permissions", nil) },
		"pr-policy": func(p string, v map[string]any) {
			setIf(p == "/repos/owner/project", v, "pull_request_creation_policy", "collaborators_only")
		},
		"fork-policy":      func(p string, v map[string]any) { delIf(p == "/repos/owner/project", v, "private") },
		"agent-fork":       func(p string, v map[string]any) { setIf(p == "/repos/agent/project", v, "fork", false) },
		"fork-parent":      func(p string, v map[string]any) { setIf(p == "/repos/agent/project", v, "parent", nil) },
		"fork-permissions": func(p string, v map[string]any) { setIf(p == "/repos/agent/project", v, "permissions", nil) },
		"base-mismatch":    func(p string, v map[string]any) { setIf(p == "/repos/owner/project", v, "default_branch", "trunk") },
	} {
		forge := startReadBroker(t, mutate)
		status, data := forgeTestRequest(t, forge, forgeReadRoute, "", []byte(`{"schema":1,"kind":"check","repository":"owner/project"}`))
		if want := `{"ok":false,"reason":"` + reason + `"}`; status != 200 || strings.TrimSpace(string(data)) != want {
			t.Errorf("%s: HTTP %d %s", reason, status, data)
		}
	}
}

func TestForgeCheckReportsAMissingForkForCreation(t *testing.T) {
	check := func(forking any) string {
		forge := startReadBroker(t, func(p string, v map[string]any) {
			setIf(p == "/repos/agent/project", v, "status", 404)
			setIf(p == "/repos/owner/project", v, "allow_forking", forking)
		})
		_, data := forgeTestRequest(t, forge, forgeReadRoute, "", []byte(`{"schema":1,"kind":"check","repository":"owner/project"}`))
		return strings.TrimSpace(string(data))
	}
	if got := check(true); got != `{"agent_id":123,"agent_login":"Agent","default_branch":"main","fork":"agent/project","fork_needed":true,"ok":true,"repository":"owner/project"}` {
		t.Errorf("forkable upstream: %s", got)
	}
	if got := check(false); got != `{"ok":false,"reason":"fork-policy"}` {
		t.Errorf("unforkable upstream: %s", got)
	}
}

func TestForgeCheckRequiresWorkflowScope(t *testing.T) {
	forge := startReadBroker(t, func(p string, v map[string]any) {
		setIf(p == "scopes", v, "scopes", "public_repo")
	})
	status, data := forgeTestRequest(t, forge, forgeReadRoute, "", []byte(`{"schema":1,"kind":"check","repository":"owner/project"}`))
	if status != 200 || strings.TrimSpace(string(data)) != `{"ok":false,"reason":"token-scope"}` {
		t.Fatalf("HTTP %d %s", status, data)
	}
}

func setIf(ok bool, v map[string]any, key string, value any) {
	if ok {
		v[key] = value
	}
}

func delIf(ok bool, v map[string]any, key string) {
	if ok {
		delete(v, key)
	}
}

func TestForgeProductionUsesFixedGitHubOnlyWhenIsolated(t *testing.T) {
	c, inbox := forgeTestConfig(t, func(http.ResponseWriter, *http.Request) { t.Error("startup reached GitHub") })
	c.TestUpstream, c.Forge.TestUpstream = "", ""
	b, err := openBroker(c, inbox, defaultStateDir(inbox), false, forgeClock)
	if err != nil {
		t.Fatal(err)
	}
	if b.forge.api != githubAPI || b.forge.git != githubGit {
		t.Errorf("production forge origins %q %q", b.forge.api, b.forge.git)
	}
	b.close()
	c.Isolation = "same_user"
	if b, err := openBroker(c, inbox, defaultStateDir(inbox), false, forgeClock); err == nil || !strings.Contains(err.Error(), "isolated gateway") {
		if b != nil {
			b.close()
		}
		t.Fatal("same-user gateway loaded a forge credential", err)
	}
}
