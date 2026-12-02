package main

import (
	"bytes"
	"encoding/json"
	"encoding/pem"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
)

const (
	labRepo   = "team/project"
	labFork   = "bot/project"
	labThread = "lab:team/project/issues/12"
	labBranch = "niwa/a/assignment/issue-12"
	labHead   = "0123456789abcdef0123456789abcdef01234567"
	labLease  = "fedcba9876543210fedcba9876543210fedcba98"
)

// fakeGitLabBroker is one loopback TLS GitLab instance with its own CA and bot token.
type fakeGitLabBroker struct {
	t           *testing.T
	name, token string
	source      sourceConfig
	mu          sync.Mutex
	requests    []string
	writes      int
	forkRef     string // served when receive is empty; "" means absent
	receive     string // bare fork repository for real pushes
	mrs         []map[string]any
	mutate      func(path string, v map[string]any)
	intercept   func(w http.ResponseWriter, r *http.Request) bool
	apply       *fakeGitLabApply // the project access token's API; nil when none is provisioned
	notes       []map[string]any // MR 1's notes, oldest first
}

func newFakeGitLabBroker(t *testing.T, name string) *fakeGitLabBroker {
	t.Helper()
	f := &fakeGitLabBroker{t: t, name: name, token: "glpat-fake-bot-" + name, forkRef: labHead}
	server := httptest.NewTLSServer(http.HandlerFunc(f.serve))
	t.Cleanup(server.Close)
	dir := t.TempDir()
	ca := filepath.Join(dir, "ca.pem")
	writeFixture(t, ca, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: server.Certificate().Raw}), 0600)
	f.source = sourceConfig{sourceIdentity: sourceIdentity{Kind: "gitlab", BaseURL: server.URL + "/gitlab"},
		Name: name, CABundle: ca, TokenFile: filepath.Join(dir, "poll"), Repositories: []string{labRepo}}
	return f
}

func (f *fakeGitLabBroker) counts() (int, int) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.requests), f.writes
}

func (f *fakeGitLabBroker) mr(iid int64) map[string]any {
	for _, m := range f.mrs {
		if m["iid"] == iid {
			return m
		}
	}
	return nil
}

// editMR changes MR 1's text as author, writing GitLab's title and description system notes.
func (f *fakeGitLabBroker) editMR(author int64, title, description any) {
	m := f.mr(1)
	for _, change := range []struct {
		key, note string
		value     any
	}{{"title", "<p>changed title from <code>old</code> to <code>new</code></p>", title}, {"description", "changed the description", description}} {
		if m[change.key] != change.value {
			f.notes = append(f.notes, map[string]any{"id": 100 + len(f.notes), "system": true, "body": change.note,
				"author": map[string]any{"id": author}})
			m[change.key] = change.value
		}
	}
}

func (f *fakeGitLabBroker) serve(w http.ResponseWriter, r *http.Request) {
	if r.Header.Get("X-Niwa-Run") != "" || r.Header.Get("X-Niwa-Operation") != "" {
		f.t.Error("caller authorization reached GitLab")
	}
	path := strings.TrimPrefix(r.URL.EscapedPath(), "/gitlab")
	f.mu.Lock()
	defer f.mu.Unlock()
	f.requests = append(f.requests, r.Method+" "+path)
	if r.Method != http.MethodGet {
		f.writes++
	}
	if f.intercept != nil && f.intercept(w, r) {
		return
	}
	if path == "/"+labFork+".git/"+gitReceive {
		if user, token, ok := r.BasicAuth(); !ok || user != "oauth2" || token != f.token {
			f.t.Error("receive-pack without this instance's Basic credential")
		}
		w.Header().Set("Content-Type", gitReceiveMIME+"-result")
		cmd := exec.CommandContext(r.Context(), "git", "-c", "core.hooksPath=/dev/null", "receive-pack", "--stateless-rpc", f.receive)
		cmd.Stdin, cmd.Stdout = r.Body, w
		if err := cmd.Run(); err != nil {
			f.t.Errorf("receive-pack: %v", err)
		}
		return
	}
	if f.apply != nil && r.Header.Get("PRIVATE-TOKEN") == f.apply.token {
		f.apply.serve(f.t, w, r, strings.TrimPrefix(path, "/api/v4"))
		return
	}
	api, ok := strings.CutPrefix(path, "/api/v4")
	if !ok || r.Header.Get("PRIVATE-TOKEN") != f.token {
		f.t.Errorf("%s request without this instance's token: %s", f.name, path)
		w.WriteHeader(401)
		return
	}
	upstream := map[string]any{"id": 19, "path_with_namespace": labRepo, "default_branch": "main", "archived": false,
		"ci_config_path": "", "permissions": map[string]any{"project_access": nil, "group_access": map[string]any{"access_level": 20}}}
	var v any
	status := 200
	switch r.Method + " " + api {
	case "GET /user":
		v = map[string]any{"id": 42, "username": "bot", "state": "active", "locked": false, "external": false,
			"email": "primary@example.test", "commit_email": "42-bot@noreply.example.test"}
	case "GET /personal_access_tokens/self":
		v = map[string]any{"id": 71, "user_id": 42, "active": true, "revoked": false, "scopes": []string{"api"}, "expires_at": "2099-01-01"}
	case "GET /metadata":
		v = map[string]any{"enterprise": false}
	case "GET /version":
		v = map[string]any{"version": "18.11.0"}
	case "GET /projects/team%2Fproject":
		v = upstream
	case "GET /projects/bot%2Fproject":
		v = map[string]any{"id": 43, "path_with_namespace": labFork, "default_branch": "main", "forked_from_project": map[string]any{"id": 19}}
	case "GET /projects/19/members/all/42":
		status, v = 404, map[string]any{"message": "404 Not found"}
	case "GET /projects/19/repository/branches/main":
		v = map[string]any{"name": "main", "protected": true, "can_push": false}
	case "GET /projects/bot%2Fproject/repository/branches/" + url.PathEscape(labBranch):
		sha := f.forkRef
		if f.receive != "" {
			sha, _ = gitOutput(f.receive, "for-each-ref", "--format=%(objectname)", "refs/heads/"+labBranch)
		}
		if sha == "" {
			status, v = 404, map[string]any{"message": "404 Branch Not Found"}
		} else {
			v = map[string]any{"name": labBranch, "commit": map[string]any{"id": sha}}
		}
	case "GET /projects/19/merge_requests":
		// Another fork's MR on the same branch name must be filtered out client-side.
		list := []any{map[string]any{"iid": 9, "source_project_id": 77, "target_project_id": 19, "source_branch": r.URL.Query().Get("source_branch"),
			"state": "opened", "title": "Foreign", "description": "", "author": map[string]any{"id": 5}}}
		for _, m := range f.mrs {
			if m["source_branch"] == r.URL.Query().Get("source_branch") {
				list = append(list, m)
			}
		}
		v = list
	case "GET /projects/19/merge_requests/1":
		if m := f.mr(1); m != nil {
			c := clone(m)
			if _, ok := m["lock_version"]; !ok {
				c["lock_version"] = 0
			}
			if c["no_lock"] == true { // before GitLab 19.7
				delete(c, "lock_version")
			}
			delete(c, "no_lock")
			v = c
		} else {
			status, v = 404, map[string]any{}
		}
	case "GET /projects/19/merge_requests/1/notes":
		latest := []map[string]any{}
		for i := len(f.notes) - 1; i >= 0; i-- {
			latest = append(latest, f.notes[i])
		}
		v = latest
	case "POST /projects/43/merge_requests":
		var body map[string]any
		json.NewDecoder(r.Body).Decode(&body)
		if body["target_project_id"] != float64(19) || body["source_branch"] != labBranch || body["allow_collaboration"] != false {
			f.t.Errorf("unexpected MR payload %v", body)
		}
		m := map[string]any{"iid": int64(len(f.mrs) + 1), "title": body["title"], "description": body["description"], "state": "opened",
			"source_project_id": 43, "target_project_id": 19, "source_branch": labBranch, "target_branch": body["target_branch"],
			"sha": f.forkRef, "author": map[string]any{"id": 42}, "web_url": "https://lab.invalid/team/project/-/merge_requests/1"}
		f.mrs = append(f.mrs, m)
		status, v = 201, m
	case "PUT /projects/19/merge_requests/1":
		var body map[string]any
		json.NewDecoder(r.Body).Decode(&body)
		m := f.mr(1)
		version, _ := m["lock_version"].(int)
		if sent, ok := body["lock_version"]; ok && sent != float64(version) {
			status, v = 409, map[string]any{"message": "409 Conflict"}
			break
		}
		if m["title"] != body["title"] || m["description"] != body["description"] {
			m["lock_version"] = version + 1
		}
		f.editMR(42, body["title"], body["description"])
		v = m
	default:
		status, v = 404, map[string]any{}
	}
	if m, ok := v.(map[string]any); ok && f.mutate != nil {
		m = clone(m)
		f.mutate(api, m)
		if s, ok := m["_status"].(int); ok {
			status = s
			delete(m, "_status")
		}
		v = m
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}

func clone(m map[string]any) map[string]any {
	out := make(map[string]any, len(m))
	for k, v := range m {
		out[k] = v
	}
	return out
}

func gitOutput(dir string, args ...string) (string, error) {
	data, err := pushTestGitOutput(dir, args...)
	return strings.TrimSpace(string(data)), err
}

func gitlabBroker(t *testing.T, fakes ...*fakeGitLabBroker) (brokerConfig, string) {
	t.Helper()
	c, inbox := brokerFixture(t, func(w http.ResponseWriter, r *http.Request) {
		t.Errorf("unexpected GitHub or model request %s", r.URL)
	})
	root := filepath.Dir(inbox)
	dir := filepath.Join(root, "forge")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	c.Forge = &forgeConfig{Socket: filepath.Join(dir, "forge.sock"), TestUpstream: c.TestUpstream, Instances: map[string]forgeInstance{}}
	for _, f := range fakes {
		file := filepath.Join(root, f.name+"-bot-token")
		writeFixture(t, file, []byte(f.token), 0600)
		c.Forge.Instances[f.name] = forgeInstance{TokenFile: file, Repositories: map[string]forgeRepository{
			labRepo: {Fork: labFork, AgentID: 42, Base: "main", Branches: []string{"niwa/a/*/*"}, Operations: []string{forgeKind, forgeOpen, forgePush}},
		}}
		c.sources = append(c.sources, f.source)
	}
	return c, inbox
}

func gitlabGrant(t *testing.T, inbox, nonce string, scope map[string]any) {
	t.Helper()
	path := grantPath(inbox, nonce)
	if err := writeJSON(filepath.Dir(path), path, map[string]any{"schema": 1, "session_id": "f09", "allowance": "f09-publication",
		"run_key": nil, "routes": []string{"forge"}, "expires_at": "2026-12-01T10:05:00Z", "forge": scope}); err != nil {
		t.Fatal(err)
	}
}

// gitlabScope grants kind on f's instance and approved base URL; a nil f grants on github.
func gitlabScope(f *fakeGitLabBroker, kind string) map[string]any {
	scope := map[string]any{"repository": labRepo, "thread": labThread, "operations": []string{kind}, "branch": labBranch, "head": labHead}
	if f != nil {
		scope["instance"], scope["destination"] = f.name, f.source.BaseURL
	}
	if kind == forgePush {
		scope["lease"] = labLease
	}
	return scope
}

func gitlabOperation(instance, kind, id string, approved string) []byte {
	o := map[string]any{"schema": 1, "operation_id": id, "kind": kind, "repository": labRepo, "thread": labThread,
		"branch": labBranch, "head": labHead, "approved": map[string]any{"title": approved, "body": "Body of " + approved}}
	if instance != "" {
		o["instance"] = instance
	}
	if kind == forgeOpen {
		o["fork"], o["base"] = labFork, "main"
	} else {
		o["pull_request"] = 1
		o["previous"] = map[string]any{"title": "Opened", "body": "Body of Opened"}
	}
	data, _ := json.Marshal(o)
	return data
}

// gitlabRequest calls the forge socket and fails if any GitLab bot token appears in the response.
func gitlabRequest(t *testing.T, client *http.Client, method, route, nonce string, body []byte, fakes ...*fakeGitLabBroker) (int, []byte) {
	t.Helper()
	r, _ := http.NewRequest(method, "http://forge"+route, bytes.NewReader(body))
	if nonce != "" {
		r.Header.Set("X-Niwa-Run", nonce)
	}
	response, err := client.Do(r)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	data, _ := io.ReadAll(response.Body)
	for _, f := range fakes {
		if bytes.Contains(data, []byte(f.token)) {
			t.Fatal("credential in forge response")
		}
	}
	return response.StatusCode, data
}

func outcomeOf(t *testing.T, data []byte) forgeReceipt {
	t.Helper()
	var receipt forgeReceipt
	if err := json.Unmarshal(data, &receipt); err != nil {
		t.Fatalf("not a receipt: %s", data)
	}
	return receipt
}

func TestForgeGitLabCheckFactsAndRefusals(t *testing.T) {
	lab, other := newFakeGitLabBroker(t, "lab"), newFakeGitLabBroker(t, "other")
	c, inbox := gitlabBroker(t, lab, other)
	b, _ := startTestBroker(t, c, inbox, forgeClock)
	forge := brokerClient(t, c.Forge.Socket)
	read := func(body string) (int, map[string]any) {
		status, data := gitlabRequest(t, forge, http.MethodPost, forgeReadRoute, "", []byte(body), lab, other)
		var facts map[string]any
		json.Unmarshal(data, &facts)
		return status, facts
	}
	if status, facts := read(`{"schema":1,"kind":"check","instance":"lab","repository":"team/project"}`); status != 200 || facts["ok"] != true ||
		facts["fork"] != labFork || facts["fork_id"] != float64(43) || facts["repository_id"] != float64(19) ||
		facts["commit_email"] != "42-bot@noreply.example.test" || facts["ci_config_path"] != ".gitlab-ci.yml" ||
		facts["version"] != "18.11.0" || facts["token_expires_at"] != "2099-01-01" || facts["agent_id"] != float64(42) {
		t.Fatalf("HTTP %d: %v", status, facts)
	}
	if n, _ := other.counts(); n != 0 {
		t.Fatal("instance lab's check reached instance other")
	}
	before, _ := lab.counts()
	for _, body := range []string{
		`{"schema":1,"kind":"check","repository":"team/project"}`,
		`{"schema":1,"kind":"check","instance":"github","repository":"team/project"}`,
		`{"schema":1,"kind":"check","instance":"missing","repository":"team/project"}`,
	} {
		if status, _ := read(body); status != 403 && status != 400 {
			t.Fatalf("%s: HTTP %d", body, status)
		}
	}
	if after, _ := lab.counts(); after != before {
		t.Fatal("refused reads reached GitLab")
	}
	if hb, _ := json.Marshal(b.heartbeat()); !bytes.Contains(hb, []byte(`"instances":["lab","other"]`)) ||
		bytes.Contains(hb, []byte(lab.token)) || bytes.Contains(hb, []byte(other.token)) {
		t.Fatalf("heartbeat: %s", hb)
	}
	for _, tc := range []struct {
		path, reason string
		mutate       func(map[string]any)
	}{
		{"/metadata", "custom-role-evidence", func(v map[string]any) { v["enterprise"] = true }},
		{"/metadata", "custom-role-evidence", func(v map[string]any) { delete(v, "enterprise") }},
		{"/user", "identity-evidence", func(v map[string]any) { v["is_admin"] = true }},
		{"/user", "identity-evidence", func(v map[string]any) { delete(v, "external") }},
		{"/user", "identity-evidence", func(v map[string]any) { v["id"] = 41 }},
		{"/user", "token-evidence", func(v map[string]any) { v["_status"] = 401 }},
		{"/personal_access_tokens/self", "token-evidence", func(v map[string]any) { v["expires_at"] = "2026-12-01" }},
		{"/personal_access_tokens/self", "token-evidence", func(v map[string]any) { v["scopes"] = []string{"api", "sudo"} }},
		{"/projects/19/members/all/42", "upstream-permissions", func(v map[string]any) {
			v["_status"], v["id"], v["access_level"] = 200, 42, 30
		}},
		{"/projects/19/members/all/42", "upstream-permissions", func(v map[string]any) {
			v["_status"], v["id"], v["access_level"], v["member_role"] = 200, 42, 20, map[string]any{"id": 5}
		}},
		{"/projects/team%2Fproject", "upstream-permissions", func(v map[string]any) { delete(v, "permissions") }},
		{"/projects/team%2Fproject", "upstream-evidence", func(v map[string]any) { v["archived"] = true }},
		{"/projects/19/repository/branches/main", "branch-protection", func(v map[string]any) { v["can_push"] = true }},
		{"/projects/bot%2Fproject", "fork-parent", func(v map[string]any) { v["forked_from_project"] = map[string]any{"id": 18} }},
		{"/projects/bot%2Fproject", "fork-policy", func(v map[string]any) { v["_status"] = 404 }},
	} {
		t.Run(tc.reason+tc.path, func(t *testing.T) {
			lab.mutate = func(path string, v map[string]any) {
				if path == tc.path {
					tc.mutate(v)
				}
			}
			defer func() { lab.mutate = nil }()
			status, facts := read(`{"schema":1,"kind":"check","instance":"lab","repository":"team/project"}`)
			if status != 200 || facts["ok"] != false || facts["reason"] != tc.reason {
				t.Fatalf("HTTP %d: %v", status, facts)
			}
			if tc.path == "/personal_access_tokens/self" && tc.reason == "token-evidence" && facts["token_id"] != float64(71) {
				t.Fatal("refusal lost the expiry facts the notice needs")
			}
		})
	}
	// The primary address is never published as the committer.
	// A missing fork is reported for creation only when forking and project creation are allowed.
	lab.mutate = func(path string, v map[string]any) {
		switch path {
		case "/projects/bot%2Fproject":
			v["_status"] = 404
		case "/projects/team%2Fproject":
			v["forking_access_level"] = "enabled"
		case "/user":
			v["can_create_project"] = true
		}
	}
	if _, facts := read(`{"schema":1,"kind":"check","instance":"lab","repository":"team/project"}`); facts["ok"] != true ||
		facts["fork"] != labFork || facts["fork_needed"] != true || facts["fork_id"] != nil {
		t.Fatalf("missing fork: %v", facts)
	}
	lab.mutate = func(path string, v map[string]any) {
		if path == "/user" {
			v["commit_email"] = "PRIMARY@example.test"
		}
	}
	if _, facts := read(`{"schema":1,"kind":"check","instance":"lab","repository":"team/project"}`); facts["ok"] != true || facts["commit_email"] != nil {
		t.Fatalf("primary address leaked as commit email: %v", facts)
	}
}

func TestForgeGitLabOpenUpdateAndRepeatedIDs(t *testing.T) {
	lab, other := newFakeGitLabBroker(t, "lab"), newFakeGitLabBroker(t, "other")
	c, inbox := gitlabBroker(t, lab, other)
	b, _ := startTestBroker(t, c, inbox, forgeClock)
	forge := brokerClient(t, c.Forge.Socket)
	gitlabGrant(t, inbox, fakeNonce, gitlabScope(lab, forgeOpen))
	open := gitlabOperation("lab", forgeOpen, "f09-open", "Opened")
	for range 2 {
		status, data := gitlabRequest(t, forge, http.MethodPost, forgeRoute, fakeNonce, open, lab, other)
		if r := outcomeOf(t, data); status != 200 || r.Outcome != forgeDone || r.Instance != "lab" || r.Repository != labRepo {
			t.Fatalf("HTTP %d: %s", status, data)
		}
	}
	if _, writes := lab.counts(); writes != 1 || len(lab.mrs) != 1 {
		t.Fatalf("repeated operation ID sent %d writes", writes)
	}
	gitlabGrant(t, inbox, fakeNonce, gitlabScope(lab, forgeKind))
	update := gitlabOperation("lab", forgeKind, "f09-update", "Updated")
	for range 2 {
		status, data := gitlabRequest(t, forge, http.MethodPost, forgeRoute, fakeNonce, update, lab, other)
		if r := outcomeOf(t, data); status != 200 || r.Outcome != forgeDone {
			t.Fatalf("HTTP %d: %s", status, data)
		}
	}
	if _, writes := lab.counts(); writes != 2 || lab.mr(1)["title"] != "Updated" {
		t.Fatal("update did not land exactly once")
	}
	if n, _ := other.counts(); n != 0 {
		t.Fatal("instance lab's writes reached instance other")
	}
	var o forgeOperation
	json.Unmarshal(open, &o)
	var entry forgeEntry
	if err := b.forge.readEntry(o.ledgerName(), &entry); err != nil || entry.Destination != lab.source.BaseURL {
		t.Fatalf("ledger entry not bound to the resolved destination: %+v %v", entry, err)
	}
	unscoped := o
	unscoped.Instance = ""
	if unscoped.receiptName() == o.receiptName() || unscoped.ledgerName() == o.ledgerName() {
		t.Fatal("GitLab ledger names are not scoped by instance")
	}
	for _, dir := range []string{b.forge.ledger, b.forge.receipts} {
		filepath.Walk(dir, func(path string, info os.FileInfo, err error) error {
			if data, _ := os.ReadFile(path); err == nil && !info.IsDir() &&
				(bytes.Contains(data, []byte(lab.token)) || bytes.Contains(data, []byte(other.token))) {
				t.Errorf("credential in %s", path)
			}
			return nil
		})
	}
}

func TestForgeGitLabInstanceBindingRefusedBeforeAnyRequest(t *testing.T) {
	lab, other := newFakeGitLabBroker(t, "lab"), newFakeGitLabBroker(t, "other")
	c, inbox := gitlabBroker(t, lab, other)
	startTestBroker(t, c, inbox, forgeClock)
	forge := brokerClient(t, c.Forge.Socket)
	for _, tc := range []struct {
		name      string
		grant     map[string]any
		operation string
		status    int
	}{
		{"replayed with another instance's grant", gitlabScope(other, forgeOpen), "lab", 403},
		{"grant approved for another base URL", func() map[string]any {
			scope := gitlabScope(lab, forgeOpen)
			scope["destination"] = other.source.BaseURL
			return scope
		}(), "lab", 403},
		{"grant without the approved base URL", func() map[string]any {
			scope := gitlabScope(lab, forgeOpen)
			delete(scope, "destination")
			return scope
		}(), "lab", 403},
		{"grant for an instance, operation without", gitlabScope(lab, forgeOpen), "", 403},
		{"GitLab repository without instance", gitlabScope(nil, forgeOpen), "", 403},
		{"explicit github instance", gitlabScope(nil, forgeOpen), "github", 400},
		{"unconfigured instance", func() map[string]any {
			scope := gitlabScope(nil, forgeOpen)
			scope["instance"], scope["destination"] = "nowhere", "https://nowhere.invalid"
			return scope
		}(), "nowhere", 403},
	} {
		t.Run(tc.name, func(t *testing.T) {
			gitlabGrant(t, inbox, fakeNonce, tc.grant)
			status, data := gitlabRequest(t, forge, http.MethodPost, forgeRoute, fakeNonce,
				gitlabOperation(tc.operation, forgeOpen, "f09-replay", "Opened"), lab, other)
			if status != tc.status {
				t.Fatalf("HTTP %d: %s", status, data)
			}
		})
	}
	labRequests, _ := lab.counts()
	otherRequests, _ := other.counts()
	if labRequests != 0 || otherRequests != 0 {
		t.Fatalf("refused operations reached GitLab: lab %d, other %d", labRequests, otherRequests)
	}
	// The same project path and operation ID on two instances are separate operations.
	for _, f := range []*fakeGitLabBroker{lab, other} {
		instance := f.name
		gitlabGrant(t, inbox, fakeNonce, gitlabScope(f, forgeOpen))
		status, data := gitlabRequest(t, forge, http.MethodPost, forgeRoute, fakeNonce,
			gitlabOperation(instance, forgeOpen, "f09-same-id", "Opened"), lab, other)
		if r := outcomeOf(t, data); status != 200 || r.Outcome != forgeDone || r.Instance != instance {
			t.Fatalf("%s: HTTP %d: %s", instance, status, data)
		}
	}
	if len(lab.mrs) != 1 || len(other.mrs) != 1 {
		t.Fatal("same operation ID on two instances did not open one MR on each")
	}
}

func TestForgeGitLabWriteOutcomes(t *testing.T) {
	for _, tc := range []struct {
		name, kind string
		respond    func(f *fakeGitLabBroker, w http.ResponseWriter, r *http.Request)
		want       string
	}{
		{"open rejected", forgeOpen, func(_ *fakeGitLabBroker, w http.ResponseWriter, _ *http.Request) { w.WriteHeader(422) }, forgeNotDone},
		{"open conflict", forgeOpen, func(_ *fakeGitLabBroker, w http.ResponseWriter, _ *http.Request) { w.WriteHeader(409) }, forgeNotDone},
		{"open lost before effect", forgeOpen, dropConnection, forgeUnknown},
		{"open lost after effect", forgeOpen, func(f *fakeGitLabBroker, w http.ResponseWriter, r *http.Request) {
			f.mrs = append(f.mrs, map[string]any{"iid": int64(1), "title": "Opened", "description": "Body of Opened", "state": "opened",
				"source_project_id": 43, "target_project_id": 19, "source_branch": labBranch, "target_branch": "main",
				"sha": labHead, "author": map[string]any{"id": 42}})
			dropConnection(f, w, r)
		}, forgeDone},
		{"update rejected", forgeKind, func(_ *fakeGitLabBroker, w http.ResponseWriter, _ *http.Request) { w.WriteHeader(403) }, forgeNotDone},
		{"update lost before effect", forgeKind, dropConnection, forgeUnknown},
		{"update lost after effect", forgeKind, func(f *fakeGitLabBroker, w http.ResponseWriter, r *http.Request) {
			f.mr(1)["title"], f.mr(1)["description"] = "Approved", "Body of Approved"
			dropConnection(f, w, r)
		}, forgeDone},
	} {
		t.Run(tc.name, func(t *testing.T) {
			lab := newFakeGitLabBroker(t, "lab")
			if tc.kind == forgeKind {
				lab.mrs = []map[string]any{{"iid": int64(1), "title": "Opened", "description": "Body of Opened", "state": "opened",
					"source_project_id": 43, "target_project_id": 19, "source_branch": labBranch, "target_branch": "main",
					"sha": labHead, "author": map[string]any{"id": 42}}}
			}
			lab.intercept = func(w http.ResponseWriter, r *http.Request) bool {
				if r.Method == http.MethodGet {
					return false
				}
				tc.respond(lab, w, r)
				return true
			}
			c, inbox := gitlabBroker(t, lab)
			startTestBroker(t, c, inbox, forgeClock)
			forge := brokerClient(t, c.Forge.Socket)
			gitlabGrant(t, inbox, fakeNonce, gitlabScope(lab, tc.kind))
			op := gitlabOperation("lab", tc.kind, "f09-outcome", map[string]string{forgeOpen: "Opened", forgeKind: "Approved"}[tc.kind])
			for range 2 {
				status, data := gitlabRequest(t, forge, http.MethodPost, forgeRoute, fakeNonce, op, lab)
				if r := outcomeOf(t, data); status != 200 || r.Outcome != tc.want {
					t.Fatalf("HTTP %d: %s; want %s", status, data, tc.want)
				}
			}
			if _, writes := lab.counts(); writes != 1 {
				t.Fatalf("operation sent %d writes; a repeated ID must not resend", writes)
			}
		})
	}
}

func dropConnection(_ *fakeGitLabBroker, w http.ResponseWriter, _ *http.Request) {
	conn, _, err := w.(http.Hijacker).Hijack()
	if err == nil {
		conn.Close()
	}
}

// A crash leaves exactly one persisted ledger state; restart reconciles each by evidence alone.
func TestForgeGitLabRestartReconcilesEachKind(t *testing.T) {
	approvedMR := map[string]any{"iid": int64(1), "title": "Approved", "description": "Body of Approved", "state": "opened",
		"source_project_id": 43, "target_project_id": 19, "source_branch": labBranch, "target_branch": "main",
		"sha": labHead, "author": map[string]any{"id": 42}}
	previousMR := clone(approvedMR)
	previousMR["title"], previousMR["description"] = "Opened", "Body of Opened"
	foreignMR := clone(approvedMR)
	foreignMR["title"] = "Someone else's edit"
	for _, kind := range []string{forgePush, forgeOpen, forgeKind} {
		for _, tc := range []struct {
			state, evidence, want string
		}{
			{forgePrepared, "before", forgeNotDone},
			{forgePrepared, "after", forgeDone},
			{forgeSent, "before", forgeUnknown},
			{forgeSent, "after", forgeDone},
			{forgeSent, "foreign", forgeUnknown},
			{forgeRejected, "before", forgeNotDone},
		} {
			t.Run(kind+"/"+tc.state+"/"+tc.evidence, func(t *testing.T) {
				lab := newFakeGitLabBroker(t, "lab")
				var o forgeOperation
				switch kind {
				case forgePush:
					o = forgeOperation{Schema: schema, ID: "f09-restart", Kind: forgePush, Instance: "lab", Repository: labRepo,
						Thread: labThread, Branch: labBranch, Head: labHead, Fork: labFork, Lease: labLease}
					lab.forkRef = map[string]string{"before": labLease, "after": labHead, "foreign": "1111111111111111111111111111111111111111"}[tc.evidence]
				case forgeOpen:
					json.Unmarshal(gitlabOperation("lab", forgeOpen, "f09-restart", "Approved"), &o)
					switch tc.evidence {
					case "after":
						lab.mrs = []map[string]any{clone(approvedMR)}
					case "foreign":
						lab.mrs = []map[string]any{clone(foreignMR)}
					}
				default:
					json.Unmarshal(gitlabOperation("lab", forgeKind, "f09-restart", "Approved"), &o)
					lab.mrs = []map[string]any{clone(map[string]map[string]any{"before": previousMR, "after": approvedMR, "foreign": foreignMR}[tc.evidence])}
				}
				c, inbox := gitlabBroker(t, lab)
				content, _ := json.Marshal(o)
				entry := forgeEntry{Operation: o, Fingerprint: forgeDigest(string(content)), State: tc.state, Destination: lab.source.BaseURL}
				if err := writeJSON(defaultStateDir(inbox), filepath.Join(defaultStateDir(inbox), o.ledgerName()), entry); err != nil {
					t.Fatal(err)
				}
				startTestBroker(t, c, inbox, forgeClock)
				forge := brokerClient(t, c.Forge.Socket)
				gitlabGrant(t, inbox, fakeNonce, gitlabScope(lab, kind))
				var status int
				var data []byte
				if kind == forgePush {
					r, _ := http.NewRequest(http.MethodGet, "http://forge"+forgeGit+"/receipt", nil)
					r.Header.Set("X-Niwa-Run", fakeNonce)
					r.Header.Set("X-Niwa-Operation", o.ID)
					response, err := forge.Do(r)
					if err != nil {
						t.Fatal(err)
					}
					data, _ = io.ReadAll(response.Body)
					response.Body.Close()
					status = response.StatusCode
				} else {
					status, data = gitlabRequest(t, forge, http.MethodPost, forgeReceiptRoute, fakeNonce, content, lab)
				}
				if r := outcomeOf(t, data); status != 200 || r.Outcome != tc.want || r.Instance != "lab" {
					t.Fatalf("HTTP %d: %s; want %s", status, data, tc.want)
				}
				if _, writes := lab.counts(); writes != 0 {
					t.Fatal("restart reconciliation resent a write")
				}
			})
		}
	}
	t.Run("intent bound to another destination is held", func(t *testing.T) {
		lab := newFakeGitLabBroker(t, "lab")
		c, inbox := gitlabBroker(t, lab)
		var o forgeOperation
		json.Unmarshal(gitlabOperation("lab", forgeOpen, "f09-moved", "Approved"), &o)
		content, _ := json.Marshal(o)
		entry := forgeEntry{Operation: o, Fingerprint: forgeDigest(string(content)), State: forgeSent, Destination: "https://old.example.test/gitlab"}
		if err := writeJSON(defaultStateDir(inbox), filepath.Join(defaultStateDir(inbox), o.ledgerName()), entry); err != nil {
			t.Fatal(err)
		}
		startTestBroker(t, c, inbox, forgeClock)
		forge := brokerClient(t, c.Forge.Socket)
		gitlabGrant(t, inbox, fakeNonce, gitlabScope(lab, forgeOpen))
		for _, body := range [][]byte{content, gitlabOperation("lab", forgeOpen, "f09-next", "Approved")} {
			if status, data := gitlabRequest(t, forge, http.MethodPost, forgeRoute, fakeNonce, body, lab); status != 409 ||
				!bytes.Contains(data, []byte("thread_held")) {
				t.Fatalf("HTTP %d: %s", status, data)
			}
		}
		if n, _ := lab.counts(); n != 0 {
			t.Fatal("reconciled an intent against a different server")
		}
	})
}

func TestForgeGitLabPushInspectsRefsBeforeForwarding(t *testing.T) {
	dir := t.TempDir()
	source, receive := filepath.Join(dir, "source"), filepath.Join(dir, "receive.git")
	pushTestGit(t, dir, "init", "--object-format=sha1", "--initial-branch=main", source)
	commit := func(message string) string {
		writeFixture(t, filepath.Join(source, "change"), []byte(message), 0644)
		pushTestGit(t, source, "add", "change")
		pushTestGit(t, source, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-m", message)
		return pushTestGit(t, source, "rev-parse", "HEAD")
	}
	commit("base")
	lease := commit("lease")
	pushTestGit(t, dir, "clone", "--bare", source, receive)
	pushTestGit(t, receive, "update-ref", "refs/heads/"+labBranch, lease)
	head := commit("approved")
	lab := newFakeGitLabBroker(t, "lab")
	lab.receive = receive
	c, inbox := gitlabBroker(t, lab)
	startTestBroker(t, c, inbox, forgeClock)
	forge := brokerClient(t, c.Forge.Socket)
	scope := gitlabScope(lab, forgePush)
	scope["lease"], scope["head"] = lease, head
	gitlabGrant(t, inbox, fakeNonce, scope)
	// Foreign ref updates and wrong leases are refused from the pkt-line command, before any request.
	for _, command := range []string{
		lease + " " + head + " refs/heads/main",
		labLease + " " + head + " refs/heads/" + labBranch,
		lease + " " + head + " refs/heads/" + labBranch + "-other",
	} {
		r, _ := http.NewRequest(http.MethodPost, "http://forge"+forgeGit+"/"+gitReceive,
			strings.NewReader(gitPacket(command+"\x00 report-status")+"0000PACK"))
		r.Header.Set("X-Niwa-Run", fakeNonce)
		r.Header.Set("X-Niwa-Operation", "f09-push")
		r.Header.Set("Content-Type", gitReceiveMIME+"-request")
		response, err := forge.Do(r)
		if err != nil {
			t.Fatal(err)
		}
		response.Body.Close()
		if response.StatusCode != 400 {
			t.Fatalf("%q: HTTP %d", command, response.StatusCode)
		}
	}
	if n, _ := lab.counts(); n != 0 {
		t.Fatal("a refused ref update reached GitLab")
	}
	proxy := httputil.NewSingleHostReverseProxy(&url.URL{Scheme: "http", Host: "forge"})
	proxy.Transport = forge.Transport
	proxy.ErrorLog = log.New(io.Discard, "", 0)
	server := httptest.NewServer(proxy)
	t.Cleanup(server.Close)
	if out, err := pushTestGitOutput(source, "-c", "http.extraHeader=X-Niwa-Run: "+fakeNonce, "-c", "http.extraHeader=X-Niwa-Operation: f09-push",
		"push", "--force-with-lease=refs/heads/"+labBranch+":"+lease, server.URL+forgeGit, head+":refs/heads/"+labBranch); err != nil {
		t.Fatalf("push: %v\n%s", err, out)
	}
	if got, _ := gitOutput(receive, "rev-parse", "refs/heads/"+labBranch); got != head {
		t.Fatal("approved commit did not land in the fork")
	}
	if _, writes := lab.counts(); writes != 1 {
		t.Fatalf("push sent %d receive-pack requests", writes)
	}
	status, data := func() (int, []byte) {
		r, _ := http.NewRequest(http.MethodGet, "http://forge"+forgeGit+"/receipt", nil)
		r.Header.Set("X-Niwa-Run", fakeNonce)
		r.Header.Set("X-Niwa-Operation", "f09-push")
		response, err := forge.Do(r)
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		data, _ := io.ReadAll(response.Body)
		return response.StatusCode, data
	}()
	if r := outcomeOf(t, data); status != 200 || r.Outcome != forgeDone || r.Instance != "lab" || bytes.Contains(data, []byte(lab.token)) {
		t.Fatalf("HTTP %d: %s", status, data)
	}
}

func TestForgeGitLabStartupRefusals(t *testing.T) {
	for _, tc := range []struct {
		name   string
		mutate func(c *brokerConfig, root string)
	}{
		{"unknown source", func(c *brokerConfig, _ string) { c.Forge.Instances["absent"] = c.Forge.Instances["lab"] }},
		{"GitHub source", func(c *brokerConfig, _ string) {
			c.sources = append(c.sources, sourceConfig{sourceIdentity: sourceIdentity{Kind: "github"}, Name: "github"})
			c.Forge.Instances["github"] = c.Forge.Instances["lab"]
		}},
		{"shared token", func(c *brokerConfig, _ string) {
			other := newFakeGitLabBroker(t, "other")
			c.sources = append(c.sources, other.source)
			c.Forge.Instances["other"] = c.Forge.Instances["lab"]
		}},
		{"uppercase repository key", func(c *brokerConfig, _ string) {
			p := c.Forge.Instances["lab"]
			p.Repositories = map[string]forgeRepository{"Team/Project": p.Repositories[labRepo]}
			c.Forge.Instances["lab"] = p
		}},
		{"relative token", func(c *brokerConfig, _ string) {
			p := c.Forge.Instances["lab"]
			p.TokenFile = "token"
			c.Forge.Instances["lab"] = p
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c, inbox := gitlabBroker(t, newFakeGitLabBroker(t, "lab"))
			tc.mutate(&c, filepath.Dir(inbox))
			if b, err := openBroker(c, inbox, defaultStateDir(inbox), true, forgeClock); err == nil {
				b.close()
				t.Fatal("accepted an invalid GitLab forge instance")
			}
		})
	}
	c, inbox := gitlabBroker(t, newFakeGitLabBroker(t, "lab"))
	b, err := openBroker(c, inbox, defaultStateDir(inbox), true, forgeClock)
	if err != nil {
		t.Fatal(err)
	}
	defer b.close()
	if !reflect.DeepEqual(b.forge.tokens(), []string{"glpat-fake-bot-lab"}) || !b.holdsCredential("glpat-fake-bot-lab") {
		t.Fatal("GitLab token missing from the broker's credential set")
	}
}
