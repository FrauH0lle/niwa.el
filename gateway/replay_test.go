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
	for name, corrupt := range map[string]func([]publication, *ledger) []publication{
		"empty":         func(p []publication, l *ledger) []publication { return p[:0] },
		"null":          func(p []publication, l *ledger) []publication { return nil },
		"destination":   func(p []publication, l *ledger) []publication { p[1].Entry.ID = "not-derived"; return p },
		"duplicate key": func(p []publication, l *ledger) []publication { p[1] = p[0]; return p },
		"foreign repository identity": func(p []publication, l *ledger) []publication {
			for i := range p {
				p[i].Entry.Repo = "owner/other"
			}
			return p
		},
		"mixed times": func(p []publication, l *ledger) []publication {
			p[1].Entry.PublishedAt = p[0].Entry.PublishedAt.Add(time.Nanosecond)
			return p
		},
		"ledger mismatch at equal time": func(p []publication, l *ledger) []publication {
			l.CommittedThrough = p[0].Entry.PublishedAt
			l.Objects[p[0].Key] = p[0].Version
			return p
		},
		"older than ledger": func(p []publication, l *ledger) []publication {
			l.CommittedThrough = p[0].Entry.PublishedAt.Add(time.Nanosecond)
			for _, change := range p {
				l.Objects[change.Key] = change.Version
			}
			return p
		},
		"skipped counter": func(p []publication, l *ledger) []publication {
			p[1].Version.Counter++
			p[1].Entry.ID = digest([]any{p[1].Key, p[1].Version.Counter, p[1].Version.Hash})
			return p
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
			p, err := g.prepare(testRepo, Batch{Observations: []Observation{first, second}}, &l)
			if err != nil || len(p) != 2 {
				t.Fatalf("could not prepare test batch: %v", err)
			}
			p = corrupt(p, &l)
			original := map[string][]byte{}
			for name, value := range map[string]any{"pending.json": p, "ledger.json": l} {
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
	g := startGateway(t, config, func(_ context.Context, _, _ string) (Batch, error) {
		return Batch{}, nil
	}, func() time.Time { return testTime })
	l := ledger{Objects: make(map[string]objectVersion)}
	p, err := g.prepare(testRepo, Batch{Observations: []Observation{observedPR("Committed")}}, &l)
	if err != nil {
		t.Fatal(err)
	}
	path := g.statePath("pending.json")
	if err := writeJSON(g.statePath(""), path, p); err != nil {
		t.Fatal(err)
	}
	if err := g.cycle(context.Background()); err != nil {
		t.Fatal(err)
	}
	takeEntry(t, inbox)
	if err := writeJSON(g.statePath(""), path, p); err != nil {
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
