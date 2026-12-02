package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const gitLabHead = "0123456789abcdef0123456789abcdef01234567"
const gitLabBase = "9876543210abcdef9876543210abcdef98765432"
const gitLabAPI = "/gitlab/api/v4"
const gitLabMRs = gitLabAPI + gitLabTestProject + "/merge_requests"

func TestGitLabReconcilesCIAndClosure(t *testing.T) {
	var phase atomic.Int32
	cfg := fakeGitLabWithNoNotes(t, "lab", []int64{42}, func(w http.ResponseWriter, r *http.Request) {
		step := int(phase.Load())
		q := r.URL.Query()
		switch r.URL.EscapedPath() {
		case gitLabAPI + "/version":
			fmt.Fprint(w, `{"version":"18.11.3-ee"}`)
		case gitLabAPI + "/personal_access_tokens/self":
			fmt.Fprint(w, `{"id":22,"scopes":["read_api","read_repository"],"active":true,"expires_at":"2027-01-15"}`)
		case gitLabMRs:
			if step >= 10 {
				if step == 10 {
					fmt.Fprint(w, `[{"iid":8,"state":"opened","author":{"id":42}}]`)
					return
				}
				fmt.Fprint(w, `[]`)
			} else if q.Get("page") == "" {
				w.Header().Set("ETag", `"ignored"`)
				w.Header().Set("Link", `<`+gitLabMRs+`?page=2>; rel="next"`)
				fmt.Fprint(w, `[]`)
			} else {
				if q.Get("page") != "2" || q.Get("author_id") != "42" || q.Get("state") != "opened" {
					t.Errorf("wrong MR filters: %v", q)
				}
				fmt.Fprint(w, `[{"iid":7,"state":"opened","author":{"id":42}}]`)
			}
		case gitLabMRs + "/7":
			if q.Get("include_diverged_commits_count") != "true" {
				t.Error("missing diverged count request")
			}
			if step == 10 {
				w.WriteHeader(404)
				return
			}
			if step == 11 {
				w.WriteHeader(503)
				return
			}
			state := "opened"
			if step == 12 {
				state = "merged"
			}
			statuses := []string{"failed", "manual", "scheduled", "canceling", "failed", "success", "pending", "canceled", "skipped", "skipped", "", "", "skipped"}
			fmt.Fprintf(w, `{"iid":7,"state":%q,"title":"Bump dependency","description":"Changelog","diff_refs":{"head_sha":%q},"diverged_commits_count":%d,"target_branch":"release/1","author":{"id":42,"username":"dependency-bot"},"head_pipeline":{"project_id":90,"id":101,"status":%q}}`, state, gitLabHead, 1+step, statuses[step])
		case gitLabMRs + "/8":
			fmt.Fprint(w, `{"iid":8,"title":"Another bot MR","state":"opened","author":{"id":42,"username":"dependency-bot"}}`)
		case gitLabAPI + "/projects/90/pipelines/101/jobs":
			if !slices.Equal(q["scope[]"], []string{"failed"}) {
				t.Errorf("wrong job scope: %v", q)
			}
			if q.Get("page") == "" {
				w.Header().Set("X-Next-Page", "2")
				fmt.Fprint(w, `[{"name":"test","status":"failed"}]`)
			} else {
				fmt.Fprint(w, `[{"name":"lint","status":"failed"},{"name":"ignored","status":"success"}]`)
			}
		case gitLabAPI + gitLabTestProject + "/repository/merge_base":
			if !slices.Equal(q["refs[]"], []string{gitLabHead, "release/1"}) {
				t.Errorf("wrong merge base refs: %v", q)
			}
			fmt.Fprintf(w, `{"id":%q}`, gitLabBase)
		case gitLabAPI + gitLabTestProject + "/pipelines":
			if q.Get("sha") != gitLabBase || q.Get("ref") != "release/1" || q.Get("per_page") != "1" || q.Get("sort") != "desc" {
				t.Errorf("wrong base pipeline query: %v", q)
			}
			status := "success"
			if step == 9 || step == 12 {
				status = "failed"
			}
			fmt.Fprintf(w, `[{"id":99,"sha":%q,"ref":"release/1","status":%q}]`, gitLabBase, status)
		default:
			t.Errorf("unexpected request: %s", r.URL)
			w.WriteHeader(404)
		}
	})
	g := gitLabTestGateway(t, func() time.Time { return time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC) }, cfg)
	wantCounts := []int{1, 1, 1, 1, 1, 2, 2, 3, 4, 5, 6, 6, 7}
	var checkpoint []byte
	for step, count := range wantCounts {
		phase.Store(int32(step))
		status := gitLabCycle(t, g)
		entries := gitLabEntries(t, g)
		if len(entries) != count {
			t.Fatalf("step %d: entries=%+v status=%+v", step, entries, status.Repositories)
		}
		slices.SortFunc(entries, func(a, b entry) int { return a.PublishedAt.Compare(b.PublishedAt) })
		last := entries[len(entries)-1]
		if step == 0 {
			matchGitLabGolden(t, last, cfg, "entry-gitlab-v1.json")
			source := status.Sources["lab"]
			source.BaseURL = "https://lab.example.test/gitlab"
			status.Sources["lab"] = source
			matchGitLabContract(t, status, "heartbeat-gitlab-v1.json")
			// Standing authorizations check the event's instance; github's evidence bytes keep no source field.
			var evidence publishedEvent
			if err := readBrokerJSON(g.statePath(publishedEventName(last.ID)), &evidence); err != nil ||
				evidence.Source != "lab" || evidence.Author != last.Author.ID || evidence.Thread != last.Thread {
				t.Fatalf("GitLab event evidence %+v: %v", evidence, err)
			}
			if data, _ := json.Marshal(publishedEvent{Repository: "o/r"}); bytes.Contains(data, []byte("source")) {
				t.Fatalf("github evidence gained a source field: %s", data)
			}
		}
		if step == 5 && (last.Snapshot.CIConclusion != "success" || !slices.Equal(last.Kinds, []string{"pr_updated"})) {
			t.Fatalf("wrong recovery facts: %+v", last)
		}
		if step == 10 && (!slices.ContainsFunc(entries, func(e entry) bool {
			return e.Thread == "lab:"+gitLabTestRepo+"/merge_requests/8" && slices.Equal(e.Kinds, []string{"pr_opened"})
		}) || status.Repositories["lab:"+gitLabTestRepo].LastError != "") {
			t.Fatalf("missing MR blocked unrelated intake: status %+v", status.Repositories)
		}
		if step == 12 {
			matchGitLabGolden(t, last, cfg, "entry-gitlab-closed-v1.json")
		}
		data, err := os.ReadFile(g.statePath("checkpoints.json"))
		if err != nil {
			t.Fatal(err)
		}
		if step == 11 && !bytes.Equal(checkpoint, data) {
			t.Fatal("incomplete detail read advanced checkpoint")
		}
		checkpoint = data
	}
}

func matchGitLabGolden(t *testing.T, e entry, cfg sourceConfig, fixture string) {
	t.Helper()
	e.URL = strings.Replace(e.URL, cfg.BaseURL, "https://lab.example.test/gitlab", 1)
	e.Snapshot.Parent = strings.Replace(e.Snapshot.Parent, cfg.BaseURL, "https://lab.example.test/gitlab", 1)
	matchGitLabContract(t, e, fixture)
}

func matchGitLabContract(t *testing.T, value any, fixture string) {
	t.Helper()
	data, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	want, err := os.ReadFile(filepath.Join("testdata", "contract", fixture))
	if err != nil || !bytes.Equal(append(data, '\n'), want) {
		t.Errorf("%s: %v\n%s", fixture, err, data)
	}
}

func TestGitLabPollingRequiresCurrentScopeEvidence(t *testing.T) {
	now := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	for _, tc := range []struct {
		name, body string
		want       pollStatus
	}{
		{"null scopes", `{"id":22,"scopes":null}`, errGitLabScopes},
		{"unverifiable scopes", `{"id":22,"scopes":"read_api"}`, errGitLabScopes},
		{"expired", `{"id":22,"scopes":["read_api"],"expires_at":"2026-11-30"}`, errGitLabRejected},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg := fakeGitLab(t, "lab", []int64{42}, func(w http.ResponseWriter, r *http.Request) {
				if r.URL.EscapedPath() != gitLabAPI+"/personal_access_tokens/self" {
					t.Errorf("unverified token reached %s", r.URL)
				}
				fmt.Fprint(w, tc.body)
			})
			g := gitLabTestGateway(t, func() time.Time { return now }, cfg)
			status := gitLabCycle(t, g)
			if got := status.Repositories["lab:"+gitLabTestRepo].LastError; got != string(tc.want) {
				t.Fatalf("repository error = %q, want %q", got, tc.want)
			}
			if got := gitLabEntries(t, g); len(got) != 0 {
				t.Fatalf("unverified token published %d entries", len(got))
			}
		})
	}
}

func TestGitLabPollsAfterServerUpgrade(t *testing.T) {
	var upgraded atomic.Bool
	cfg := fakeGitLabWithNoNotes(t, "lab", []int64{42}, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.EscapedPath() {
		case gitLabAPI + "/personal_access_tokens/self":
			fmt.Fprint(w, `{"id":22,"scopes":["read_api"]}`)
		case gitLabAPI + "/version":
			if upgraded.Load() {
				fmt.Fprint(w, `{"version":"18.11.0"}`)
			} else {
				fmt.Fprint(w, `{"version":"18.10.0"}`)
			}
		case gitLabMRs:
			fmt.Fprint(w, `[{"iid":7,"state":"opened","author":{"id":42}}]`)
		case gitLabMRs + "/7":
			fmt.Fprint(w, `{"iid":7,"state":"opened","author":{"id":42}}`)
		default:
			t.Errorf("unexpected route %s", r.URL)
			w.WriteHeader(http.StatusNotFound)
		}
	})
	g := gitLabTestGateway(t, time.Now, cfg)
	if got := gitLabCycle(t, g).Sources["lab"].VersionStatus; got != string(errGitLabOld) {
		t.Fatalf("old version status = %q", got)
	}
	if got := len(gitLabEntries(t, g)); got != 0 {
		t.Fatalf("published %d entries before upgrade", got)
	}
	upgraded.Store(true)
	if got := gitLabCycle(t, g).Sources["lab"].VersionStatus; got != "verified" {
		t.Fatalf("upgraded version status = %q", got)
	}
	if got := len(gitLabEntries(t, g)); got != 1 {
		t.Fatalf("published %d entries after upgrade, want 1", got)
	}
}

func TestGitLabCredentialIsolationAndReplacement(t *testing.T) {
	var firstPhase atomic.Int32
	var versionReads, scopeReads atomic.Int32
	first := fakeGitLabWithNoNotes(t, "lab-a", []int64{42}, func(w http.ResponseWriter, r *http.Request) {
		phase := firstPhase.Load()
		switch r.URL.EscapedPath() {
		case gitLabAPI + "/personal_access_tokens/self":
			scopeReads.Add(1)
			switch phase {
			case 0:
				fmt.Fprint(w, `{"id":22,"scopes":["read_api","api"]}`)
			case 4:
				w.WriteHeader(401)
			default:
				if r.Header.Get("PRIVATE-TOKEN") != "replacement-token" {
					t.Error("replacement not used")
				}
				fmt.Fprint(w, `{"id":23,"scopes":["read_api"],"expires_at":"2027-01-15"}`)
			}
		case gitLabAPI + "/version":
			versionReads.Add(1)
			if phase == 1 {
				fmt.Fprint(w, `{"version":"unverified"}`)
			} else {
				fmt.Fprint(w, `{"version":"18.11.0"}`)
			}
		case gitLabMRs:
			fmt.Fprint(w, `[{"iid":7,"state":"opened","author":{"id":42}}]`)
		case gitLabMRs + "/7":
			fmt.Fprint(w, `{"iid":7,"state":"opened","author":{"id":42}}`)
		default:
			t.Errorf("unexpected route %s", r.URL)
			w.WriteHeader(404)
		}
	})
	second := fakeGitLabWithNoNotes(t, "lab-b", []int64{42}, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.EscapedPath() {
		case gitLabAPI + "/personal_access_tokens/self":
			fmt.Fprint(w, `{"id":22,"scopes":["read_api"],"expires_at":null}`)
		case gitLabAPI + "/version":
			fmt.Fprint(w, `{"version":"19.0.0-pre"}`)
		case gitLabMRs:
			fmt.Fprint(w, `[{"iid":7,"state":"opened","author":{"id":42}}]`)
		case gitLabMRs + "/7":
			fmt.Fprint(w, `{"iid":7,"state":"opened","author":{"id":42}}`)
		default:
			t.Errorf("unexpected route %s", r.URL)
			w.WriteHeader(404)
		}
	})
	for _, name := range []string{"old", "empty"} {
		cfg := fakeGitLabWithNoNotes(t, name, nil, func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.EscapedPath() {
			case gitLabAPI + "/personal_access_tokens/self":
				fmt.Fprint(w, `{"id":1,"scopes":["read_api"]}`)
			case gitLabAPI + "/version":
				if name == "old" {
					fmt.Fprint(w, `{"version":"18.10.9"}`)
				} else {
					fmt.Fprint(w, `{"version":"18.11.0"}`)
				}
			default:
				t.Errorf("empty author list sent %s", r.URL)
				w.WriteHeader(404)
			}
		})
		g := gitLabTestGateway(t, time.Now, cfg)
		status := gitLabCycle(t, g)
		if len(gitLabEntries(t, g)) != 0 || (name == "old" && status.Sources[name].VersionStatus != "version too old") || (name == "empty" && status.Repositories[name+":"+gitLabTestRepo].LastSuccess == nil) {
			t.Fatalf("wrong status: %+v", status)
		}
	}
	now := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	g := gitLabTestGateway(t, func() time.Time { return now }, first, second)
	status := gitLabCycle(t, g)
	if len(gitLabEntries(t, g)) != 1 || !strings.Contains(status.Sources[first.Name].Credential.Status, "read_api") || status.Sources[second.Name].Credential.ExpiresAt != "unknown" {
		t.Fatalf("wrong first status: %+v", status)
	}
	writeFixture(t, first.TokenFile, []byte("replacement-token"), 0600)
	firstPhase.Store(1)
	status = gitLabCycle(t, g)
	if len(gitLabEntries(t, g)) != 1 || status.Sources[first.Name].VersionStatus != "version not verified" {
		t.Fatalf("wrong version status: %+v", status)
	}
	firstPhase.Store(2)
	status = gitLabCycle(t, g)
	credential := status.Sources[first.Name].Credential
	if credential.ID != 23 || credential.ExpiresAt != "2027-01-15" {
		t.Fatalf("wrong replacement status: %+v", credential)
	}
	entries := gitLabEntries(t, g)
	if len(entries) != 2 || entries[0].ID == entries[1].ID || entries[0].Thread == entries[1].Thread || entries[0].Snapshot.CIConclusion != "unknown" || entries[0].Snapshot.MergeBaseCI != "unknown" {
		t.Fatalf("wrong isolated entries: %+v", entries)
	}
	var checkpoints map[string]string
	if err := readState(g.statePath("checkpoints.json"), &checkpoints); err != nil || checkpoints[first.Name+":"+gitLabTestRepo] == "" || checkpoints[second.Name+":"+gitLabTestRepo] == "" {
		t.Fatalf("wrong checkpoints %v (%v)", checkpoints, err)
	}
	var l ledger
	if err := readState(g.statePath("ledger.json"), &l); err != nil || len(l.Objects) != 2 {
		t.Fatalf("wrong ledger: %+v (%v)", l, err)
	}
	now = now.Add(24 * time.Hour)
	firstPhase.Store(4)
	status = gitLabCycle(t, g)
	if status.Sources[first.Name].Credential.Status != "credential rejected" || status.Sources[first.Name].Credential.ExpiresAt != "unknown" || !status.Repositories[second.Name+":"+gitLabTestRepo].LastSuccess.Equal(now) || scopeReads.Load() != 3 || versionReads.Load() != 2 {
		t.Fatalf("wrong refresh status: %+v (scope=%d version=%d)", status, scopeReads.Load(), versionReads.Load())
	}
}

func TestGitLabRatePacingAndAccessErrors(t *testing.T) {
	now := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	reset := fmt.Sprint(now.Add(2 * time.Minute).Unix())
	var calls atomic.Int32
	cfg := fakeGitLabWithNoNotes(t, "lab", []int64{42}, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.EscapedPath() {
		case gitLabAPI + "/version":
			fmt.Fprint(w, `{"version":"18.11.0"}`)
		case gitLabAPI + "/personal_access_tokens/self":
			fmt.Fprint(w, `{"id":22,"scopes":["read_api"]}`)
		case gitLabMRs:
			switch calls.Add(1) {
			case 1:
				w.WriteHeader(403)
			case 2:
				w.Header().Set("Retry-After", "30")
				w.WriteHeader(429)
			case 3:
				w.Header().Set("RateLimit-Remaining", "0")
				w.Header().Set("RateLimit-Reset", reset)
				fmt.Fprint(w, `[]`)
			default:
				fmt.Fprint(w, `[]`)
			}
		default:
			t.Errorf("unexpected route %s", r.URL)
			w.WriteHeader(404)
		}
	})
	g := gitLabTestGateway(t, func() time.Time { return now }, cfg)
	for _, step := range []struct {
		advance time.Duration
		calls   int32
		status  string
	}{
		{0, 1, "GitLab refused access to an API endpoint"},
		{0, 2, "GitLab rate limit: polling paused"},
		{29 * time.Second, 2, "GitLab rate limit: polling paused"},
		{time.Second, 3, "GitLab rate limit: polling paused"},
		{time.Minute, 3, "GitLab rate limit: polling paused"},
		{30 * time.Second, 4, ""},
	} {
		now = now.Add(step.advance)
		status := gitLabCycle(t, g).Repositories["lab:"+gitLabTestRepo]
		if calls.Load() != step.calls || status.LastError != step.status {
			t.Fatalf("after %v: calls=%d status=%+v", now, calls.Load(), status)
		}
	}
}
