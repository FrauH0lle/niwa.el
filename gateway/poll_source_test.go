package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"
)

func (fakeSource) Name() string                  { return "github" }
func (fakeSource) ValidRepository(r string) bool { return validRepository(r) }

type namedTestSource struct {
	fakeSource
	name string
}

func (s namedTestSource) Name() string { return s.name }

type managedTestSource struct {
	namedTestSource
	refreshed string
}

func (s *managedTestSource) refreshCredential(_ *gateway, tokenFile string) {
	s.refreshed = tokenFile
}

func (s *managedTestSource) pollStatus() sourceStatus {
	return sourceStatus{VersionStatus: "fake verified"}
}

func TestPollSourceRefreshesAndReportsStatus(t *testing.T) {
	_, tokenFile, config := testConfig(t, testRepo)
	fake := &managedTestSource{namedTestSource: namedTestSource{name: "github"}}
	fake.fakeSource = func(_ context.Context, _, _ string) (Batch, error) {
		if fake.refreshed != tokenFile {
			t.Fatalf("credential not refreshed before poll: %q", fake.refreshed)
		}
		return Batch{}, nil
	}
	g, err := openGateway(config, func(sourceConfig, string) source { return fake }, time.Now, false)
	if err != nil {
		t.Fatal(err)
	}
	if got := gitLabCycle(t, g).Sources[fake.name].VersionStatus; got != "fake verified" {
		t.Fatalf("missing status from source: %q", got)
	}
}

func startNamedTestSource(t *testing.T, path, name string, poll fakeSource, now time.Time) *gateway {
	t.Helper()
	configureTestGitLab(t, path, name, "https://"+name+".example.test/gitlab", false)
	g, err := openGateway(path, func(cfg sourceConfig, _ string) source { return namedTestSource{poll, cfg.Name} }, func() time.Time { return now }, false)
	if err != nil {
		t.Fatal(err)
	}
	return g
}

const siblingToken = "fake-sibling-poll-token"

func configureTestGitLab(t *testing.T, path, name, baseURL string, keepGitHub bool) {
	t.Helper()
	var c config
	if err := readState(path, &c); err != nil {
		t.Fatal(err)
	}
	token := filepath.Join(filepath.Dir(path), "sibling-token")
	writeFixture(t, token, []byte(siblingToken), 0600)
	sibling := sourceConfig{sourceIdentity: sourceIdentity{"gitlab", baseURL}, Name: name, TokenFile: token, Repositories: []string{testRepo}}
	if keepGitHub {
		c.Sources = append([]sourceConfig{sibling}, c.Sources...)
	} else {
		c.Sources = []sourceConfig{sibling}
	}
	data, err := json.Marshal(c)
	if err != nil {
		t.Fatal(err)
	}
	writeFixture(t, path, data, 0600)
}

func TestPollSourceScopesEntriesAndCheckpoints(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	ob := observedPR("Same object on both instances")
	var firstID string
	for i, step := range []struct{ name, checkpoint string }{
		{"first", ""}, {"second", ""}, {"first", "first scan"},
	} {
		g := startNamedTestSource(t, config, step.name, func(_ context.Context, repo, checkpoint string) (Batch, error) {
			if repo != testRepo || checkpoint != step.checkpoint {
				t.Fatalf("%s polled %q at %q, want %q at %q", step.name, repo, checkpoint, testRepo, step.checkpoint)
			}
			ob.Thread = step.name + ":" + repo + "/pull/31"
			return Batch{Observations: []Observation{ob}, Checkpoint: step.name + " scan"}, nil
		}, testTime.Add(time.Duration(i)*time.Minute))
		if err := g.cycle(context.Background()); err != nil {
			t.Fatal(err)
		}
		if step.checkpoint != "" {
			noGitHubEntry(t, inbox)
			continue
		}
		id, data := takeEntry(t, inbox)
		var e entry
		if err := json.Unmarshal(data, &e); err != nil || e.Source != step.name || id == firstID {
			t.Fatalf("want a distinct %s entry, got %s: %v", step.name, data, err)
		}
		firstID = id
	}
}

func TestPollSourceReplaysOnlyItsOwnBatch(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	ctx := context.Background()
	const checkpoint = "complete first scan"
	ledger := filepath.Join(defaultStateDir(inbox), "ledger.json")
	g := startNamedTestSource(t, config, "first", func(_ context.Context, _, _ string) (Batch, error) {
		if err := os.Mkdir(ledger, 0700); err != nil {
			t.Fatal(err)
		}
		ob := observedPR("Staged before interruption")
		ob.Thread = "first:" + testRepo + "/pull/31"
		return Batch{Observations: []Observation{ob}, Checkpoint: checkpoint}, nil
	}, testTime)
	if err := g.cycle(ctx); err == nil || err.Error() != "cannot commit publication ledger" {
		t.Fatalf("expected an interruption after publication, got %v", err)
	}
	id, original := takeEntry(t, inbox)
	if err := os.Remove(ledger); err != nil {
		t.Fatal(err)
	}
	foreign := startNamedTestSource(t, config, "second", func(_ context.Context, _, _ string) (Batch, error) {
		t.Fatal("polled with another instance's batch staged")
		return Batch{}, nil
	}, testTime)
	if err := foreign.cycle(ctx); err == nil || err.Error() != "invalid staged publication batch" {
		t.Fatalf("expected the foreign batch to be refused, got %v", err)
	}
	noGitHubEntry(t, inbox)
	restarted := startNamedTestSource(t, config, "first", func(_ context.Context, _, prior string) (Batch, error) {
		if prior != checkpoint {
			t.Fatalf("poll received checkpoint %q, want %q", prior, checkpoint)
		}
		return Batch{Checkpoint: prior}, nil
	}, testTime.Add(time.Minute))
	if err := restarted.cycle(ctx); err != nil {
		t.Fatal(err)
	}
	if replayID, replay := takeEntry(t, inbox); replayID != id || !bytes.Equal(replay, original) {
		t.Fatal("restart did not replay the exact staged entry")
	}
}

func TestGitHubRestartsFromPreSourceSeamState(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	configureTestGitLab(t, config, "sibling", "https://GIT.EXAMPLE.TEST:8443/gitlab/", true)
	var scannedComments atomic.Bool
	var scannedSibling bool
	g := githubGatewayWithComments(t, config, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case noGitHubCI(w, r):
		case r.URL.Path == testPulls:
			fmt.Fprint(w, "["+pullJSON("open", "Bump again", "Update dependencies.", "abc123")+"]")
		case r.URL.Path == testComments:
			scannedComments.Store(true)
			if got := r.URL.Query().Get("since"); got != "2026-12-01T12:00:00Z" {
				t.Errorf("comment scan used %q, want the replayed cutoff minus the overlap", got)
			}
			fmt.Fprint(w, "[]")
		default:
			t.Errorf("unexpected request: %s", r.URL.Path)
			http.NotFound(w, r)
		}
	}, func() time.Time { return testTime.Add(time.Minute) }, func(cfg sourceConfig, token string) source {
		if cfg.Name != "sibling" || cfg.BaseURL != "https://git.example.test:8443/gitlab" || token != siblingToken {
			t.Fatal("sibling was not configured with its own canonical URL and token")
		}
		return namedTestSource{func(_ context.Context, repo, checkpoint string) (Batch, error) {
			if repo != testRepo || checkpoint != "" {
				t.Fatal("sibling inherited the GitHub checkpoint")
			}
			scannedSibling = true
			return Batch{Checkpoint: "sibling completed"}, nil
		}, cfg.Name}
	})

	// Captured at 23adf505 after the second poll committed its ledger but could
	// not advance the checkpoint. The consumer had already claimed the entry.
	fixture := filepath.Join("testdata", "pre-source-seam")
	read := func(path string) []byte {
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		return data
	}
	var staged struct{ Checkpoint string }
	pending := read(filepath.Join(fixture, "state", "pending.json"))
	if err := json.Unmarshal(pending, &staged); err != nil {
		t.Fatal(err)
	}
	writeFixture(t, g.statePath("pending.json"), pending, 0600)
	writeFixture(t, g.statePath("checkpoints.json"), read(filepath.Join(fixture, "state", "checkpoints.json")), 0600)
	ledger := read(filepath.Join(fixture, "state", "ledger.json"))
	writeFixture(t, g.statePath("ledger.json"), ledger, 0600)
	name := "c13f61b296e6122a09adce706e49ac2b47713f384b444c7e7b68b962f9d4825b.json"
	claimed := read(filepath.Join(fixture, "cur", name))
	claimedPath := filepath.Join(inbox, "cur", name)
	writeFixture(t, claimedPath, claimed, 0600)

	runGitHubCycle(t, g)
	noGitHubEntry(t, inbox)
	if !scannedComments.Load() || !scannedSibling {
		t.Fatal("restart did not resume polling")
	}
	if !bytes.Equal(read(claimedPath), claimed) || !bytes.Equal(read(g.statePath("ledger.json")), ledger) {
		t.Fatal("restart rewrote the claimed entry or publication ledger")
	}
	var checkpoints map[string]string
	if err := json.Unmarshal(read(g.statePath("checkpoints.json")), &checkpoints); err != nil || len(checkpoints) != 2 || checkpoints[testRepo] != staged.Checkpoint ||
		checkpoints["sibling:"+testRepo] != "sibling completed" {
		t.Fatalf("restart did not commit the staged checkpoint under the original key: %v (%v)", checkpoints, err)
	}
	if _, err := os.Stat(g.statePath("pending.json")); !os.IsNotExist(err) {
		t.Fatalf("restart did not clear the staged batch: %v", err)
	}
	var status heartbeat
	if err := readState(filepath.Join(inbox, "gateway.json"), &status); err != nil {
		t.Fatal(err)
	}
	if status.Sources["sibling"].sourceIdentity != (sourceIdentity{"gitlab", "https://git.example.test:8443/gitlab"}) ||
		len(status.Repositories) != 2 || status.Repositories["github:"+testRepo].LastSuccess == nil ||
		status.Repositories["sibling:"+testRepo].LastSuccess == nil {
		t.Fatal("heartbeat did not report both instances independently")
	}
}
