package main

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestEntryLimitsContract(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("testdata", "contract", "entry-limits-v1.json"))
	if err != nil {
		t.Fatal(err)
	}
	var limits struct {
		EntryBytes        int `json:"entry_bytes"`
		ListItems         int `json:"list_items"`
		SnapshotTextBytes int `json:"snapshot_text_bytes"`
	}
	if err := json.Unmarshal(data, &limits); err != nil {
		t.Fatal(err)
	}
	if limits.EntryBytes != maxEntryBytes || limits.ListItems != maxEntryItems || limits.SnapshotTextBytes != maxSnapshotText {
		t.Fatalf("shared limits differ from gateway limits: %+v", limits)
	}
}

func TestOversizedMetadataRejectsPublicationBeforeStaging(t *testing.T) {
	for name, oversize := range map[string]func(*Observation){
		"provenance bytes": func(o *Observation) { o.Author.Login = strings.Repeat("a", 513*1024) },
		"mentions count":   func(o *Observation) { o.Mentions = make([]string, 129) },
		"checks count":     func(o *Observation) { o.Context.PendingChecks = make([]string, 129) },
		"checks bytes":     func(o *Observation) { o.Context.PendingChecks = []string{strings.Repeat("<", 90*1024)} },
	} {
		t.Run(name, func(t *testing.T) {
			inbox, _, config := testConfig(t, testRepo)
			pr := observedPR("")
			pr.Snapshot = Snapshot{}
			oversize(&pr)
			g := startGateway(t, config, func(_ context.Context, _, _ string) (Batch, error) {
				return Batch{Observations: []Observation{pr}, Checkpoint: "rejected"}, nil
			}, func() time.Time { return testTime })
			if err := g.cycle(context.Background()); err != nil {
				t.Fatal(err)
			}
			if files, err := os.ReadDir(filepath.Join(inbox, "new")); err != nil || len(files) != 0 {
				t.Errorf("oversized metadata reached the inbox: %v (%v)", files, err)
			}
			for _, name := range []string{"pending.json", "ledger.json", "checkpoints.json"} {
				if _, err := os.Stat(g.statePath(name)); !os.IsNotExist(err) {
					t.Errorf("rejected observation touched %s: %v", name, err)
				}
			}
			if !strings.Contains(g.heartbeat.Repositories["github:"+testRepo].LastError, "limit") {
				t.Fatal("heartbeat did not explain the size refusal")
			}
		})
	}
}
