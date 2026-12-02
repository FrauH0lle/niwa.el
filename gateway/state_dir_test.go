package main

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestPrivateStateStaysOutsideInbox(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	g := startGateway(t, config, func(context.Context, string, string) (Batch, error) {
		return Batch{Observations: []Observation{observedPR("Bump")}}, nil
	}, time.Now)
	if err := g.cycle(context.Background()); err != nil {
		t.Fatal(err)
	}
	names, err := os.ReadDir(inbox)
	if err != nil {
		t.Fatal(err)
	}
	var got []string
	for _, n := range names {
		got = append(got, n.Name())
	}
	if !slices.Equal(got, []string{"cur", "gateway.json", "new", "tmp"}) {
		t.Fatalf("inbox holds %v; private state belongs in state_dir", got)
	}
	for _, name := range []string{"ledger.json", "checkpoints.json"} {
		if _, err := os.Stat(filepath.Join(defaultStateDir(inbox), name)); err != nil {
			t.Fatalf("%s not in state_dir: %v", name, err)
		}
	}
	// A separate gateway user shares entries and heartbeat with the host through a group.
	entries, _ := filepath.Glob(filepath.Join(inbox, "new", "*.json"))
	for _, path := range append(entries, filepath.Join(inbox, "gateway.json")) {
		if info, err := os.Stat(path); err != nil || info.Mode().Perm() != 0640 {
			t.Fatalf("%s must be mode 0640", path)
		}
	}
}

func writeStateConfig(t *testing.T, config, state string) {
	t.Helper()
	var c map[string]any
	data, _ := os.ReadFile(config)
	if err := json.Unmarshal(data, &c); err != nil {
		t.Fatal(err)
	}
	c["state_dir"] = state
	data, _ = json.Marshal(c)
	writeFixture(t, config, data, 0600)
}

func TestStartupRefusesStateDirInsideInboxOrLegacyState(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	for _, state := range []string{inbox, filepath.Join(inbox, "state"), "relative"} {
		writeStateConfig(t, config, state)
		if _, err := openGateway(config, nil, time.Now, true); err == nil || !strings.Contains(err.Error(), "state_dir") {
			t.Fatalf("state_dir %q accepted (%v)", state, err)
		}
	}
	custom := filepath.Join(filepath.Dir(inbox), "private")
	writeStateConfig(t, config, custom)
	if _, err := openGateway(config, nil, time.Now, true); err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(custom); err != nil || info.Mode().Perm() != 0700 {
		t.Fatal("configured state_dir must be created private")
	}
	if err := os.MkdirAll(legacyStateDir(inbox), 0700); err != nil {
		t.Fatal(err)
	}
	if _, err := openGateway(config, nil, time.Now, true); err == nil || !strings.Contains(err.Error(), "-migrate-state") {
		t.Fatalf("started beside legacy inbox/.gateway state (%v)", err)
	}
}

func TestMigrateStateMovesLegacyFamilies(t *testing.T) {
	inbox, _, config := testConfig(t, testRepo)
	old, state := legacyStateDir(inbox), defaultStateDir(inbox)
	if err := os.MkdirAll(old, 0700); err != nil {
		t.Fatal(err)
	}
	kept := []string{"checkpoints.json", "event-" + strings.Repeat("b", 64) + ".json", "forge-x-merge.json",
		"ledger.json", "model-retired-a.json", "model-spend.json", "pending.json"}
	for _, name := range append(slices.Clone(kept), "broker.lock", ".write-123") {
		writeFixture(t, filepath.Join(old, name), []byte(name), 0600)
	}
	// Refuse before any write when a file exists in both places.
	if err := os.MkdirAll(state, 0700); err != nil {
		t.Fatal(err)
	}
	writeFixture(t, filepath.Join(state, "ledger.json"), []byte("new"), 0600)
	if err := migrateState(config); err == nil || !strings.Contains(err.Error(), "both") {
		t.Fatalf("migrated over existing state (%v)", err)
	}
	if data, _ := os.ReadFile(filepath.Join(old, "pending.json")); string(data) != "pending.json" {
		t.Fatal("refused migration changed legacy state")
	}
	if err := os.Remove(filepath.Join(state, "ledger.json")); err != nil {
		t.Fatal(err)
	}
	writeFixture(t, filepath.Join(old, "notes.txt"), nil, 0600)
	if err := migrateState(config); err == nil || !strings.Contains(err.Error(), "unknown file") {
		t.Fatalf("migrated an unknown file (%v)", err)
	}
	if err := os.Remove(filepath.Join(old, "notes.txt")); err != nil {
		t.Fatal(err)
	}
	if err := migrateState(config); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Lstat(old); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("legacy inbox/.gateway remains")
	}
	files, _ := os.ReadDir(state)
	var got []string
	for _, f := range files {
		got = append(got, f.Name())
		if data, _ := os.ReadFile(filepath.Join(state, f.Name())); string(data) != f.Name() {
			t.Fatalf("%s content changed", f.Name())
		}
		if info, _ := f.Info(); info.Mode().Perm() != 0600 {
			t.Fatalf("%s must stay 0600", f.Name())
		}
	}
	if !slices.Equal(got, kept) {
		t.Fatalf("state_dir holds %v, want %v", got, kept)
	}
	if err := migrateState(config); err != nil {
		t.Fatal("second migration must be a no-op")
	}
}
