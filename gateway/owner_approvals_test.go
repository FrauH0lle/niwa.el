package main

import (
	"crypto/ecdsa"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func approvalProof(t *testing.T, key *ecdsa.PrivateKey, payload string) string {
	t.Helper()
	digest := sha256.Sum256([]byte("niwa-owner-approval-v1\n" + payload))
	r, s, err := ecdsa.Sign(rand.Reader, key, digest[:])
	if err != nil {
		t.Fatal(err)
	}
	sig := make([]byte, 64)
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	return base64.RawURLEncoding.EncodeToString(sig)
}

func approvalPacket(action string, payload any, signer, proof string) string {
	b, _ := json.Marshal(map[string]any{"action": action, "payload": payload, "signer": signer, "proof": proof})
	return string(b)
}

func TestOwnerApprovalCarrier(t *testing.T) {
	c, inbox := deviceFixture(t)
	var clock atomic.Int64
	clock.Store(1800000000)
	now := func() time.Time { return time.Unix(clock.Load(), 0) }
	b, _ := startTestBroker(t, c, inbox, now)
	carrier, admin := brokerClient(t, c.OwnerDevices.Socket), brokerClient(t, c.OwnerDevices.AdminSocket)
	post := func(body string, status int, out any) {
		t.Helper()
		deviceCall(t, carrier, "/v1/owner/device", body, status, out)
	}
	key, signer, fingerprint := deviceKey(t)
	code := deviceCode(t, admin)
	state := deviceState(t, carrier)
	post(bootstrapPacket(code, state.Host, state.Bootstrap, signer), 200, nil)
	deviceCall(t, admin, "/v1/owner/device/admin", `{"action":"activate","fingerprint":"`+fingerprint+`"}`, 200, nil)
	mandate := `{"kind":"mandate","mandateId":"weekly","version":1,"repository":"octo/project","thread":"deps","operation":"merge","expiresAt":1800003600,"base":"main","method":"squash","authors":["octocat"]}`
	approval := `{"kind":"approval","mandateId":"weekly","version":1,"repository":"octo/project","thread":"deps","operation":"merge","expiresAt":1800000060,"base":"main","method":"squash","author":"octocat","pr":17,"head":"0123456789abcdef0123456789abcdef01234567"}`
	prepare := func(value string, status int) string {
		t.Helper()
		var result struct{ Payload string }
		post(approvalPacket("prepare-sign", json.RawMessage(value), "", ""), status, &result)
		return result.Payload
	}
	submit := func(value string, status int) {
		t.Helper()
		post(approvalPacket("submit-sign", value, signer, approvalProof(t, key, value)), status, nil)
	}
	prepare(approval, 403)
	prepare(strings.Replace(mandate, `"authors"`, `"html"`, 1), 400)
	submit(prepare(mandate, 200), 200)
	valid := prepare(approval, 200)
	post(approvalPacket("submit-sign", strings.Replace(valid, "01234567", "deadbeef", 1), signer, approvalProof(t, key, valid)), 403, nil)
	submit(strings.Replace(valid, state.Host, strings.Repeat("A", 43), 1), 403)
	submit(valid, 200)
	submit(valid, 403)
	prepare(strings.Replace(approval, `"octo/project"`, `"octo/other"`, 1), 403)
	prepare(strings.Replace(approval, `"octocat"`, `"other"`, 1), 403)
	expired := prepare(approval, 200)
	clock.Add(60)
	submit(expired, 403)
	approval = strings.Replace(approval, "1800000060", "1800000300", 1)
	superseded := prepare(approval, 200)
	submit(prepare(strings.Replace(mandate, `"version":1`, `"version":2`, 1), 200), 200)
	submit(superseded, 403)
	b.close()
	startTestBroker(t, c, inbox, now)
	prepare(mandate, 403)
	prepare(approval, 403)
	fresh := prepare(strings.Replace(approval, `"version":1`, `"version":2`, 1), 200)
	otherPriv, otherKey, otherFP := deviceKey(t)
	post(devicePacket("request", otherKey, "", "", ""), 200, nil)
	challenge := deviceState(t, carrier).Pending[0].Challenge
	post(devicePacket("add", otherKey, signer, challenge, deviceSign(t, key, "add", state.Host, challenge, otherKey)), 200, nil)
	deviceCall(t, admin, "/v1/owner/device/admin", `{"action":"remove","fingerprint":"`+otherFP+`"}`, 200, nil)
	post(approvalPacket("submit-sign", fresh, otherKey, approvalProof(t, otherPriv, fresh)), 403, nil)
	submit(fresh, 200)

	dispatch := `{"kind":"mandate","mandateId":"ops","version":1,"repository":"octo/project","thread":"ops","operation":"dispatch","expiresAt":1800000300,"workflow":"run.yml","ref":"releases/stable","refKind":"tag","inputs":{"dryRun":true,"port":17,"label":"<b>literal</b>"}}`
	submit(prepare(dispatch, 200), 200)
	run := strings.Replace(dispatch, `"kind":"mandate"`, `"kind":"approval"`, 1)
	prepare(strings.Replace(run, `"port":17`, `"port":"17"`, 1), 403)
	submit(prepare(run, 200), 200)
}

func TestViewerOwnerApprovalGolden(t *testing.T) {
	data, err := os.ReadFile("testdata/owner-approval-viewer.json")
	if err != nil {
		t.Fatal(err)
	}
	var vectors []struct{ Payload, Signer, Proof string }
	if err := json.Unmarshal(data, &vectors); err != nil || len(vectors) != 2 {
		t.Fatalf("expected two signed viewer payloads, got %d: %v", len(vectors), err)
	}
	for _, vector := range vectors {
		p, ok := parseOwnerApproval([]byte(vector.Payload))
		canonical, err := json.Marshal(p)
		if !ok || err != nil || string(canonical) != vector.Payload || !verifyOwnerApproval(vector.Signer, vector.Payload, vector.Proof) ||
			verifyOwnerApproval(vector.Signer, strings.Replace(vector.Payload, "octo/project", "octo/other", 1), vector.Proof) {
			t.Fatal("Go did not accept the real viewer signature and refuse altered bytes")
		}
	}
}
