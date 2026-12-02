package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io/fs"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const testPulls = "/repos/" + testRepo + "/pulls"

func noGitHubCI(w http.ResponseWriter, r *http.Request) bool {
	if strings.HasPrefix(r.URL.Path, testGitHubRepo+"/compare/") || r.URL.Path == testGitHubRepo+"/actions/runs" {
		http.NotFound(w, r)
		return true
	}
	return false
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(req *http.Request) (*http.Response, error) { return f(req) }

func githubGateway(t *testing.T, config string, handler http.HandlerFunc, now func() time.Time) *gateway {
	t.Helper()
	return githubGatewayWithComments(t, config, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == testComments || r.URL.Path == "/repos/owner/other/issues/comments" {
			fmt.Fprint(w, "[]")
			return
		}
		handler(w, r)
	}, now)
}

func githubGatewayWithComments(t *testing.T, config string, handler http.HandlerFunc, now func() time.Time, siblings ...func(sourceConfig, string) source) *gateway {
	t.Helper()
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	target, err := url.Parse(server.URL)
	if err != nil {
		t.Fatal(err)
	}
	g, err := openGateway(config, func(cfg sourceConfig, token string) source {
		if cfg.Kind != "github" {
			if len(siblings) != 1 {
				t.Fatalf("no fake poll source for %s", cfg.Name)
			}
			return siblings[0](cfg, token)
		}
		gh := newGitHub(token, now)
		gh.http.Transport = roundTripFunc(func(req *http.Request) (*http.Response, error) {
			if req.URL.Scheme != "https" || req.URL.Host != "api.github.com" || req.Method != http.MethodGet {
				t.Error("gateway attempted a request outside the GitHub GET boundary")
				return nil, fmt.Errorf("unexpected request destination or method")
			}
			if req.Header.Get("Authorization") != "Bearer "+testToken {
				t.Error("GitHub request lacks the configured token")
			}
			forward := req.Clone(req.Context())
			forward.URL.Scheme, forward.URL.Host = target.Scheme, target.Host
			return server.Client().Transport.RoundTrip(forward)
		})
		return gh
	}, now, false)
	if err != nil {
		t.Fatal(err)
	}
	return g
}

func runGitHubCycle(t *testing.T, g *gateway) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := g.cycle(ctx); err != nil {
		t.Fatal(err)
	}
	if err := ctx.Err(); err != nil {
		t.Fatal(err)
	}
}

func TestGitHubPublishesDependabotByStableID(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	g := githubGateway(t, config, func(w http.ResponseWriter, r *http.Request) {
		if noGitHubCI(w, r) {
			return
		}
		if r.URL.Path != testPulls || r.URL.RawQuery != "per_page=100&state=open" {
			t.Error("expected only the configured repository's open pulls")
			http.NotFound(w, r)
			return
		}
		fmt.Fprint(w, `[
			{"number":29,"state":"open","user":{"id":2,"login":"dependabot[bot]"}},
			{"number":31,"state":"open","title":"Bump package","body":"Update dependencies.",
			 "user":{"id":49699333,"login":"renamed[bot]","type":"Bot"},"author_association":"CONTRIBUTOR",
			 "head":{"sha":"abc123"},"base":{"ref":"master"}}]`)
	}, func() time.Time { return testTime })
	runGitHubCycle(t, g)
	_, data := takeEntry(t, inbox)
	var got entry
	if err := json.Unmarshal(data, &got); err != nil {
		t.Fatal(err)
	}
	if len(got.Kinds) != 1 || got.Kinds[0] != "pr_opened" || got.Thread != "github:FrauH0lle/niwa.el/pull/31" ||
		got.Author == nil || got.Author.Login != "renamed[bot]" || got.Snapshot.Title != "Bump package" {
		t.Fatalf("unexpected Dependabot entry: %s", data)
	}
}

func noGitHubEntry(t *testing.T, inbox string) {
	t.Helper()
	files, err := os.ReadDir(filepath.Join(inbox, "new"))
	if err != nil || len(files) != 0 {
		t.Fatalf("expected no new entry, got %v (%v)", files, err)
	}
}

func pullJSON(state, title, body, head string) string {
	return fmt.Sprintf(`{"number":31,"state":%q,"title":%q,"body":%q,
		"user":{"id":49699333,"login":"dependabot[bot]","type":"Bot"},"author_association":"CONTRIBUTOR",
		"head":{"sha":%q},"base":{"ref":"master"}}`, state, title, body, head)
}

func TestGitHubReconcilesEditsAndConfirmedClosureAcrossRestarts(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	var phase, detailReads atomic.Int32
	handler := func(w http.ResponseWriter, r *http.Request) {
		if noGitHubCI(w, r) {
			return
		}
		i := phase.Load()
		switch r.URL.Path {
		case testPulls:
			var pull string
			switch i {
			case 0, 1:
				pull = pullJSON("open", "Bump package", "Update dependencies.", "abc123")
			case 2:
				pull = pullJSON("open", "Bump again", "Update dependencies.", "abc123")
			case 3:
				pull = pullJSON("open", "Bump again", "Revised description.", "abc123")
			case 4, 10:
				pull = pullJSON("open", "Bump again", "Revised description.", "def456")
			}
			fmt.Fprint(w, "["+pull+"]")
		case testPulls + "/31":
			detailReads.Add(1)
			switch i {
			case 5:
				http.Error(w, "not available", http.StatusBadGateway)
			case 6:
				http.NotFound(w, r)
			case 7:
				fmt.Fprint(w, pullJSON("open", "Bump again", "Revised description.", "def456"))
			case 8:
				fmt.Fprint(w, pullJSON("closed", "Bump again", "Revised description.", "def456"))
			case 11:
				pull := pullJSON("open", "Bump again", "Revised description.", "def456")
				fmt.Fprint(w, strings.TrimSuffix(pull, "}")+`,"merged":true}`)
			default:
				t.Errorf("unexpected detail read in phase %d", i)
				http.NotFound(w, r)
			}
		default:
			t.Errorf("unexpected endpoint: %s", r.URL.Path)
			http.NotFound(w, r)
		}
	}
	seen := map[string]bool{}
	for i, kind := range []string{
		"pr_opened", "", "pr_updated", "pr_updated", "pr_updated", "", "", "", "pr_closed", "", "pr_opened", "pr_closed",
	} {
		phase.Store(int32(i))
		now := func() time.Time { return testTime.Add(time.Duration(i) * time.Minute) }
		runGitHubCycle(t, githubGateway(t, config, handler, now))
		if kind == "" {
			noGitHubEntry(t, inbox)
			continue
		}
		name, data := takeEntry(t, inbox)
		var got entry
		if err := json.Unmarshal(data, &got); err != nil {
			t.Fatal(err)
		}
		if len(got.Kinds) != 1 || got.Kinds[0] != kind || seen[name] {
			t.Fatalf("phase %d wanted a new %s entry, got %s", i, kind, data)
		}
		seen[name] = true
		if fixture := map[int]string{2: "dependabot-updated-v1.json", 8: "dependabot-closed-v1.json"}[i]; fixture != "" {
			expected, err := os.ReadFile(filepath.Join("testdata", "contract", fixture))
			if err != nil || !bytes.Equal(expected, data) {
				t.Errorf("output differs from %s (%v):\n%s", fixture, err, data)
			}
		}
	}
	if count := detailReads.Load(); count != 5 {
		t.Fatalf("wanted one detail read per missing scan until confirmed, got %d", count)
	}
}

func TestGitHubConditionalPaginationRequiresEveryPage(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	var phase, calls atomic.Int32
	g := githubGateway(t, config, func(w http.ResponseWriter, r *http.Request) {
		if noGitHubCI(w, r) {
			return
		}
		calls.Add(1)
		i := phase.Load()
		if r.URL.Path != testPulls || r.URL.Query().Get("state") != "open" {
			t.Errorf("unexpected page endpoint: %s", r.URL.Path)
			http.NotFound(w, r)
			return
		}
		etag := r.Header.Get("If-None-Match")
		switch r.URL.Query().Get("page") {
		case "":
			switch i {
			case 0, 1:
				w.Header().Set("Link", `<https://api.github.com/repositories/123/pulls?page=2>; rel="next"`)
				if i == 0 {
					w.Header().Set("ETag", `"first"`)
					fmt.Fprint(w, "[]")
				} else {
					if etag != `"first"` {
						t.Errorf("first page conditional header = %q", etag)
					}
					w.Header().Set("ETag", `"first-changed"`)
					fmt.Fprint(w, "["+strings.Replace(pullJSON("open", "New on page one", "", "aaa"), `"number":31`, `"number":32`, 1)+"]")
				}
			default:
				if etag != `"first-changed"` {
					t.Errorf("first page conditional header = %q", etag)
				}
				w.WriteHeader(http.StatusNotModified)
			}
		case "2":
			if i > 0 && etag != `"second"` {
				t.Errorf("second page conditional header = %q", etag)
			}
			switch i {
			case 0:
				w.Header().Set("ETag", `"second"`)
				fmt.Fprint(w, "["+pullJSON("open", "Page two", "", "abc")+"]")
			case 1:
				fmt.Fprint(w, `[{"number":31`)
			case 2:
				w.WriteHeader(http.StatusNotModified)
			case 3:
				fmt.Fprint(w, "["+pullJSON("open", "Page two edited", "", "abc")+"]")
			}
		default:
			t.Error("unexpected page number")
		}
	}, func() time.Time { return testTime.Add(time.Duration(phase.Load()) * time.Minute) })
	for i, want := range []string{"pr_opened", "", "pr_opened", "pr_updated"} {
		phase.Store(int32(i))
		runGitHubCycle(t, g)
		if want == "" {
			noGitHubEntry(t, inbox)
			continue
		}
		_, data := takeEntry(t, inbox)
		var got entry
		if err := json.Unmarshal(data, &got); err != nil {
			t.Fatal(err)
		}
		if len(got.Kinds) != 1 || got.Kinds[0] != want {
			t.Fatalf("phase %d wanted %s, got %s", i, want, data)
		}
	}
	if got := calls.Load(); got != 8 {
		t.Fatalf("expected both pages on all four scans, got %d calls", got)
	}
}

func TestGitHubPreservesInvalidCheckpoint(t *testing.T) {
	for _, checkpoint := range []string{
		``, `null`, `[]`, `{"open_pulls":null}`, `{"open_pulls":[0]}`, `{"open_pulls":[31,31]}`,
		`{"open_pulls":[31],"pull_ci":{"32":{}}}`, `{"open_pulls":[31],"pull_ci":{"31":null}}`,
		`{"comments_through":"0001-01-01T00:00:00Z"}`, `{"open_pull":[31]}`,
	} {
		t.Run("checkpoint="+checkpoint, func(t *testing.T) {
			inbox, _, config := testConfig(t, testRepo)
			g := githubGateway(t, config, func(w http.ResponseWriter, _ *http.Request) {
				t.Error("requested GitHub with an invalid checkpoint")
				fmt.Fprint(w, "[]")
			}, func() time.Time { return testTime })
			path := g.statePath("checkpoints.json")
			var saved *string
			if checkpoint != "" {
				saved = &checkpoint
			}
			original, err := json.Marshal(map[string]*string{testRepo: saved})
			if err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(path, original, 0600); err != nil {
				t.Fatal(err)
			}
			runGitHubCycle(t, g)
			noGitHubEntry(t, inbox)
			if got, err := os.ReadFile(path); err != nil || !bytes.Equal(got, original) {
				t.Fatalf("invalid checkpoint changed: %s (%v)", got, err)
			}
			if !strings.Contains(g.heartbeat.Repositories["github:"+testRepo].LastError, "checkpoint") {
				t.Fatal("heartbeat did not explain the invalid checkpoint")
			}
		})
	}
}

func TestGitHubPreservesCheckpointOnPaginationGap(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	var phase atomic.Int32
	g := githubGateway(t, config, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case testPulls:
			if r.URL.Query().Has("page") {
				t.Error("followed a nonconsecutive page link")
				fmt.Fprint(w, "[]")
				return
			}
			title := "Original"
			if phase.Load() == 1 {
				title = "Partial update"
				w.Header().Set("Link", `<?page=3>; rel="next"`)
			}
			fmt.Fprint(w, "["+pullJSON("open", title, "", "")+"]")
		default:
			t.Errorf("unexpected endpoint: %s", r.URL.Path)
		}
	}, func() time.Time { return testTime.Add(time.Duration(phase.Load()) * time.Minute) })
	runGitHubCycle(t, g)
	takeEntry(t, inbox)
	path := g.statePath("checkpoints.json")
	original, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	phase.Store(1)
	runGitHubCycle(t, g)
	noGitHubEntry(t, inbox)
	if got, err := os.ReadFile(path); err != nil || !bytes.Equal(got, original) {
		t.Fatalf("incomplete poll changed checkpoint: %s (%v)", got, err)
	}
}

func TestGitHubPreservesCheckpointOnPollRequestLimit(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	var phase, calls atomic.Int32
	g := githubGateway(t, config, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != testPulls {
			t.Errorf("unexpected endpoint: %s", r.URL.Path)
			return
		}
		if phase.Load() == 0 {
			fmt.Fprint(w, "["+pullJSON("open", "Original", "", "")+"]")
			return
		}
		page := calls.Add(1)
		if page <= githubMaxPollRequests {
			w.Header().Set("Link", fmt.Sprintf(`<?page=%d>; rel="next"`, page+1))
		}
		fmt.Fprintf(w, `[{"number":%d,"state":"open","body":"irrelevant text","user":{"id":2}}]`, 31+page)
	}, func() time.Time { return testTime.Add(time.Duration(phase.Load()) * time.Minute) })
	runGitHubCycle(t, g)
	takeEntry(t, inbox)
	path := g.statePath("checkpoints.json")
	original, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	phase.Store(1)
	runGitHubCycle(t, g)
	if got := calls.Load(); got != githubMaxPollRequests {
		t.Fatalf("wanted exactly %d requests, got %d", githubMaxPollRequests, got)
	}
	noGitHubEntry(t, inbox)
	if got, err := os.ReadFile(path); err != nil || !bytes.Equal(got, original) {
		t.Fatalf("over-budget poll changed checkpoint: %s (%v)", got, err)
	}
	if g.heartbeat.Repositories["github:"+testRepo].LastError != errGitHubPollLimit.Error() {
		t.Fatal("heartbeat did not explain the exhausted scan budget")
	}
}

func TestGitHubCachedPagesCountAgainstPollByteBudget(t *testing.T) {
	_, _, config := testConfig(t, testRepo)
	g := githubGateway(t, config, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("page") == "" {
			w.Header().Set("Link", `<?page=2>; rel="next"`)
		}
		if r.Header.Get("If-None-Match") != "" {
			w.WriteHeader(http.StatusNotModified)
			return
		}
		w.Header().Set("ETag", `"cached"`)
		fmt.Fprint(w, "[]")
	}, func() time.Time { return testTime })
	s := g.sources[0].source.(*githubSource)
	for _, budget := range []int{4, 3} {
		s.requestsLeft, s.bytesLeft = 2, budget
		_, err := githubList[githubPull](context.Background(), s, testPulls, url.Values{"per_page": {"100"}})
		if (budget == 4 && err != nil) || (budget == 3 && err != errGitHubPollLimit) {
			t.Fatalf("byte budget %d returned %v", budget, err)
		}
	}
}

func TestGitHubRateSignalsPaceTheNextRepository(t *testing.T) {
	for _, tc := range []struct {
		name   string
		status int
		header http.Header
		delay  time.Duration
	}{
		{"poll interval", 200, http.Header{"X-Poll-Interval": {"7"}}, 7 * time.Second},
		{"primary reset", 200, http.Header{
			"X-Ratelimit-Remaining": {"0"}, "X-Ratelimit-Reset": {fmt.Sprint(testTime.Add(12 * time.Second).Unix())},
		}, 12 * time.Second},
		{"retry seconds", 429, http.Header{"Retry-After": {"10"}}, 10 * time.Second},
		{"retry date", 403, http.Header{"Retry-After": {testTime.Add(15 * time.Second).Format(http.TimeFormat)}}, 15 * time.Second},
		{"forbidden fallback", 403, nil, time.Minute},
		{"too many fallback", 429, nil, time.Minute},
	} {
		t.Run(tc.name, func(t *testing.T) {
			const secondRepo = "owner/other"
			inbox, _, config := testConfig(t, testRepo, secondRepo)
			var calls atomic.Int32
			now := testTime
			g := githubGateway(t, config, func(w http.ResponseWriter, r *http.Request) {
				if calls.Add(1) == 1 {
					if r.URL.Path != testPulls {
						t.Error("unexpected first repository")
					}
					for k, values := range tc.header {
						for _, v := range values {
							w.Header().Add(k, v)
						}
					}
					w.WriteHeader(tc.status)
				}
				fmt.Fprint(w, "[]")
			}, func() time.Time { return now })
			// The fake clock sets the delay; a short deadline observes it without sleeping for it.
			checkBlocked := func() {
				t.Helper()
				ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
				defer cancel()
				if err := g.cycle(ctx); err != nil {
					t.Fatal(err)
				}
				if ctx.Err() == nil || calls.Load() != 1 {
					t.Fatalf("request issued before the retry time: %d calls", calls.Load())
				}
			}
			checkBlocked()
			if tc.name == "primary reset" {
				data, err := os.ReadFile(filepath.Join(inbox, "gateway.json"))
				var got heartbeat
				if err != nil || json.Unmarshal(data, &got) != nil || got.Repositories["github:"+testRepo].RateRemaining == nil || *got.Repositories["github:"+testRepo].RateRemaining != 0 {
					t.Fatalf("heartbeat did not report exhausted primary budget: %s (%v)", data, err)
				}
			}
			now = testTime.Add(tc.delay - time.Second)
			checkBlocked()
			now = testTime.Add(tc.delay)
			runGitHubCycle(t, g)
			if count := calls.Load(); count != 3 {
				t.Fatalf("expected both repositories to resume, got %d calls total", count)
			}
		})
	}
}

func TestGitHubNeverFollowsRedirectsOrLeaksToken(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	var phase, calls atomic.Int32
	g := githubGateway(t, config, func(w http.ResponseWriter, r *http.Request) {
		if noGitHubCI(w, r) {
			return
		}
		calls.Add(1)
		if r.URL.Path != testPulls {
			t.Error("gateway followed an unconfigured endpoint")
			http.NotFound(w, r)
			return
		}
		switch phase.Load() {
		case 0:
			w.Header().Set("Location", "https://example.invalid/"+testToken)
			http.Error(w, "redirect error: "+testToken, http.StatusFound)
		case 1:
			w.Header().Set("Link", `<https://example.invalid/repos/`+testRepo+`/pulls?page=2>; rel="next"`)
			fmt.Fprint(w, "["+pullJSON("open", "Untrusted Link", "", "abc")+"]")
		case 2:
			w.Header().Set("Link", `<https://api.github.com/repos/owner/other/pulls?page=2>; rel="next"`)
			fmt.Fprint(w, "["+pullJSON("open", "Unconfigured repo Link", "", "abc")+"]")
		case 3:
			fmt.Fprint(w, "["+pullJSON("open", "Reflected token", testToken, "abc")+"]")
		}
	}, func() time.Time { return testTime })
	for i := int32(0); i < 4; i++ {
		phase.Store(i)
		runGitHubCycle(t, g)
		noGitHubEntry(t, inbox)
		if got := calls.Load(); got != i+1 {
			t.Fatalf("phase %d: unexpected request count %d", i, got)
		}
	}
	if err := filepath.WalkDir(inbox, func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		data, err := os.ReadFile(path)
		if bytes.Contains(data, []byte(testToken)) {
			t.Error("gateway persisted the configured token")
		}
		return err
	}); err != nil {
		t.Fatal(err)
	}
}

func TestGitHubRecoversTrackingAfterCheckpointWriteFails(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	checkpoint := filepath.Join(defaultStateDir(inbox), "checkpoints.json")
	g := githubGateway(t, config, func(w http.ResponseWriter, r *http.Request) {
		if noGitHubCI(w, r) {
			return
		}
		// Fail after the gateway has read checkpoints and before it commits this one.
		if err := os.Mkdir(checkpoint, 0700); err != nil {
			t.Error(err)
		}
		fmt.Fprint(w, "["+pullJSON("open", "Bump", "", "abc")+"]")
	}, func() time.Time { return testTime })
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := g.cycle(ctx); err == nil {
		t.Fatal("checkpoint write unexpectedly succeeded")
	}
	takeEntry(t, inbox)
	if err := os.Remove(checkpoint); err != nil {
		t.Fatal(err)
	}
	g = githubGateway(t, config, func(w http.ResponseWriter, r *http.Request) {
		if noGitHubCI(w, r) {
			return
		}
		switch r.URL.Path {
		case testPulls:
			fmt.Fprint(w, "[]")
		case testPulls + "/31":
			fmt.Fprint(w, pullJSON("closed", "Bump", "", "abc"))
		default:
			t.Error("unexpected request during recovery")
			http.NotFound(w, r)
		}
	}, func() time.Time { return testTime.Add(time.Minute) })
	runGitHubCycle(t, g)
	_, data := takeEntry(t, inbox)
	if !bytes.Contains(data, []byte(`"pr_closed"`)) {
		t.Fatalf("expected the recovered pull to close without replaying the committed open: %s", data)
	}
}
