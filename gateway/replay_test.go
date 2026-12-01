package main

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestReplayRefusesInvalidBatchWithoutWritingOrRemovingIt(t *testing.T) {
	for name, corrupt := range map[string]func(*pendingBatch, *ledger){
		"empty":               func(p *pendingBatch, l *ledger) { p.Changes = p.Changes[:0] },
		"null":                func(p *pendingBatch, l *ledger) { p.Changes = nil },
		"missing checkpoint":  func(p *pendingBatch, l *ledger) { p.Checkpoint = nil },
		"wrong envelope repo": func(p *pendingBatch, l *ledger) { p.Repo = "owner/other" },
		"destination":         func(p *pendingBatch, l *ledger) { p.Changes[1].Entry.ID = "not-derived" },
		"duplicate key":       func(p *pendingBatch, l *ledger) { p.Changes[1] = p.Changes[0] },
		"foreign repository identity": func(p *pendingBatch, l *ledger) {
			p.Repo = "owner/other"
			for i := range p.Changes {
				p.Changes[i].Entry.Repo = p.Repo
			}
		},
		"mixed times": func(p *pendingBatch, l *ledger) {
			p.Changes[1].Entry.PublishedAt = p.Changes[0].Entry.PublishedAt.Add(time.Nanosecond)
		},
		"ledger mismatch at equal time": func(p *pendingBatch, l *ledger) {
			l.CommittedThrough = p.Changes[0].Entry.PublishedAt
			l.Objects[p.Changes[0].Key] = p.Changes[0].Version
		},
		"older than ledger": func(p *pendingBatch, l *ledger) {
			l.CommittedThrough = p.Changes[0].Entry.PublishedAt.Add(time.Nanosecond)
			for _, change := range p.Changes {
				l.Objects[change.Key] = change.Version
			}
		},
		"skipped counter": func(p *pendingBatch, l *ledger) {
			c := &p.Changes[1]
			c.Version.Counter++
			c.Entry.ID = c.Version.id(c.Key)
		},
	} {
		t.Run(name, func(t *testing.T) {
			inbox, _, config := testConfig(t, testRepo)
			polled := false
			g := startGateway(t, config, func(_ context.Context, _, _ string) (Batch, error) {
				polled = true
				return Batch{}, nil
			}, func() time.Time { return testTime })
			first, second := observedPR("First"), observedPR("Second")
			second.ObjectID = "32"
			l := ledger{Objects: make(map[string]objectVersion)}
			p, err := g.prepare("github", testRepo, Batch{Observations: []Observation{first, second}}, &l)
			if err != nil || len(p) != 2 {
				t.Fatalf("could not prepare test batch: %v", err)
			}
			checkpoint := "valid scan"
			pending := pendingBatch{testRepo, &checkpoint, p}
			corrupt(&pending, &l)
			original := map[string][]byte{}
			for name, value := range map[string]any{"pending.json": pending, "ledger.json": l} {
				data, err := json.Marshal(value)
				if err != nil {
					t.Fatal(err)
				}
				original[name] = data
				writeFixture(t, g.statePath(name), data, 0600)
			}
			if err := g.cycle(context.Background()); err == nil || polled {
				t.Errorf("invalid staged state did not stop polling: polled=%v, error=%v", polled, err)
			}
			if files, err := os.ReadDir(filepath.Join(inbox, "new")); err != nil || len(files) != 0 {
				t.Errorf("invalid batch touched inbox: %v (%v)", files, err)
			}
			if _, err := os.Stat(g.statePath("checkpoints.json")); !os.IsNotExist(err) {
				t.Errorf("invalid batch touched checkpoints: %v", err)
			}
			for name, want := range original {
				if got, err := os.ReadFile(g.statePath(name)); err != nil || !bytes.Equal(got, want) {
					t.Errorf("invalid batch changed %s: %v", name, err)
				}
			}
		})
	}
}

func TestReplayClearsCommittedBatchWithoutRepublishing(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	checkpoint := "valid scan"
	g := startGateway(t, config, func(_ context.Context, _, got string) (Batch, error) {
		if got != checkpoint {
			t.Fatalf("replay checkpoint = %q; want %q", got, checkpoint)
		}
		return Batch{Checkpoint: got}, nil
	}, func() time.Time { return testTime })
	l := ledger{Objects: make(map[string]objectVersion)}
	p, err := g.prepare("github", testRepo, Batch{Observations: []Observation{observedPR("Committed")}}, &l)
	if err != nil {
		t.Fatal(err)
	}
	path := g.statePath("pending.json")
	pending := pendingBatch{testRepo, &checkpoint, p}
	if err := writeJSON(g.statePath(""), path, pending); err != nil {
		t.Fatal(err)
	}
	if err := g.cycle(context.Background()); err != nil {
		t.Fatal(err)
	}
	takeEntry(t, inbox)
	if err := writeJSON(g.statePath(""), path, pending); err != nil {
		t.Fatal(err)
	}
	if err := g.cycle(context.Background()); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("already committed batch was not cleared: %v", err)
	}
	if files, err := os.ReadDir(filepath.Join(inbox, "new")); err != nil || len(files) != 0 {
		t.Fatalf("already committed batch touched inbox: %v (%v)", files, err)
	}
}
