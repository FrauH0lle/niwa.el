package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// TestSignedAssignmentERTFixture serves the production broker and signs the
// exact payload the Emacs test received, standing in only for the browser key.
func TestSignedAssignmentERTFixture(t *testing.T) {
	if os.Getenv("NIWA_TEST_SIGNED_ASSIGNMENT_FIXTURE") != "1" {
		t.Skip("driven by signed-assignment ERT")
	}
	c, inbox := forgeTestConfig(t, func(w http.ResponseWriter, _ *http.Request) {
		t.Error("signed-assignment checks must not contact the forge or model")
		w.WriteHeader(http.StatusBadRequest)
	})
	root := filepath.Dir(inbox)
	stateDir := filepath.Join(root, "owner")
	c.OwnerDevices = &ownerDevicesConfig{Socket: filepath.Join(root, "socket", "owner.sock"),
		AdminSocket: filepath.Join(stateDir, "admin.sock"), StateDir: stateDir,
		Build: "e07-fixture", ViewerOrigin: "https://viewer.example"}
	configPath, token := filepath.Join(root, "config.json"), filepath.Join(root, "scan-key")
	if err := os.WriteFile(token, []byte("fake-scan-token"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := writeJSON(root, configPath, config{Inbox: inbox, TokenFile: token,
		Repositories: []string{"owner/project"}, PollInterval: "30s", Broker: &c}); err != nil {
		t.Fatal(err)
	}
	g, err := openGateway(configPath, nil, time.Now, true)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(g.broker.close)
	carrier, admin := brokerClient(t, c.OwnerDevices.Socket), brokerClient(t, c.OwnerDevices.AdminSocket)
	key, signer, fingerprint := deviceKey(t)
	code, state := deviceCode(t, admin), deviceState(t, carrier)
	deviceCall(t, carrier, "/v1/owner/device", bootstrapPacket(code, state.Host, state.Bootstrap, signer), 200, nil)
	deviceCall(t, admin, "/v1/owner/device/admin", `{"action":"activate","fingerprint":"`+fingerprint+`"}`, 200, nil)
	if err := g.cycle(context.Background()); err != nil {
		t.Fatal(err)
	}
	admission := filepath.Join(stateDir, ownerAdmissionFile)
	emit := func(v any) {
		line, err := json.Marshal(v)
		if err != nil {
			t.Fatal(err)
		}
		fmt.Printf("fixture %s\n", line)
	}
	emit(map[string]string{"socket": c.OwnerDevices.Socket, "inbox": inbox, "signer": signer, "admission": admission})
	input := bufio.NewScanner(os.Stdin)
	for input.Scan() {
		emit(approvalProof(t, key, input.Text()))
	}
	if err := input.Err(); err != nil {
		t.Fatal(err)
	}
}
