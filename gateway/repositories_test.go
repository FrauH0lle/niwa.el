package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLegacyGatewayConfigNamesReplacement(t *testing.T) {
	path := filepath.Join(t.TempDir(), "config.json")
	writeFixture(t, path, []byte(`{"inbox":"/inbox","poll_interval":"30s","repositories":["owner/repo"],"token_file":"/token"}`), 0600)
	if _, _, err := readConfig(path); err == nil || !strings.Contains(err.Error(), `"sources": [{"name": "github"`) {
		t.Fatalf("expected the replacement example, got %v", err)
	}
}

func TestConfigRepositoryContract(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("testdata", "contract", "repositories.json"))
	if err != nil {
		t.Fatal(err)
	}
	var cases struct{ Accepted, Rejected []string }
	if err := json.Unmarshal(data, &cases); err != nil {
		t.Fatal(err)
	}
	if len(cases.Accepted) == 0 || len(cases.Rejected) == 0 {
		t.Fatal("repository contract needs accepted and rejected examples")
	}
	_, _, path := testConfig(t, cases.Accepted...)
	if _, _, err := readConfig(path); err != nil {
		t.Fatalf("valid repositories refused: %v", err)
	}
	for _, repo := range cases.Rejected {
		t.Run(repo, func(t *testing.T) {
			_, _, path := testConfig(t, repo)
			if _, _, err := readConfig(path); err == nil {
				t.Errorf("invalid repository %q accepted", repo)
			}
		})
	}
}
