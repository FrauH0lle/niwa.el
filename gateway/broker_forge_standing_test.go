package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func standingFixtureGateway(t *testing.T, inbox string, now func() time.Time) *gateway {
	t.Helper()
	for _, dir := range []string{"tmp", "new"} {
		if err := os.MkdirAll(filepath.Join(inbox, dir), 0700); err != nil {
			t.Fatal(err)
		}
	}
	return &gateway{inbox: inbox, state: defaultStateDir(inbox), now: now, heartbeat: heartbeat{Repositories: map[string]repoStatus{}}}
}

func setStandingFixtureSource(g *gateway, name, repo string, poll fakeSource) {
	cfg := sourceConfig{Name: name, Repositories: []string{repo}}
	g.sources = []pollInstance{{cfg, namedTestSource{poll, name}}}
}

func publishStandingFixture(t *testing.T, g *gateway, repo string, ob Observation) string {
	t.Helper()
	setStandingFixtureSource(g, "github", repo, func(context.Context, string, string) (Batch, error) {
		return Batch{Observations: []Observation{ob}}, nil
	})
	if err := g.cycle(context.Background()); err != nil {
		t.Fatal(err)
	}
	name, _ := takeEntry(t, g.inbox) // The consumer has already removed new/<id>.json.
	return strings.TrimSuffix(name, ".json")
}

func TestStandingMergeRequiresCommittedGatewayEvent(t *testing.T) {
	fake := &mergeFake{author: "dependabot[bot]"}
	var days atomic.Int64
	now := func() time.Time { return forgeClock().AddDate(0, 0, int(days.Load())) }
	fixture := startMergeFixture(t, fake, now)
	owner := brokerClient(t, fixture.deviceSocket)
	mandate := map[string]any{
		"kind": "mandate", "mandateId": "weekly", "version": 2, "repository": mergeFixtureRepo,
		"format": 2, "binding": map[string]string{"name": "github", "kind": "github", "baseUrl": "https://github.com"},
		"thread": mergeFixtureThread, "operation": "merge", "expiresAt": now().Add(48 * time.Hour).Unix(),
		"base": "main", "method": "squash", "authors": []string{fake.author},
		"standing": map[string]any{"kinds": []string{"pr_opened"}, "authors": []int64{49699333}, "dailyCap": 1},
	}
	payload := fixture.prepare(t, mandate)
	deviceCall(t, owner, ownerDeviceRoute, approvalPacket("submit-sign", payload, fixture.signer, approvalProof(t, fixture.key, payload)), 200, nil)
	deviceCall(t, owner, ownerDeviceRoute, `{"action":"mandate-resume","payload":{"mandateId":"weekly","version":2}}`, 200, nil)

	inbox := fixture.inbox
	g := standingFixtureGateway(t, inbox, now)
	ob := observedPR("Dependency update")
	ob.ObjectID, ob.Thread, ob.Snapshot.HeadSHA = "42", mergeFixtureThread, mergeFixtureHead
	intent := ownerApproval{Kind: "approval", MandateID: "weekly", Version: 2, Repository: mergeFixtureRepo, Thread: mergeFixtureThread,
		Operation: "merge", Base: "main", Method: "squash", Author: fake.author, PR: 42, Head: mergeFixtureHead}
	client := brokerClient(t, fixture.forgeSocket)
	post := func(id, entryID string, want int, outcome string) {
		t.Helper()
		var grant map[string]any
		if err := json.Unmarshal(forgeGolden(t, "forge-grant"), &grant); err != nil {
			t.Fatal(err)
		}
		grant["forge"] = map[string]any{"repository": mergeFixtureRepo, "thread": mergeFixtureThread,
			"operations": []string{"merge"}, "head": mergeFixtureHead, "mandate_id": "weekly", "mandate_version": 2, "inbox_entry_id": entryID}
		grant["expires_at"] = now().Add(time.Minute)
		data, _ := json.Marshal(grant)
		writeFixture(t, grantPath(inbox, fakeNonce), data, 0640)
		intent.ExpiresAt = now().Add(time.Minute).Unix()
		typed, _ := json.Marshal(intent)
		data, _ = json.Marshal(ownerForgeRequest{Schema: 1, ID: id, Repository: mergeFixtureRepo, Thread: mergeFixtureThread, Action: "standing", Payload: string(typed)})
		r, err := http.NewRequest(http.MethodPost, "http://forge"+forgeMergeRoute, strings.NewReader(string(data)))
		if err != nil {
			t.Fatal(err)
		}
		r.Header.Set("X-Niwa-Run", fakeNonce)
		res, err := client.Do(r)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		body, err := io.ReadAll(res.Body)
		if err != nil || res.StatusCode != want || !strings.Contains(string(body), outcome) {
			t.Fatalf("standing %s: got %d %s (%v); want %d %s", id, res.StatusCode, body, err, want, outcome)
		}
	}
	const needsTap = `"type":"approval_required"`
	post("owner-session", "", 403, needsTap)
	forgedID := strings.Repeat("a", 64)
	post("unknown", forgedID, 403, needsTap)
	forgery, _ := json.Marshal(entry{Schema: 1, ID: forgedID, Source: "github", Repo: mergeFixtureRepo, PublishedAt: now(), Observation: ob})
	mail := filepath.Join(inbox, "new", forgedID+".json")
	writeFixture(t, mail, forgery, 0600)
	post("host-file", forgedID, 403, needsTap)
	if err := os.Remove(mail); err != nil {
		t.Fatal(err)
	}
	// Evidence the host could write in the legacy inbox/.gateway is not authority, before or after migration.
	legacy := legacyStateDir(inbox)
	if err := os.MkdirAll(legacy, 0700); err != nil {
		t.Fatal(err)
	}
	forgedFacts, _ := json.Marshal(publishedEvent{"", mergeFixtureRepo, ob.Thread, ob.Snapshot.HeadSHA, ob.Kinds, ob.Author.ID})
	writeFixture(t, filepath.Join(legacy, publishedEventName(forgedID)), forgedFacts, 0600)
	post("host-evidence", forgedID, 403, needsTap)
	cfgPath := filepath.Join(t.TempDir(), "config.json")
	data, _ := json.Marshal(config{Inbox: inbox, PollInterval: "1m",
		Sources: githubTestConfig(filepath.Join(filepath.Dir(cfgPath), "token"), mergeFixtureRepo)})
	writeFixture(t, cfgPath, data, 0600)
	if err := migrateState(cfgPath); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(legacy); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("migration left inbox/.gateway")
	}
	post("migrated-evidence", forgedID, 403, needsTap)
	// An inbox file published just before a failed ledger commit is not authority.
	setStandingFixtureSource(g, "github", mergeFixtureRepo, func(context.Context, string, string) (Batch, error) {
		if err := os.Mkdir(g.statePath("ledger.json"), 0700); err != nil {
			t.Fatal(err)
		}
		return Batch{Observations: []Observation{ob}}, nil
	})
	if err := g.cycle(context.Background()); err == nil {
		t.Fatal("publication ledger unexpectedly committed to a directory")
	}
	name, _ := takeEntry(t, inbox)
	post("uncommitted", strings.TrimSuffix(name, ".json"), 403, needsTap)
	if err := os.Remove(g.statePath("ledger.json")); err != nil {
		t.Fatal(err)
	}
	entryID := publishStandingFixture(t, g, mergeFixtureRepo, ob)
	if entryID+".json" != name {
		t.Fatalf("replayed event ID changed from %s to %s", name, entryID)
	}
	// Identical-looking repository, account and thread keys from another instance confer no GitHub authority.
	setStandingFixtureSource(g, "other", mergeFixtureRepo, func(context.Context, string, string) (Batch, error) {
		return Batch{Observations: []Observation{ob}}, nil
	})
	if err := g.cycle(context.Background()); err != nil {
		t.Fatal(err)
	}
	name, _ = takeEntry(t, inbox)
	post("other-instance", strings.TrimSuffix(name, ".json"), 403, needsTap)
	for _, tc := range []struct {
		name, repo string
		mismatch   func(*Observation)
	}{
		{"repository", "owner/other", func(*Observation) {}},
		{"thread", mergeFixtureRepo, func(o *Observation) { o.Thread = "github:owner/project/pull/41" }},
		{"kind", mergeFixtureRepo, func(o *Observation) { o.Kinds = []string{"pr_updated"} }},
		{"author", mergeFixtureRepo, func(o *Observation) {
			author := *o.Author
			author.ID = 42 // A matching display login does not authenticate the sender.
			o.Author = &author
		}},
		{"head", mergeFixtureRepo, func(o *Observation) { o.Snapshot.HeadSHA = strings.Repeat("a", 40) }},
	} {
		wrong := ob
		wrong.Snapshot.Title = tc.name
		tc.mismatch(&wrong)
		post(tc.name, publishStandingFixture(t, g, tc.repo, wrong), 403, needsTap)
	}
	if fake.writes.Load() != 0 {
		t.Fatal("an ineligible entry reached the merge write")
	}

	post("first", entryID, 200, `"outcome":"done"`)
	if fake.writes.Load() != 1 {
		t.Fatalf("successful standing merge writes = %d, want 1", fake.writes.Load())
	}
	fake.merged.Store(false)
	ob.Snapshot.Title = "Another dependency update"
	second := publishStandingFixture(t, g, mergeFixtureRepo, ob)
	post("day-one-cap", second, 403, needsTap)
	days.Store(1)
	post("day-two-replay", entryID, 403, needsTap)
	post("day-two-fresh", second, 200, `"outcome":"done"`)
	if fake.writes.Load() != 2 {
		t.Fatalf("standing writes after UTC rollover = %d, want 2", fake.writes.Load())
	}
}
