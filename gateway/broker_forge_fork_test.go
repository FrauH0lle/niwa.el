package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"os"
	"sync"
	"testing"
)

// fakeForkGitHub serves the upstream and the bot's fork, which one POST creates.
type fakeForkGitHub struct {
	mu     sync.Mutex
	exists bool
	posts  int
}

func (g *fakeForkGitHub) serve(t *testing.T) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		g.mu.Lock()
		defer g.mu.Unlock()
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/repos/owner/project":
			json.NewEncoder(w).Encode(map[string]any{"id": 1, "full_name": "owner/project"})
		case r.Method == http.MethodGet && r.URL.Path == "/repos/agent/project":
			if !g.exists {
				w.WriteHeader(404)
				return
			}
			json.NewEncoder(w).Encode(map[string]any{"id": 2, "full_name": "agent/project", "fork": true,
				"owner": map[string]any{"login": "agent", "id": 123}, "parent": map[string]any{"id": 1, "full_name": "owner/project"}})
		case r.Method == http.MethodPost && r.URL.Path == "/repos/owner/project/forks":
			var payload map[string]any
			if readBoundedJSON(r.Body, 4096, &payload) != nil || len(payload) != 2 || payload["name"] != "project" ||
				payload["default_branch_only"] != true {
				t.Errorf("fork POST payload %v", payload)
			}
			g.posts++
			g.exists = true
			w.WriteHeader(202)
		default:
			t.Errorf("unexpected upstream request %s %s", r.Method, r.URL)
			w.WriteHeader(500)
		}
	}
}

func TestForgeForkCreatesTheConfiguredForkOnce(t *testing.T) {
	operation := func(fork string) []byte {
		data, _ := json.Marshal(map[string]any{"schema": 1, "operation_id": "e03-fork", "kind": "fork",
			"repository": "owner/project", "thread": "github:owner/project/issue/12", "branch": openBranch,
			"head": openHead, "fork": fork})
		return data
	}
	for _, operations := range [][]string{{forgeKind}, {forgePush}} {
		g := &fakeForkGitHub{}
		c, inbox := forgeTestConfig(t, g.serve(t))
		p := c.Forge.Repositories["owner/project"]
		p.Operations = operations
		c.Forge.Repositories["owner/project"] = p
		grant := bytes.Replace(forgeGolden(t, "forge-grant"), []byte(`["pr_update"]`), []byte(`["fork"]`), 1)
		if err := os.WriteFile(grantPath(inbox, fakeNonce), grant, 0640); err != nil {
			t.Fatal(err)
		}
		startTestBroker(t, c, inbox, forgeClock)
		forge := brokerClient(t, c.Forge.Socket)
		if operations[0] != forgePush {
			if status, _ := forgeTestRequest(t, forge, forgeRoute, fakeNonce, operation("agent/project")); status != 403 || g.posts != 0 {
				t.Fatalf("a policy without push created a fork: HTTP %d, posts %d", status, g.posts)
			}
			continue
		}
		if status, _ := forgeTestRequest(t, forge, forgeRoute, fakeNonce, operation("agent/other")); status != 403 || g.posts != 0 {
			t.Fatalf("an unconfigured fork was created: HTTP %d, posts %d", status, g.posts)
		}
		for range 2 {
			status, data := forgeTestRequest(t, forge, forgeRoute, fakeNonce, operation("agent/project"))
			var receipt forgeReceipt
			if status != 200 || json.Unmarshal(data, &receipt) != nil || receipt.Kind != forgeFork || receipt.Outcome != forgeDone || g.posts != 1 {
				t.Fatalf("fork: HTTP %d %s, posts %d", status, data, g.posts)
			}
		}
	}
}

func TestForgeGitLabForkCreatesTheConfiguredForkOnce(t *testing.T) {
	lab := newFakeGitLabBroker(t, "lab")
	created := false
	lab.mutate = func(path string, v map[string]any) {
		if path == "/projects/bot%2Fproject" && !created {
			v["_status"] = 404
		}
	}
	lab.intercept = func(w http.ResponseWriter, r *http.Request) bool {
		if r.Method != http.MethodPost || r.URL.EscapedPath() != "/gitlab/api/v4/projects/19/fork" {
			return false
		}
		var body map[string]any
		if json.NewDecoder(r.Body).Decode(&body) != nil || len(body) != 3 || body["namespace_path"] != "bot" ||
			body["path"] != "project" || body["name"] != "project" {
			t.Errorf("fork payload %v", body)
		}
		created = true
		w.WriteHeader(201)
		return true
	}
	c, inbox := gitlabBroker(t, lab)
	startTestBroker(t, c, inbox, forgeClock)
	forge := brokerClient(t, c.Forge.Socket)
	gitlabGrant(t, inbox, fakeNonce, gitlabScope(lab, forgeFork))
	data, _ := json.Marshal(map[string]any{"schema": 1, "operation_id": "f09-fork", "kind": "fork", "instance": "lab",
		"repository": labRepo, "thread": labThread, "branch": labBranch, "head": labHead, "fork": labFork})
	for range 2 {
		status, reply := gitlabRequest(t, forge, http.MethodPost, forgeRoute, fakeNonce, data, lab)
		if r := outcomeOf(t, reply); status != 200 || r.Outcome != forgeDone || r.Kind != forgeFork {
			t.Fatalf("HTTP %d: %s", status, reply)
		}
	}
	if _, writes := lab.counts(); writes != 1 || !created {
		t.Fatalf("fork creation sent %d writes", writes)
	}
}
