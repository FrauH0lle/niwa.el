package main

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"testing"
	"time"
)

// TestForgeMergeHostERT runs the real Emacs owner frame, notice and grant path.
func TestForgeMergeHostERT(t *testing.T) {
	command := os.Getenv("NIWA_E09_ERT_COMMAND")
	if command == "" {
		t.Skip("set NIWA_E09_ERT_COMMAND to run the real Emacs host tests")
	}
	fake := &mergeFake{}
	fixture := startMergeFixture(t, fake, time.Now)
	mux := http.NewServeMux()
	mux.HandleFunc("/state", func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 64))
			if err != nil {
				http.Error(w, "invalid scenario", http.StatusBadRequest)
				return
			}
			fake.merged.Store(false)
			fake.writes.Store(0)
			fake.scenario.Store(string(body))
		}
		json.NewEncoder(w).Encode(map[string]int64{"writes": fake.writes.Load()})
	})
	mux.HandleFunc("POST /sign", func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 4096))
		if err != nil {
			http.Error(w, "invalid signing payload", http.StatusBadRequest)
			return
		}
		json.NewEncoder(w).Encode(map[string]string{
			"signer": fixture.signer, "proof": approvalProof(t, fixture.key, string(body)),
		})
	})
	owner := httptest.NewServer(mux)
	defer owner.Close()
	cmd := exec.Command("sh", "-c", command)
	cmd.Dir = ".."
	cmd.Env = append(os.Environ(),
		"NIWA_E09_INBOX="+fixture.inbox,
		"NIWA_E09_FORGE_SOCKET="+fixture.forgeSocket,
		"NIWA_OWNER_DEVICE_SOCKET="+fixture.deviceSocket,
		"NIWA_E09_MANDATE="+fixture.mandate,
		"NIWA_E09_SIGNER_URL="+owner.URL,
	)
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("host ERT: %v\n%s", err, output)
	} else {
		t.Log(string(output))
	}
}
