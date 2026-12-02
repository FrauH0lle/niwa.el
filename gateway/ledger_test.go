package main

import (
	"context"
	"os"
	"testing"
	"time"
)

func TestCycleRefusesIncompleteLedgerBeforePolling(t *testing.T) {
	for _, data := range []string{
		`{}`, `null`, `{"objects":{}}`, `{"objects":null,"committed_through":"2026-12-01T12:00:00Z"}`,
		`{"objects":{},"committed_through":null}`, `{"objects":{},"committed_through":"2026-12-01T12:00:00Z"}`,
		`{"objects":{"invalid":{}},"committed_through":"2026-12-01T12:00:00Z"}`,
	} {
		t.Run(data, func(t *testing.T) {
			_, _, config := testConfig(t, testRepo)
			polled := false
			g := startGateway(t, config, func(_ context.Context, _, _ string) (Batch, error) {
				polled = true
				return Batch{}, nil
			}, func() time.Time { return testTime })
			path := g.statePath("ledger.json")
			writeFixture(t, path, []byte(data), 0600)
			if err := g.cycle(context.Background()); err == nil || polled {
				t.Errorf("invalid ledger did not stop polling: polled=%v, error=%v", polled, err)
			}
			if got, err := os.ReadFile(path); err != nil || string(got) != data {
				t.Fatalf("invalid ledger was not retained: %q, %v", got, err)
			}
		})
	}
}
