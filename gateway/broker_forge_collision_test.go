package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"sync"
	"testing"
)

// fakeEditedGitHub keeps one PR's text and its edit history; a maintainer edit can land just before the PATCH.
type fakeEditedGitHub struct {
	mu               sync.Mutex
	text             forgeText
	edits, renames   []map[string]any
	patches          int
	editTitle, edit  string // the maintainer's title and body; "" leaves that field alone
	head, branchName string
}

func (g *fakeEditedGitHub) apply(login string, text forgeText) {
	if text.Title != g.text.Title {
		g.renames = append(g.renames, map[string]any{"id": fmt.Sprintf("r%d", len(g.renames)),
			"actor": map[string]any{"login": login}, "previousTitle": g.text.Title})
	}
	if *text.Body != *g.text.Body {
		g.edits = append(g.edits, map[string]any{"id": fmt.Sprintf("e%d", len(g.edits)),
			"editor": map[string]any{"login": login}, "diff": *text.Body})
	}
	g.text = text
}

func (g *fakeEditedGitHub) serve(t *testing.T) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		g.mu.Lock()
		defer g.mu.Unlock()
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/graphql":
			forgeTestHistory(w, g.edits, g.renames)
		case r.Method == http.MethodGet && r.URL.Path == "/repos/owner/project/pulls/42":
			forgeTestPR(w, g.text, g.head, g.branchName)
		case r.Method == http.MethodPatch && r.URL.Path == "/repos/owner/project/pulls/42":
			var text forgeText
			if readBoundedJSON(r.Body, 4096, &text) != nil || !text.valid() {
				t.Error("invalid PATCH payload")
			}
			if g.patches == 0 && (g.editTitle != "" || g.edit != "") {
				// The maintainer's edit lands after the broker's checks and before its PATCH.
				edited := g.text
				if g.editTitle != "" {
					edited.Title = g.editTitle
				}
				if g.edit != "" {
					edited.Body = &g.edit
				}
				g.apply("maintainer", edited)
			}
			g.patches++
			g.apply("agent", text)
			json.NewEncoder(w).Encode(map[string]any{})
		default:
			t.Errorf("unexpected upstream request %s %s", r.Method, r.URL)
			w.WriteHeader(500)
		}
	}
}

func TestForgePRUpdateRestoresAnInterveningEdit(t *testing.T) {
	for _, tc := range []struct {
		name, editTitle, edit, want string
		patches                     int
	}{
		{"no edit", "", "", forgeDone, 1},
		{"title", "Maintainer title", "", forgeCollision, 2},
		{"body", "", "Maintainer body\n", forgeCollision, 2},
		{"both", "Maintainer title", "Maintainer body\n", forgeCollision, 2},
	} {
		t.Run(tc.name, func(t *testing.T) {
			body, op := forgeTestOperation(t)
			g := &fakeEditedGitHub{text: op.Previous, editTitle: tc.editTitle, edit: tc.edit, head: op.Head, branchName: op.Branch}
			// The PR's earlier history: niwa opened it, then a maintainer once edited the body.
			g.apply("agent", op.Previous)
			earlier := "An earlier maintainer body"
			g.apply("maintainer", forgeText{Title: op.Previous.Title, Body: &earlier})
			g.apply("agent", op.Previous)
			c, inbox := forgeTestConfig(t, g.serve(t))
			startTestBroker(t, c, inbox, forgeClock)
			forge := brokerClient(t, c.Forge.Socket)
			for range 2 {
				status, data := forgeTestPost(t, forge, fakeNonce, body)
				var receipt forgeReceipt
				if status != 200 || json.Unmarshal(data, &receipt) != nil || receipt.Outcome != tc.want || g.patches != tc.patches {
					t.Fatalf("HTTP %d %s; PATCHes %d", status, data, g.patches)
				}
			}
			want := op.Approved
			if tc.want == forgeCollision {
				// The maintainer's version is back: their title and body, or the text they kept.
				want = op.Previous
				if tc.editTitle != "" {
					want.Title = tc.editTitle
				}
				if tc.edit != "" {
					want.Body = &tc.edit
				}
			}
			if !g.text.same(want) {
				t.Fatalf("PR text %q %q, want %q %q", g.text.Title, *g.text.Body, want.Title, *want.Body)
			}
		})
	}
}

func TestForgeGitLabUpdateKeepsAnInterveningEdit(t *testing.T) {
	lab := newFakeGitLabBroker(t, "lab")
	lab.mrs = []map[string]any{{"iid": int64(1), "title": "Opened", "description": "Body of Opened", "state": "opened",
		"source_project_id": 43, "target_project_id": 19, "source_branch": labBranch, "target_branch": "main",
		"sha": labHead, "author": map[string]any{"id": 42}, "lock_version": 3}}
	lab.intercept = func(_ http.ResponseWriter, r *http.Request) bool {
		if r.Method == http.MethodPut {
			// The maintainer's edit lands after the broker read lock_version 3.
			m := lab.mr(1)
			m["title"], m["lock_version"] = "Maintainer title", 4
		}
		return false
	}
	c, inbox := gitlabBroker(t, lab)
	startTestBroker(t, c, inbox, forgeClock)
	forge := brokerClient(t, c.Forge.Socket)
	gitlabGrant(t, inbox, fakeNonce, gitlabScope(lab, forgeKind))
	op := gitlabOperation("lab", forgeKind, "f09-collision", "Approved")
	for range 2 {
		status, data := gitlabRequest(t, forge, http.MethodPost, forgeRoute, fakeNonce, op, lab)
		if r := outcomeOf(t, data); status != 200 || r.Outcome != forgeCollision {
			t.Fatalf("HTTP %d: %s", status, data)
		}
	}
	if _, writes := lab.counts(); writes != 1 || lab.mr(1)["title"] != "Maintainer title" || lab.mr(1)["description"] != "Body of Opened" {
		t.Fatalf("writes %d, MR %v", writes, lab.mr(1))
	}
}
