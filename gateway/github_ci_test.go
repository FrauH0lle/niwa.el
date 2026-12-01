package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"sync/atomic"
	"testing"
	"time"
)

const testGitHubRepo = "/repos/" + testRepo

func TestGitHubCIConclusionContract(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("testdata", "contract", "ci-conclusions-v1.json"))
	if err != nil {
		t.Fatal(err)
	}
	var colors map[string]string
	if err := json.Unmarshal(data, &colors); err != nil {
		t.Fatal(err)
	}
	if len(colors) != len(githubConclusions)+1 {
		t.Fatal("fixture must cover every final conclusion plus unknown")
	}
	for _, conclusion := range append(slices.Clone(githubConclusions), "unknown") {
		color, ok := colors[conclusion]
		if got := githubFailed(conclusion); !ok || got != (color == "red") {
			t.Errorf("%q: githubFailed = %t, fixture color = %q", conclusion, got, color)
		}
	}
}

func TestGitHubBasePushAndRebase(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	steps := []struct {
		head, mergeBase string
		behindBy        int
		status          int
		kind            string
	}{
		{"abc", "aaa", 0, 200, "pr_opened"},
		{"abc", "aaa", 1, 200, "pr_updated"},
		{"abc", "aaa", 2, 200, ""},
		{"def", "bbb", 0, 200, "pr_updated"},
		{"def", "bbb", 0, 200, ""},
		{"aaa", "unknown", 0, 404, "pr_updated"},
		{"bbb", "unknown", 0, 422, "pr_updated"},
	}
	var phase atomic.Int32
	g := githubGateway(t, config, func(w http.ResponseWriter, r *http.Request) {
		step := steps[phase.Load()]
		switch r.URL.Path {
		case testPulls:
			fmt.Fprint(w, "["+pullJSON("open", "Bump", "", step.head)+"]")
		case testGitHubRepo + "/compare/master..." + step.head:
			w.WriteHeader(step.status)
			fmt.Fprintf(w, `{"behind_by":%d,"merge_base_commit":{"sha":%q}}`, step.behindBy, step.mergeBase)
		case testGitHubRepo + "/actions/runs":
			fmt.Fprint(w, `{"workflow_runs":[]}`)
		default:
			t.Errorf("unexpected endpoint: %s", r.URL.Path)
			http.NotFound(w, r)
		}
	}, func() time.Time { return testTime.Add(time.Duration(phase.Load()) * time.Minute) })
	for i, step := range steps {
		phase.Store(int32(i))
		runGitHubCycle(t, g)
		if step.kind == "" {
			noGitHubEntry(t, inbox)
			continue
		}
		_, data := takeEntry(t, inbox)
		var got entry
		if err := json.Unmarshal(data, &got); err != nil {
			t.Fatal(err)
		}
		if len(got.Kinds) != 1 || got.Kinds[0] != step.kind || got.Snapshot.MergeBase != step.mergeBase {
			t.Fatalf("phase %d wanted %s with merge base %s: %s", i, step.kind, step.mergeBase, data)
		}
		if got.Snapshot.CIConclusion != "unknown" || got.Snapshot.MergeBaseCI != "unknown" {
			t.Fatalf("phase %d wanted unknown CI with no Actions runs: %s", i, data)
		}
		if step.status == http.StatusOK {
			if got.Snapshot.Behind == nil || *got.Snapshot.Behind != (step.behindBy > 0) || got.Context.BehindBy == nil || *got.Context.BehindBy != step.behindBy {
				t.Fatalf("phase %d wanted behind_by=%d: %s", i, step.behindBy, data)
			}
		} else if got.Snapshot.Behind != nil || got.Context.BehindBy != nil {
			t.Fatalf("phase %d unavailable compare must not invent a behind count: %s", i, data)
		}
	}
}

func TestGitHubPublishesFinalCIButNotPendingReruns(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	steps := []struct {
		title, status, conclusion, wantCI string
		attempt                           int
		kinds                             []string
	}{
		{"Bump", "queued", "", "unknown", 1, []string{"pr_opened"}},
		{"Bump", "in_progress", "", "", 1, nil},
		{"Bump", "completed", "failure", "failure", 1, []string{"check_failed"}},
		{"Bump", "queued", "", "", 2, nil},
		{"Bump, edited", "in_progress", "", "failure", 2, []string{"pr_updated"}},
		{"Bump, edited", "completed", "success", "success", 2, []string{"pr_updated"}},
		{"Bump, edited", "completed", "success", "", 2, nil},
		{"Bump again", "completed", "failure", "failure", 3, []string{"pr_updated", "check_failed"}},
	}
	var phase atomic.Int32
	handler := func(w http.ResponseWriter, r *http.Request) {
		step := steps[phase.Load()]
		query := r.URL.Query()
		switch r.URL.Path {
		case testPulls:
			fmt.Fprint(w, "["+pullJSON("open", step.title, "", "abc")+"]")
		case testGitHubRepo + "/compare/master...abc":
			fmt.Fprint(w, `{"behind_by":1,"merge_base_commit":{"sha":"aaa"}}`)
		case testGitHubRepo + "/actions/runs":
			switch {
			case query.Get("head_sha") == "aaa" && query.Get("branch") == "master":
				fmt.Fprint(w, `{"workflow_runs":[{"id":50,"workflow_id":90,"status":"completed","conclusion":"failure"}]}`)
			case query.Get("head_sha") == "abc" && query.Get("branch") == "":
				fmt.Fprintf(w, `{"workflow_runs":[{"id":74,"workflow_id":90,"run_attempt":%d,"status":%q,"conclusion":%q}]}`,
					step.attempt, step.status, step.conclusion)
			default:
				t.Errorf("unexpected workflow query: %s", r.URL.RawQuery)
			}
		case testGitHubRepo + "/actions/runs/74/attempts/1/jobs", testGitHubRepo + "/actions/runs/74/attempts/3/jobs":
			if query.Get("page") == "" {
				w.Header().Set("Link", "<https://api.github.com"+r.URL.Path+"?page=2>; rel=\"next\"")
				fmt.Fprint(w, `{"jobs":[{"name":"unit","conclusion":"failure"},{"name":"lint","conclusion":"success"}]}`)
			} else {
				fmt.Fprint(w, `{"jobs":[{"name":"build","conclusion":"timed_out"},{"name":"unit","conclusion":"failure"}]}`)
			}
		default:
			t.Errorf("unexpected endpoint: %s", r.URL.Path)
			http.NotFound(w, r)
		}
	}
	for i, step := range steps {
		phase.Store(int32(i))
		// A pending rerun after process restart still carries the latest final result.
		g := githubGateway(t, config, handler, func() time.Time { return testTime.Add(time.Duration(i) * time.Minute) })
		runGitHubCycle(t, g)
		if step.kinds == nil {
			noGitHubEntry(t, inbox)
			continue
		}
		_, data := takeEntry(t, inbox)
		var got entry
		if err := json.Unmarshal(data, &got); err != nil {
			t.Fatal(err)
		}
		if !slices.Equal(got.Kinds, step.kinds) || got.Snapshot.CIConclusion != step.wantCI || got.Snapshot.MergeBaseCI != "failure" {
			t.Fatalf("phase %d wanted %v, head CI %s and base CI failure: %s", i, step.kinds, step.wantCI, data)
		}
		if step.wantCI == "failure" && !slices.Equal(got.Snapshot.FailingJobs, []string{"build", "unit"}) {
			t.Fatalf("phase %d missing failing jobs: %s", i, data)
		}
		if step.status != "completed" && !slices.Equal(got.Context.PendingChecks, []string{step.status}) {
			t.Fatalf("phase %d missing pending check context: %s", i, data)
		}
		if fixture := map[int]string{2: "dependabot-ci-failed-v1.json", 4: "dependabot-ci-pending-v1.json"}[i]; fixture != "" {
			expected, err := os.ReadFile(filepath.Join("testdata", "contract", fixture))
			if err != nil || !bytes.Equal(expected, data) {
				t.Errorf("output differs from %s (%v):\n%s", fixture, err, data)
			}
		}
	}
}

func TestGitHubReportsLatestCompletedCIAlongsideNewerPendingRun(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	var phase atomic.Int32
	handler := func(w http.ResponseWriter, r *http.Request) {
		step := phase.Load()
		switch r.URL.Path {
		case testPulls:
			fmt.Fprint(w, "["+pullJSON("open", fmt.Sprintf("Bump %d", step), "", "abc")+"]")
		case testGitHubRepo + "/compare/master...abc":
			fmt.Fprint(w, `{"behind_by":1,"merge_base_commit":{"sha":"aaa"}}`)
		case testGitHubRepo + "/actions/runs":
			fmt.Fprint(w, `{"workflow_runs":[{"id":11,"workflow_id":90,"run_number":1,"status":"completed","conclusion":"success"},`)
			if step == 0 {
				fmt.Fprint(w, `{"id":12,"workflow_id":90,"run_number":2,"run_attempt":1,"status":"completed","conclusion":"failure"},
				{"id":13,"workflow_id":90,"run_number":3,"status":"queued"}]}`)
			} else {
				fmt.Fprint(w, `{"id":12,"workflow_id":90,"run_number":2,"run_attempt":2,"status":"queued"}]}`)
			}
		case testGitHubRepo + "/actions/runs/12/attempts/1/jobs":
			fmt.Fprint(w, `{"jobs":[{"name":"unit","conclusion":"failure"}]}`)
		default:
			t.Errorf("unexpected endpoint: %s", r.URL.Path)
		}
	}
	for _, kinds := range [][]string{{"pr_opened", "check_failed"}, {"pr_updated"}} {
		g := githubGateway(t, config, handler, func() time.Time { return testTime.Add(time.Duration(phase.Load()) * time.Minute) })
		runGitHubCycle(t, g)
		_, data := takeEntry(t, inbox)
		var got entry
		if json.Unmarshal(data, &got) != nil || !slices.Equal(got.Kinds, kinds) ||
			got.Snapshot.CIConclusion != "failure" || got.Snapshot.MergeBaseCI != "failure" ||
			!slices.Equal(got.Snapshot.FailingJobs, []string{"unit"}) || !slices.Equal(got.Context.PendingChecks, []string{"queued"}) {
			t.Fatalf("expected latest completed failure and queued context: %s", data)
		}
		phase.Add(1)
	}
}

func TestGitHubRetriesIncompleteActionsLists(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	const runs = testGitHubRepo + "/actions/runs"
	const jobs = runs + "/1/jobs"
	var phase atomic.Int32
	g := githubGateway(t, config, func(w http.ResponseWriter, r *http.Request) {
		page := r.URL.Query().Get("page")
		switch r.URL.Path {
		case testPulls:
			fmt.Fprint(w, "["+pullJSON("open", "Bump", "", "abc")+"]")
		case testGitHubRepo + "/compare/master...abc":
			http.NotFound(w, r)
		case runs:
			if page == "" {
				w.Header().Set("Link", "<https://api.github.com"+runs+"?page=2>; rel=\"next\"")
				fmt.Fprint(w, `{"workflow_runs":[{"id":1,"workflow_id":90,"status":"completed","conclusion":"failure"}]}`)
			} else if phase.Load() == 0 {
				http.NotFound(w, r)
			} else {
				fmt.Fprint(w, `{"workflow_runs":[{"id":2,"workflow_id":91,"status":"completed","conclusion":"success"}]}`)
			}
		case jobs:
			if page == "" {
				w.Header().Set("Link", "<https://api.github.com"+jobs+"?page=2>; rel=\"next\"")
				fmt.Fprint(w, `{"jobs":[]}`)
			} else if phase.Load() == 1 {
				http.NotFound(w, r)
			} else {
				fmt.Fprint(w, `{"jobs":[{"name":"unit","conclusion":"failure"}]}`)
			}
		default:
			t.Errorf("unexpected endpoint: %s", r.URL.Path)
			http.NotFound(w, r)
		}
	}, func() time.Time { return testTime })
	for i := int32(0); i <= 2; i++ {
		phase.Store(i)
		runGitHubCycle(t, g)
		if i < 2 {
			noGitHubEntry(t, inbox)
			continue
		}
		_, data := takeEntry(t, inbox)
		var got entry
		if json.Unmarshal(data, &got) != nil || !slices.Equal(got.Kinds, []string{"pr_opened", "check_failed"}) ||
			got.Snapshot.CIConclusion != "failure" || !slices.Equal(got.Snapshot.FailingJobs, []string{"unit"}) {
			t.Fatalf("expected the first complete result with failed CI: %s", data)
		}
	}
}
