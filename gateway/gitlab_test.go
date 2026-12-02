package main

import (
	"context"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"
)

const gitLabTestRepo = "group/nested/project"
const gitLabTestProject = "/projects/group%2Fnested%2Fproject"

func fakeGitLabWithNoNotes(t *testing.T, name string, authors []int64, handler http.HandlerFunc) sourceConfig {
	t.Helper()
	return fakeGitLab(t, name, authors, func(w http.ResponseWriter, r *http.Request) {
		if path := r.URL.EscapedPath(); r.URL.Query().Get("state") == "all" && (path == gitLabMRs || path == gitLabIssues) {
			fmt.Fprint(w, `[]`)
			return
		}
		handler(w, r)
	})
}

func fakeGitLab(t *testing.T, name string, authors []int64, handler http.HandlerFunc) sourceConfig {
	t.Helper()
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "GET" || r.Header.Get("If-None-Match") != "" || r.Header.Get("If-Modified-Since") != "" {
			t.Errorf("unexpected poll request: %s %s", r.Method, r.URL)
		}
		handler(w, r)
	}))
	t.Cleanup(server.Close)
	dir := t.TempDir()
	ca, token := filepath.Join(dir, "ca.pem"), filepath.Join(dir, "token")
	writeFixture(t, ca, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: server.Certificate().Raw}), 0600)
	writeFixture(t, token, []byte("fake-read-token-"+name), 0600)
	return sourceConfig{
		sourceIdentity: sourceIdentity{Kind: "gitlab", BaseURL: server.URL + "/gitlab"},
		Name:           name, CABundle: ca, TokenFile: token, Repositories: []string{gitLabTestRepo},
		ChangeRequestAuthors: map[string][]int64{gitLabTestRepo: authors},
	}
}

func gitLabTestGateway(t *testing.T, now func() time.Time, sources ...sourceConfig) *gateway {
	t.Helper()
	dir := t.TempDir()
	path := filepath.Join(dir, "config.json")
	data, err := json.Marshal(config{Inbox: filepath.Join(dir, "inbox"), PollInterval: "1m", Sources: sources})
	if err != nil {
		t.Fatal(err)
	}
	writeFixture(t, path, data, 0600)
	g, err := openGateway(path, nil, now, false)
	if err != nil {
		t.Fatal(err)
	}
	return g
}

func gitLabCycle(t *testing.T, g *gateway) heartbeat {
	t.Helper()
	if err := g.cycle(context.Background()); err != nil {
		t.Fatal(err)
	}
	var status heartbeat
	if err := readState(filepath.Join(g.inbox, "gateway.json"), &status); err != nil {
		t.Fatal(err)
	}
	return status
}

func gitLabEntries(t *testing.T, g *gateway) []entry {
	t.Helper()
	files, err := os.ReadDir(filepath.Join(g.inbox, "new"))
	if err != nil {
		t.Fatal(err)
	}
	var result []entry
	for _, file := range files {
		var e entry
		if err := readState(filepath.Join(g.inbox, "new", file.Name()), &e); err != nil {
			t.Fatal(err)
		}
		result = append(result, e)
	}
	return result
}

func TestGitLabPollsConfiguredAuthorIDs(t *testing.T) {
	cfg := fakeGitLabWithNoNotes(t, "lab", []int64{42}, func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("PRIVATE-TOKEN") != "fake-read-token-lab" {
			t.Error("missing read token")
		}
		switch r.URL.EscapedPath() {
		case "/gitlab/api/v4/version":
			w.Write([]byte(`{"version":"18.11.3-ee"}`))
		case "/gitlab/api/v4/personal_access_tokens/self":
			w.Write([]byte(`{"id":22,"scopes":["read_api"],"active":true,"revoked":false,"expires_at":null}`))
		case "/gitlab/api/v4" + gitLabTestProject + "/merge_requests":
			if q := r.URL.Query(); q.Get("state") != "opened" || q.Get("scope") != "all" || q.Get("author_id") != "42" {
				t.Errorf("wrong MR filters: %v", q)
			}
			w.Write([]byte(`[{"iid":7,"state":"opened","author":{"id":42}},{"iid":8,"state":"opened","author":{"id":43,"username":"bot"}}]`))
		case "/gitlab/api/v4" + gitLabTestProject + "/merge_requests/7":
			w.Write([]byte(`{"iid":7,"state":"opened","title":"Bump dependency","author":{"id":42,"username":"dependency-bot"}}`))
		default:
			t.Errorf("unexpected request: %s", r.URL)
			w.WriteHeader(404)
		}
	})
	g := gitLabTestGateway(t, time.Now, cfg)
	status := gitLabCycle(t, g)
	entries := gitLabEntries(t, g)
	if len(entries) != 1 || entries[0].Thread != "lab:"+gitLabTestRepo+"/merge_requests/7" ||
		entries[0].Source != "lab" || entries[0].Author == nil || entries[0].Author.ID != 42 || entries[0].Author.Type != "" {
		t.Fatalf("expected only the selected MR; entries=%+v status=%+v", entries, status.Repositories)
	}
}
