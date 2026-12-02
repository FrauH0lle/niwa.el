package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
	"unicode/utf8"
)

const testRepo = "FrauH0lle/niwa.el"
const testToken = "github_pat_fake_not_a_credential"

var testTime = time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)

type fakeSource func(context.Context, string, string) (Batch, error)

func (f fakeSource) Poll(ctx context.Context, repo, checkpoint string) (Batch, error) {
	return f(ctx, repo, checkpoint)
}

func githubTestConfig(token string, repos ...string) []sourceConfig {
	return []sourceConfig{{sourceIdentity: sourceIdentity{Kind: "github"}, Name: "github", TokenFile: token, Repositories: repos}}
}

func testConfig(t *testing.T, repos ...string) (string, string, string) {
	t.Helper()
	dir := t.TempDir()
	inbox, token, config := filepath.Join(dir, "inbox"), filepath.Join(dir, "token"), filepath.Join(dir, "config.json")
	writeFixture(t, token, []byte(testToken+"\n"), 0600)
	data, err := json.Marshal(map[string]any{
		"inbox": inbox, "poll_interval": "30s", "sources": githubTestConfig(token, repos...),
	})
	if err != nil {
		t.Fatal(err)
	}
	writeFixture(t, config, data, 0600)
	return inbox, token, config
}

func writeFixture(t *testing.T, path string, data []byte, mode os.FileMode) {
	t.Helper()
	if err := os.WriteFile(path, data, mode); err != nil {
		t.Fatal(err)
	}
}

func startGateway(t *testing.T, config string, f fakeSource, now func() time.Time) *gateway {
	t.Helper()
	g, err := openGateway(config, func(_ sourceConfig, token string) source {
		if token != testToken {
			t.Fatal("source did not receive the token file contents")
		}
		return f
	}, now, false)
	if err != nil {
		t.Fatal(err)
	}
	return g
}

func observedPR(title string) Observation {
	return Observation{
		ObjectKind: "pull", ObjectID: "31", Thread: "github:" + testRepo + "/pull/31",
		Kinds: []string{"pr_opened"}, URL: "https://github.com/" + testRepo + "/pull/31",
		Author:   &Author{ID: 49699333, Login: "dependabot[bot]", Type: "Bot", Association: "CONTRIBUTOR"},
		Snapshot: Snapshot{Title: title, Body: "Update dependencies.", State: "open", HeadSHA: "abc123", BaseRef: "master"},
	}
}

func takeEntry(t *testing.T, inbox string) (string, []byte) {
	t.Helper()
	dir := filepath.Join(inbox, "new")
	files, err := os.ReadDir(dir)
	if err != nil || len(files) != 1 {
		t.Fatalf("expected one published entry, got %v (%v)", files, err)
	}
	path := filepath.Join(dir, files[0].Name())
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	return files[0].Name(), data
}

func TestPublishesOnlySnapshotChangesAcrossRestarts(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	ids := map[string]bool{}
	for i, title := range []string{"Bump package", "Bump package", "Bump again", "Bump package"} {
		g := startGateway(t, config, func(_ context.Context, repo, _ string) (Batch, error) {
			if repo != testRepo {
				t.Fatalf("polled unexpected repository %q", repo)
			}
			pr := observedPR(title)
			if i == 1 {
				behind := 2
				pr.Context = Facts{BehindBy: &behind, PendingChecks: []string{"test"}}
			}
			return Batch{Observations: []Observation{pr}}, nil
		}, func() time.Time { return testTime.Add(time.Duration(i) * time.Minute) })
		if err := g.cycle(context.Background()); err != nil {
			t.Fatal(err)
		}
		if i == 1 {
			if files, err := os.ReadDir(filepath.Join(inbox, "new")); err != nil || len(files) != 0 {
				t.Fatalf("unchanged scan published entries: %v (%v)", files, err)
			}
			continue
		}
		name, _ := takeEntry(t, inbox)
		if ids[name] {
			t.Fatalf("changed snapshot reused %s", name)
		}
		ids[name] = true
	}
}

func TestRestartReplaysUncommittedPublicationBeforePolling(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	ledger := filepath.Join(defaultStateDir(inbox), "ledger.json")
	g := startGateway(t, config, func(_ context.Context, _, checkpoint string) (Batch, error) {
		if checkpoint != "" {
			t.Fatalf("initial checkpoint = %q", checkpoint)
		}
		if err := os.Mkdir(ledger, 0700); err != nil {
			t.Fatal(err)
		}
		return Batch{Observations: []Observation{observedPR("Original")}, Checkpoint: "original scan"}, nil
	}, func() time.Time { return testTime })
	if err := g.cycle(context.Background()); err == nil {
		t.Fatal("ledger commit to a directory succeeded")
	}
	name, original := takeEntry(t, inbox)
	if err := os.Remove(ledger); err != nil {
		t.Fatal(err)
	}
	g = startGateway(t, config, func(_ context.Context, _, checkpoint string) (Batch, error) {
		if checkpoint != "original scan" {
			t.Fatalf("replay did not finish the original scan before polling: %q", checkpoint)
		}
		replay, data := takeEntry(t, inbox)
		if replay != name || !bytes.Equal(data, original) {
			t.Fatal("restart did not replay the exact published entry")
		}
		return Batch{Observations: []Observation{observedPR("Changed while offline")}, Checkpoint: "finished"}, nil
	}, func() time.Time { return testTime.Add(time.Minute) })
	if err := g.cycle(context.Background()); err != nil {
		t.Fatal(err)
	}
	if changed, _ := takeEntry(t, inbox); changed == name {
		t.Fatal("changed observation reused the recovered ID")
	}
	g = startGateway(t, config, func(_ context.Context, _, checkpoint string) (Batch, error) {
		if checkpoint != "finished" {
			t.Fatalf("successful checkpoint did not survive restart: %q", checkpoint)
		}
		return Batch{Checkpoint: checkpoint}, nil
	}, func() time.Time { return testTime.Add(2 * time.Minute) })
	if err := g.cycle(context.Background()); err != nil {
		t.Fatal(err)
	}
}

func TestSnapshotTextCapKeepsUTF8AndDetectsHiddenChanges(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	pr := observedPR(strings.Repeat("a", 65513))
	pr.Snapshot.Body = "ä€aä first hidden tail"
	pr.Snapshot.FailingJobs = []string{"test"}
	g := startGateway(t, config, func(_ context.Context, _, _ string) (Batch, error) {
		return Batch{Observations: []Observation{pr}}, nil
	}, func() time.Time { return testTime })
	if err := g.cycle(context.Background()); err != nil {
		t.Fatal(err)
	}
	first, data := takeEntry(t, inbox)
	var got struct {
		Snapshot Snapshot
	}
	if err := json.Unmarshal(data, &got); err != nil {
		t.Fatal(err)
	}
	s := got.Snapshot
	if s.Body != "ä€a" || !utf8.ValidString(s.Body) || len(s.Title)+len(s.Body)+len(s.State)+len(s.HeadSHA)+len(s.BaseRef)+len(strings.Join(s.FailingJobs, "")) != 65536 || strings.Join(s.Truncated, " ") != "body failing_jobs" {
		t.Fatalf("bad text cap: body %q, jobs %v, truncation %v", s.Body, s.FailingJobs, s.Truncated)
	}
	pr.Snapshot.Body = "ä€aä another hidden tail"
	if err := g.cycle(context.Background()); err != nil {
		t.Fatal(err)
	}
	if changed, _ := takeEntry(t, inbox); changed == first {
		t.Fatal("an edit after the cap did not change the dedupe ID")
	}
}

func TestFailedPollUpdatesHeartbeatWithoutAdvancingCheckpoint(t *testing.T) {
	const secondRepo = "owner/other"
	inbox, _, config := testConfig(t, testRepo, secondRepo)
	now := testTime
	cycle := 0
	g := startGateway(t, config, func(_ context.Context, repo, checkpoint string) (Batch, error) {
		rate := 45 - cycle
		wantCheckpoint := "first complete"
		if cycle == 2 && repo == testRepo {
			wantCheckpoint = "next complete"
		}
		if cycle > 0 && checkpoint != wantCheckpoint {
			t.Fatalf("%s checkpoint = %q; want %q", repo, checkpoint, wantCheckpoint)
		}
		if cycle == 1 && repo == secondRepo {
			return Batch{
				Observations: []Observation{observedPR("incomplete page")}, Checkpoint: "incomplete", RateRemaining: &rate,
			}, errors.New("upstream response with " + testToken)
		}
		if cycle == 0 {
			return Batch{Checkpoint: "first complete", RateRemaining: &rate}, nil
		}
		return Batch{Checkpoint: "next complete", RateRemaining: &rate}, nil
	}, func() time.Time { return now })
	for ; cycle < 3; cycle++ {
		now = testTime.Add(time.Duration(cycle) * time.Minute)
		if err := g.cycle(context.Background()); err != nil {
			t.Fatal(err)
		}
		if cycle != 1 {
			continue
		}
		data, err := os.ReadFile(filepath.Join(inbox, "gateway.json"))
		if err != nil {
			t.Fatal(err)
		}
		var status struct {
			Repositories map[string]struct {
				LastSuccess   string `json:"last_success"`
				LastError     string `json:"last_error"`
				RateRemaining int    `json:"rate_remaining"`
			}
		}
		if err := json.Unmarshal(data, &status); err != nil {
			t.Fatal(err)
		}
		failed := status.Repositories["github:"+secondRepo]
		if bytes.Contains(data, []byte(testToken)) || failed.LastSuccess != "2026-12-01T12:00:00Z" || failed.LastError != "repository poll failed" || failed.RateRemaining != 44 {
			t.Fatal("heartbeat did not preserve the previous success and report the new failure/rate safely")
		}
		if files, err := os.ReadDir(filepath.Join(inbox, "new")); err != nil || len(files) != 0 {
			t.Fatalf("incomplete page published entries: %v (%v)", files, err)
		}
	}
}

func TestStartupRefusesLooseTokenFile(t *testing.T) {
	inbox, token, config := testConfig(t, testRepo)
	for _, mode := range []os.FileMode{0640, 0604} {
		if err := os.Chmod(token, mode); err != nil {
			t.Fatal(err)
		}
		_, err := openGateway(config, func(sourceConfig, string) source {
			t.Fatal("constructed a source with an unsafe token file")
			return nil
		}, time.Now, false)
		if err == nil || !strings.Contains(err.Error(), "chmod 600") || strings.Contains(err.Error(), testToken) {
			t.Fatal("startup must explain how to fix the token mode without exposing the token")
		}
	}
	if _, err := os.Stat(inbox); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("unsafe startup created inbox state")
	}
}

func TestPollCannotPublishCredential(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	pr := observedPR("Reflected credential: " + testToken)
	g := startGateway(t, config, func(_ context.Context, _, _ string) (Batch, error) {
		return Batch{Observations: []Observation{pr}}, nil
	}, func() time.Time { return testTime })
	if err := g.cycle(context.Background()); err != nil {
		t.Fatal("credential in source data must be reported safely without stopping the service")
	}
	if files, err := os.ReadDir(filepath.Join(inbox, "new")); err != nil || len(files) != 0 {
		t.Fatal("gateway published an entry with credential material")
	}
	data, err := os.ReadFile(filepath.Join(inbox, "gateway.json"))
	if err != nil || !bytes.Contains(data, []byte("credential material")) || bytes.Contains(data, []byte(testToken)) {
		t.Fatal("heartbeat did not report the credential refusal safely")
	}
}

func TestSchemaOneContract(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	rate := 42
	g := startGateway(t, config, func(_ context.Context, _, _ string) (Batch, error) {
		return Batch{Observations: []Observation{observedPR("Bump package")}, RateRemaining: &rate}, nil
	}, func() time.Time { return testTime })
	if err := g.cycle(context.Background()); err != nil {
		t.Fatal(err)
	}
	name, entry := takeEntry(t, inbox)
	if name != "6d0463b3d4b20aa677ba593fc849bd08cf9a75da54529ee89a963f97b4d98aac.json" {
		t.Fatalf("unexpected entry filename: %q", name)
	}
	status, err := os.ReadFile(filepath.Join(inbox, "gateway.json"))
	if err != nil {
		t.Fatal(err)
	}
	for fixture, actual := range map[string][]byte{"entry-v1.json": entry, "gateway-v1.json": status} {
		expected, err := os.ReadFile(filepath.Join("testdata", "contract", fixture))
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(actual, expected) {
			t.Errorf("output differs from %s:\n%s", fixture, actual)
		}
	}
}
