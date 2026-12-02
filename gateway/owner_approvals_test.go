package main

import (
	"crypto/ecdsa"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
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
	proposal, op := forgeTestOperation(t)
	var writes atomic.Int64
	c, inbox := forgeTestConfig(t, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/graphql":
			forgeTestHistory(w, nil, nil)
		case r.URL.Path != "/repos/owner/project/pulls/42":
			t.Errorf("unexpected forge destination: %s", r.URL.Path)
		case r.Method == http.MethodPatch:
			writes.Add(1)
		case r.Method == http.MethodGet && writes.Load() == 0:
			forgeTestPR(w, op.Previous, op.Head, op.Branch)
		case r.Method == http.MethodGet:
			forgeTestPR(w, op.Approved, op.Head, op.Branch)
		default:
			t.Errorf("unexpected forge method: %s", r.Method)
		}
	})
	root := filepath.Dir(inbox)
	stateDir := filepath.Join(root, "owner-private")
	c.OwnerDevices = &ownerDevicesConfig{Socket: filepath.Join(root, "socket", "owner.sock"), AdminSocket: filepath.Join(stateDir, "admin.sock"),
		StateDir: stateDir, Build: "e07-fixture", ViewerOrigin: "https://viewer.example"}
	var clock atomic.Int64
	clock.Store(forgeClock().Unix())
	now := func() time.Time { return time.Unix(clock.Load(), 0) }
	withoutForge := c
	withoutForge.Forge = nil
	b, _ := startTestBroker(t, withoutForge, inbox, now)
	carrier, admin := brokerClient(t, c.OwnerDevices.Socket), brokerClient(t, c.OwnerDevices.AdminSocket)
	post := func(body string, status int, out any) {
		t.Helper()
		deviceCall(t, carrier, "/v1/owner/device", body, status, out)
	}
	support := func(status int) {
		t.Helper()
		post(`{"action":"mandate-support"}`, status, nil)
	}
	admission := filepath.Join(stateDir, ownerAdmissionFile)
	setAdmission := func(build, origin, result string) {
		t.Helper()
		if err := writeJSON(stateDir, admission, ownerAdmission{build, origin, "phone", "Safari", result}); err != nil {
			t.Fatal(err)
		}
	}
	setAdmission(c.OwnerDevices.Build, c.OwnerDevices.ViewerOrigin, "pass")
	key, signer, fingerprint := deviceKey(t)
	code := deviceCode(t, admin)
	state := deviceState(t, carrier)
	post(bootstrapPacket(code, state.Host, state.Bootstrap, signer), 200, nil)
	support(403)
	deviceCall(t, admin, "/v1/owner/device/admin", `{"action":"activate","fingerprint":"`+fingerprint+`"}`, 200, nil)
	support(403)
	b.close()
	b, _ = startTestBroker(t, c, inbox, now)
	support(200)
	post(`{"action":"mandate-support","payload":{ }}`, 200, nil)
	post(`{"action":"mandate-support","payload":{"build":"override"}}`, 400, nil)
	legacy := `{"kind":"mandate","mandateId":"weekly","version":1,"repository":"octo/project","thread":"github:octo/project/pull/17","operation":"merge","expiresAt":1796122800,"base":"main","method":"squash","authors":["octocat"]}`
	mandate := bindTestMandate(legacy)
	approval := `{"kind":"approval","mandateId":"weekly","version":1,"repository":"octo/project","thread":"github:octo/project/pull/17","operation":"merge","expiresAt":1796119260,"base":"main","method":"squash","author":"octocat","pr":17,"head":"0123456789abcdef0123456789abcdef01234567"}`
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
	control := func(action, target string, status int, out any) {
		t.Helper()
		post(approvalPacket("mandate-"+action, json.RawMessage(target), "", ""), status, out)
	}
	const first = `{"mandateId":"weekly","version":1}`
	const second = `{"mandateId":"weekly","version":2}`
	legacySigned := strings.Replace(legacy, `"kind":"mandate"`,
		`"kind":"mandate","host":"`+state.Host+`","build":"e07-fixture","viewerOrigin":"https://viewer.example"`, 1)
	legacyPath := (&ownerDevices{path: filepath.Join(stateDir, ownerRegistryFile)}).mandatePath("weekly")
	legacyBytes := func(raw string) {
		t.Helper()
		if err := writeJSON(stateDir, legacyPath, storedMandate{Payload: raw, Signer: signer, Proof: approvalProof(t, key, raw)}); err != nil {
			t.Fatal(err)
		}
	}
	legacyBytes(strings.Replace(legacySigned, `"thread":"github:`, `"thread":"other:`, 1))
	control("status", first, 503, nil)
	legacyBytes(strings.Replace(legacySigned, `"repository":`, `"instance":"other","repository":`, 1))
	control("status", first, 503, nil)
	legacyBytes(legacySigned)
	var old struct{ Payload string }
	control("status", first, 200, &old)
	if old.Payload != legacySigned {
		t.Fatal("legacy mandate bytes changed")
	}
	prepare(approval, 200)
	if err := os.Remove(legacyPath); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(admission); err != nil {
		t.Fatal(err)
	}
	prepare(mandate, 403)
	setAdmission("other-build", c.OwnerDevices.ViewerOrigin, "pass")
	support(403)
	setAdmission(c.OwnerDevices.Build, "https://other.example", "pass")
	support(403)
	setAdmission(c.OwnerDevices.Build, c.OwnerDevices.ViewerOrigin, "pass")
	prepare(legacy, 400)
	t.Run("prepare rejects duplicate binding key", func(t *testing.T) {
		deviceCall(t, carrier, "/v1/owner/device", approvalPacket("prepare-sign", json.RawMessage(
			strings.Replace(mandate, `"baseUrl":`, `"baseUrl":"https://other.example","baseUrl":`, 1)), "", ""), 400, nil)
	})
	prepare(strings.Replace(mandate, "https://github.com", "https://other.example", 1), 400)
	prepare(approval, 403)
	prepare(strings.Replace(mandate, `"authors"`, `"html"`, 1), 400)
	prepared := prepare(mandate, 200)
	setAdmission(c.OwnerDevices.Build, c.OwnerDevices.ViewerOrigin, "fail")
	submit(prepared, 403)
	setAdmission(c.OwnerDevices.Build, c.OwnerDevices.ViewerOrigin, "pass")
	submit(prepared, 403)
	prepared = prepare(mandate, 200)
	submit(prepared, 200)
	var signed struct{ Payload string }
	control("status", first, 403, nil)
	prepare(approval, 403)
	control("resume", first, 200, nil)
	control("status", first, 200, &signed)
	if signed.Payload != prepared || !strings.Contains(prepared, `"build":"e07-fixture","viewerOrigin":"https://viewer.example"`) {
		t.Fatal("status did not verify the exact deployment-bound signed bytes")
	}
	beforePause := prepare(approval, 200)
	setAdmission(c.OwnerDevices.Build, c.OwnerDevices.ViewerOrigin, "fail")
	control("pause", first, 200, nil)
	control("resume", first, 403, nil)
	setAdmission(c.OwnerDevices.Build, c.OwnerDevices.ViewerOrigin, "pass")
	control("status", first, 403, nil)
	prepare(approval, 403)
	control("resume", first, 200, nil)
	submit(beforePause, 403)
	valid := prepare(approval, 200)
	post(approvalPacket("submit-sign", strings.Replace(valid, "01234567", "deadbeef", 1), signer, approvalProof(t, key, valid)), 403, nil)
	submit(strings.Replace(valid, state.Host, strings.Repeat("A", 43), 1), 403)
	submit(valid, 200)
	submit(valid, 403)
	prepare(strings.Replace(approval, `"octo/project"`, `"octo/other"`, 1), 400)
	prepare(strings.ReplaceAll(approval, "octo/project", "octo/other"), 403)
	prepare(strings.Replace(approval, `"octocat"`, `"other"`, 1), 403)
	expired := prepare(approval, 200)
	clock.Add(60)
	submit(expired, 403)
	approval = strings.Replace(approval, "1796119260", "1796119500", 1)
	superseded := prepare(approval, 200)
	submit(prepare(strings.Replace(mandate, `"version":1`, `"version":2`, 1), 200), 200)
	submit(superseded, 403)
	control("status", first, 403, nil)
	control("pause", second, 200, nil)
	b.close()
	b, _ = startTestBroker(t, c, inbox, now)
	control("status", second, 403, nil)
	control("resume", second, 200, nil)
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

	ops := bindTestMandate(`{"kind":"mandate","mandateId":"ops","version":1,"repository":"octo/project","thread":"ops","operation":"merge","expiresAt":1796119500,"base":"main","method":"squash","authors":["octocat"]}`)
	submit(prepare(ops, 200), 200)
	control("resume", `{"mandateId":"ops","version":1}`, 200, nil)
	forge := brokerClient(t, c.Forge.Socket)
	assertNoSignedWrite := func() {
		t.Helper()
		for _, kind := range []string{"merge", "dispatch"} {
			body := strings.Replace(string(proposal), `"pr_update"`, `"`+kind+`"`, 1)
			if status, _ := forgeTestPost(t, forge, fakeNonce, []byte(body)); status != 400 {
				t.Errorf("unexpected %s response: %d", kind, status)
			}
		}
	}
	assertNoSignedWrite()
	control("pause", second, 200, nil)
	assertNoSignedWrite()
	if writes.Load() != 0 {
		t.Fatal("unimplemented signed operation wrote to the forge")
	}
	if status, data := forgeTestPost(t, forge, fakeNonce, proposal); status != 200 || writes.Load() != 1 {
		t.Fatalf("existing proposal permission failed: %d %s", status, data)
	}
	control("revoke", second, 200, nil)
	b.close()
	c.OwnerDevices.Build = "next-build"
	setAdmission(c.OwnerDevices.Build, c.OwnerDevices.ViewerOrigin, "pass")
	b, _ = startTestBroker(t, c, inbox, now)
	support(200)
	control("status", `{"mandateId":"ops","version":1}`, 403, nil)
	b.close()
	c.OwnerDevices.Build = "e07-fixture"
	setAdmission(c.OwnerDevices.Build, c.OwnerDevices.ViewerOrigin, "pass")
	startTestBroker(t, c, inbox, now)
	control("resume", second, 403, nil)
	control("status", second, 403, nil)
	prepare(strings.Replace(mandate, `"version":1`, `"version":2`, 1), 403)
	clock.Store(1796119500)
	control("status", `{"mandateId":"ops","version":1}`, 403, nil)
	deviceCall(t, admin, "/v1/owner/device/admin", `{"action":"remove","fingerprint":"`+fingerprint+`"}`, 200, nil)
	support(403)
}

func bindTestMandate(raw string) string {
	return strings.TrimSuffix(raw, "}") + `,"format":2,"binding":{"name":"github","kind":"github","baseUrl":"https://github.com"}}`
}

func TestOwnerApprovalRejectsAmbiguousFields(t *testing.T) {
	mandate := bindTestMandate(`{"kind":"mandate","mandateId":"weekly","version":2,"repository":"octo/project","thread":"deps","operation":"dispatch","expiresAt":1893456000,"workflows":[{"workflow":"run.yml","ref":"main","refKind":"branch","refMode":"evolving","inputs":{"dryRun":true}}],"standing":{"kinds":["pr_opened"],"authors":[42],"dailyCap":7}}`)
	if _, ok := parseOwnerApproval([]byte(mandate)); !ok {
		t.Fatal("control mandate was rejected")
	}
	for _, tc := range []struct{ name, from, to string }{
		{"duplicate field", `"binding":`, `"binding":{"name":"other"},"binding":`},
		{"case-folded format", `"format":`, `"Format":`},
		{"case-folded binding", `"binding":`, `"Binding":`},
		{"duplicate binding field", `"baseUrl":`, `"baseUrl":"https://other.example","baseUrl":`},
		{"escaped duplicate binding field", `"baseUrl":`, `"base\u0055rl":"https://other.example","baseUrl":`},
		{"case-folded binding field", `"baseUrl":`, `"BaseUrl":`},
		{"duplicate workflow field", `"ref":`, `"ref":"other","ref":`},
		{"case-folded workflow field", `"refKind":`, `"refkind":`},
		{"duplicate input", `"dryRun":`, `"dryRun":false,"dryRun":`},
		{"duplicate standing field", `"dailyCap":`, `"dailyCap":1,"dailyCap":`},
		{"case-folded standing field", `"dailyCap":`, `"DailyCap":`},
		{"trailing object", `"https://github.com"}}`, `"https://github.com"}} {}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if data := strings.Replace(mandate, tc.from, tc.to, 1); data == mandate {
				t.Fatal("test did not change the control mandate")
			} else if _, ok := parseOwnerApproval([]byte(data)); ok {
				t.Fatal("accepted ambiguous signed payload")
			}
		})
	}
}

func TestViewerOwnerApprovalGolden(t *testing.T) {
	data, err := os.ReadFile("testdata/owner-approval-viewer.json")
	if err != nil {
		t.Fatal(err)
	}
	var vectors []struct{ Payload, Signer, Proof string }
	if err := json.Unmarshal(data, &vectors); err != nil {
		t.Fatal(err)
	}
	for i, want := range []struct{ name, kind, format string }{
		{"approval", "approval", ""}, {"legacy mandate", "mandate", ""}, {"bound mandate", "mandate", "2"},
		{"GitLab mandate", "mandate", "2"},
	} {
		t.Run(want.name, func(t *testing.T) {
			if i >= len(vectors) {
				t.Fatal("missing signed viewer vector")
			}
			vector := vectors[i]
			p, ok := parseOwnerApproval([]byte(vector.Payload))
			canonical, err := json.Marshal(p)
			if !ok || err != nil || string(canonical) != vector.Payload || p.Kind != want.kind || string(p.Format) != want.format ||
				!verifyOwnerApproval(vector.Signer, vector.Payload, vector.Proof) {
				t.Fatal("Go did not accept the expected real viewer signature over the original bytes")
			}
			altered := strings.Replace(vector.Payload, "octo/project", "octo/other", 1)
			if want.format == "2" {
				altered = strings.Replace(vector.Payload, "https://github.com", "https://other.example", 1)
			}
			if instance, _, _ := p.forgeBinding(); instance != "" {
				altered = strings.Replace(vector.Payload, "lab.example.test", "other.example.test", 1)
			}
			if verifyOwnerApproval(vector.Signer, altered, vector.Proof) {
				t.Fatal("signature verified over altered bytes")
			}
		})
	}
}
