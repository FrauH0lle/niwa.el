package main

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const dispatchFixtureRepo = "/repos/owner/project"
const dispatchFixtureWorkflow = `on:
  workflow_dispatch:
    inputs:
      niwa_op:
        type: string
      target:
        type: string
run-name: Deploy ${{ inputs.niwa_op }}
jobs: {}
`

func dispatchFakeGitHub(w http.ResponseWriter, r *http.Request, workflow string) bool {
	switch r.Method + " " + r.URL.Path {
	case "GET " + dispatchFixtureRepo + "/installation":
		fmt.Fprint(w, `{"id":82,"app_id":456,"permissions":{"actions":"write","contents":"read","administration":"read"}}`)
	case "GET /app":
		fmt.Fprint(w, `{"id":456,"slug":"niwa"}`)
	case "POST /app/installations/82/access_tokens":
		w.WriteHeader(201)
		fmt.Fprint(w, `{"token":"fake-dispatch-secret","permissions":{"actions":"write","contents":"read","administration":"read"},"repositories":[{"full_name":"owner/project"}]}`)
	case "DELETE /installation/token":
		w.WriteHeader(204)
	case "GET " + dispatchFixtureRepo + "/rulesets":
		fmt.Fprint(w, `[]`)
	case "POST /graphql":
		fmt.Fprint(w, `{"data":{"repository":{"branchProtectionRules":{"pageInfo":{"hasNextPage":false},"nodes":[]}}}}`)
	case "GET " + dispatchFixtureRepo + "/contents/.github/workflows/deploy.yml":
		json.NewEncoder(w).Encode(map[string]string{"encoding": "base64", "type": "file", "content": base64.StdEncoding.EncodeToString([]byte(workflow))})
	default:
		return false
	}
	return true
}

type dispatchFake struct {
	mode, posts atomic.Int64
	recorded    atomic.Value
	immutable   atomic.Bool
	blocked     chan struct{}
}

func (fake *dispatchFake) handler(t *testing.T, now func() time.Time) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		switch r.Method + " " + r.URL.Path {
		case "GET " + dispatchFixtureRepo + "/releases/tags/v1":
			fmt.Fprintf(w, `{"tag_name":"v1","draft":false,"immutable":%t}`, fake.immutable.Load())
			return
		case "POST " + dispatchFixtureRepo + "/actions/workflows/deploy.yml/dispatches":
			fake.posts.Add(1)
			var req struct {
				Ref     string            `json:"ref"`
				Inputs  map[string]string `json:"inputs"`
				Details bool              `json:"return_run_details"`
			}
			if r.Header.Get("Authorization") != "Bearer fake-dispatch-secret" || json.NewDecoder(r.Body).Decode(&req) != nil ||
				req.Ref != "refs/heads/main" || !req.Details || len(req.Inputs) != 2 || req.Inputs["target"] != "test" || req.Inputs["niwa_op"] == "" {
				t.Error("dispatch was not scoped to the signed effect with the broker's marker")
			}
			fake.recorded.Store(req.Inputs["niwa_op"])
			if fake.mode.Load() == 4 {
				close(fake.blocked)
				<-r.Context().Done()
			} else if fake.mode.Load() == 0 {
				fmt.Fprint(w, `{"workflow_run_id":101}`)
			} else {
				conn, _, err := w.(http.Hijacker).Hijack()
				if err != nil {
					t.Error(err)
					return
				}
				conn.Close()
			}
			return
		case "GET " + dispatchFixtureRepo + "/actions/workflows/deploy.yml/runs":
			if r.URL.Query().Get("event") != "workflow_dispatch" || r.URL.Query().Get("actor") != "niwa[bot]" {
				t.Error("run query not scoped to dispatch actor and event")
			}
			if fake.mode.Load() == 0 {
				t.Error("a returned run ID needs no list lookup")
			}
			wanted, _ := fake.recorded.Load().(string)
			exact := wanted
			if fake.mode.Load() == 2 {
				exact = wanted + "-suffix"
			}
			created := now().UTC().Truncate(time.Second)
			stamp := created.Format(time.RFC3339)
			fmt.Fprintf(w, `{"total_count":4,"workflow_runs":[
				{"id":102,"event":"workflow_dispatch","display_title":%q,"actor":{"login":"niwa[bot]"},"created_at":%q},
				{"id":103,"event":"workflow_dispatch","display_title":%q,"actor":{"login":"someone-else[bot]"},"created_at":%q},
				{"id":104,"event":"push","display_title":%q,"actor":{"login":"niwa[bot]"},"created_at":%q},
				{"id":105,"event":"workflow_dispatch","display_title":%q,"actor":{"login":"niwa[bot]"},"created_at":%q}]}`,
				exact, stamp, wanted, stamp, wanted, stamp, wanted, created.Add(-time.Hour).Format(time.RFC3339))
			return
		}
		workflow := dispatchFixtureWorkflow
		if fake.mode.Load() == 3 {
			workflow = strings.Replace(workflow, "${{ inputs.niwa_op }}", "without marker", 1)
		}
		if !dispatchFakeGitHub(w, r, workflow) {
			t.Errorf("unexpected fake GitHub call: %s %s", r.Method, r.URL.Path)
			w.WriteHeader(400)
		}
	}
}

func TestDispatchMandateAndSignedCall(t *testing.T) {
	fake := &dispatchFake{blocked: make(chan struct{})}
	fake.mode.Store(3)
	c, inbox := forgeTestConfig(t, fake.handler(t, forgeClock))
	_, secret := forgeAppTestKey(t)
	forgeAppConfigure(t, c.Forge, inbox, secret)
	stateDir := filepath.Join(filepath.Dir(inbox), "owner")
	c.OwnerDevices = &ownerDevicesConfig{Socket: filepath.Join(filepath.Dir(inbox), "socket", "owner.sock"),
		AdminSocket: filepath.Join(stateDir, "admin.sock"), StateDir: stateDir, Build: "fixture", ViewerOrigin: "https://viewer.example"}
	b, model := startTestBroker(t, c, inbox, forgeClock)
	carrier, admin := brokerClient(t, c.OwnerDevices.Socket), brokerClient(t, c.OwnerDevices.AdminSocket)
	key, signer, fingerprint := deviceKey(t)
	code, state := deviceCode(t, admin), deviceState(t, carrier)
	deviceCall(t, carrier, "/v1/owner/device", bootstrapPacket(code, state.Host, state.Bootstrap, signer), 200, nil)
	deviceCall(t, admin, "/v1/owner/device/admin", `{"action":"activate","fingerprint":"`+fingerprint+`"}`, 200, nil)
	if err := writeJSON(stateDir, filepath.Join(stateDir, ownerAdmissionFile), ownerAdmission{"fixture", "https://viewer.example", "phone", "Safari", "pass"}); err != nil {
		t.Fatal(err)
	}
	prepare := func(p string, want int) string {
		t.Helper()
		var response struct{ Payload string }
		deviceCall(t, carrier, "/v1/owner/device", `{"action":"prepare-sign","payload":`+p+`}`, want, &response)
		return response.Payload
	}
	const thread = "github:owner/project/issues/42"
	const scope = `"workflow":"deploy.yml","ref":"main","refKind":"branch","refMode":"evolving"`
	base := `"mandateId":"dispatch","version":1,"repository":"owner/project","thread":"` + thread + `","operation":"dispatch"`
	mandate := bindTestMandate(fmt.Sprintf(`{"kind":"mandate",%s,"expiresAt":%d,"workflows":[{%s,"inputs":{"target":["test","production"]}}],"standing":{"kinds":["comment"],"authors":[123]}}`, base, forgeClock().Unix()+3600, scope))
	prepare(mandate, 409)
	fake.mode.Store(0)
	prepare(strings.Replace(mandate, `"evolving"`, `"reviewed"`, 1), 400)
	prepare(strings.Replace(mandate, `"target"`, `"NIWA_OP"`, 1), 400)
	reviewedTag := strings.Replace(mandate, scope, `"workflow":"deploy.yml","ref":"v1","refKind":"tag","refMode":"reviewed"`, 1)
	prepare(reviewedTag, 409)
	fake.immutable.Store(true)
	prepare(reviewedTag, 200)
	raw := prepare(mandate, 200)
	deviceCall(t, carrier, "/v1/owner/device", approvalPacket("submit-sign", raw, signer, approvalProof(t, key, raw)), 200, nil)
	control := func(action string) {
		t.Helper()
		deviceCall(t, carrier, "/v1/owner/device", `{"action":"mandate-`+action+`","payload":{"mandateId":"dispatch","version":1}}`, 200, nil)
	}
	control("resume")
	approval := fmt.Sprintf(`{"kind":"approval",%s,"expiresAt":%d,%s,"inputs":{"target":"test"}}`, base, forgeClock().Unix()+240, scope)
	prepare(strings.Replace(approval, `"target":"test"`, `"target":"outside"`, 1), 403)
	prepare(strings.Replace(approval, `"target":"test"`, `"target":true`, 1), 403)
	grant, err := os.ReadFile(grantPath(inbox, fakeNonce))
	if err != nil {
		t.Fatal(err)
	}
	var g map[string]any
	if json.Unmarshal(grant, &g) != nil {
		t.Fatal("invalid fixture grant")
	}
	g["forge"] = map[string]any{"repository": "owner/project", "thread": thread, "operations": []string{"dispatch"}}
	grant, _ = json.Marshal(g)
	if err := os.WriteFile(grantPath(inbox, fakeNonce), grant, 0640); err != nil {
		t.Fatal(err)
	}
	forge := brokerClient(t, c.Forge.Socket)
	packet := func(action, id, raw, proof string) string {
		return fmt.Sprintf(`{"schema":1,"operation_id":%q,"action":%q,"repository":"owner/project","thread":%q,"payload":%q,"signer":%q,"proof":%q}`, id, action, thread, raw, func() string {
			if raw == "" || action == "standing" {
				return ""
			}
			return signer
		}(), proof)
	}
	request := func(action, id, raw, proof string, want int) map[string]any {
		t.Helper()
		return dispatchTestPost(t, forge, packet(action, id, raw, proof), want)
	}
	raw = prepare(approval, 200)
	proof := approvalProof(t, key, raw)
	dispatchTestPost(t, model, packet("dispatch", "returned-id", raw, proof), 403)
	deviceCall(t, carrier, "/v1/owner/device", approvalPacket("submit-sign", raw, signer, proof), 403, nil)
	request("dispatch", "returned-id", raw, "invalid", 403)
	control("pause")
	control("resume")
	request("dispatch", "returned-id", raw, proof, 403)
	raw = prepare(approval, 200)
	fake.mode.Store(3)
	request("dispatch", "changed-workflow", raw, approvalProof(t, key, raw), 409)
	fake.mode.Store(0)
	if fake.posts.Load() != 0 {
		t.Fatal("unsigned, stale or no longer supported authority dispatched a workflow")
	}
	dispatch := func(id string) map[string]any {
		t.Helper()
		raw = prepare(approval, 200)
		proof = approvalProof(t, key, raw)
		return request("dispatch", id, raw, proof, 200)
	}
	if got := dispatch("returned-id"); got["outcome"] != "done" || got["run_id"] != float64(101) {
		t.Fatalf("returned run ID not recorded: %v", got)
	}
	request("dispatch", "returned-id", raw, proof, 200)
	request("dispatch", "replay-attempt", raw, proof, 403)
	different := prepare(strings.Replace(approval, `"target":"test"`, `"target":"production"`, 1), 200)
	request("dispatch", "returned-id", different, approvalProof(t, key, different), 409)
	fake.mode.Store(1)
	if got := dispatch("marker"); got["outcome"] != "done" || got["run_id"] != float64(102) {
		t.Fatalf("lost response not reconciled by exact marker: %v", got)
	}
	fake.mode.Store(2)
	if got := dispatch("unknown"); got["outcome"] != "outcome_unknown" || fmt.Sprint(got["candidate_runs"]) != "[102]" {
		t.Fatalf("near miss or unrelated runs counted as evidence: %v", got)
	}
	request("dispatch", "unknown", raw, proof, 200)
	raw = prepare(approval, 200)
	request("dispatch", "blocked", raw, approvalProof(t, key, raw), 409)
	b.close()
	b, _ = startTestBroker(t, c, inbox, forgeClock)
	forge = brokerClient(t, c.Forge.Socket)
	fake.mode.Store(1)
	if got := request("reconcile", "unknown", "", "", 200); got["outcome"] != "done" || got["run_id"] != float64(102) {
		t.Fatalf("later evidence did not resolve hold after restart: %v", got)
	}
	fake.mode.Store(2)
	dispatch("to-close")
	if got := request("close", "to-close", "", "", 200); got["outcome"] != "closed" {
		t.Fatalf("close did not retain an explicit non-retry outcome: %v", got)
	}
	request("dispatch", "to-close", raw, proof, 200)
	if fake.posts.Load() != 4 {
		t.Fatalf("dispatch resent: %d writes for four approved actions", fake.posts.Load())
	}
	b.close()
	event := Observation{ObjectKind: "comment", ObjectID: "42", Thread: thread, Kinds: []string{"comment"}, Author: &Author{ID: 123}}
	eventID := publishStandingFixture(t, standingFixtureGateway(t, inbox, forgeClock), "owner/project", event)
	g["forge"] = map[string]any{"repository": "owner/project", "thread": thread, "operations": []string{"dispatch"},
		"mandate_id": "dispatch", "mandate_version": 1, "inbox_entry_id": eventID}
	grant, _ = json.Marshal(g)
	writeFixture(t, grantPath(inbox, fakeNonce), grant, 0640)
	fake.mode.Store(4)
	crash := startForgeCrashChild(t, c, inbox)
	deadline := time.Now().Add(5 * time.Second)
	for {
		conn, err := net.DialTimeout("unix", c.OwnerDevices.Socket, 100*time.Millisecond)
		if err == nil {
			conn.Close()
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("owner socket did not become ready")
		}
		time.Sleep(10 * time.Millisecond)
	}
	standingPacket := func(id string) string { return packet("standing", id, approval, "") }
	body := standingPacket("crash")
	disconnected := make(chan error, 1)
	go func() {
		req, _ := http.NewRequest(http.MethodPost, "http://forge/v1/forge/dispatch", strings.NewReader(body))
		req.Header.Set("X-Niwa-Run", fakeNonce)
		res, err := forge.Do(req)
		if res != nil {
			res.Body.Close()
		}
		disconnected <- err
	}()
	select {
	case <-fake.blocked:
	case err := <-disconnected:
		t.Fatal("dispatch returned before the crash window:", err)
	case <-time.After(5 * time.Second):
		t.Fatal("dispatch did not reach the crash window")
	}
	crash()
	if err := <-disconnected; err == nil {
		t.Fatal("dispatch returned despite killing the broker")
	}
	fake.mode.Store(1)
	startTestBroker(t, c, inbox, forgeClock)
	receipt, err := os.ReadFile(filepath.Join(filepath.Dir(inbox), "forge-receipts", forgeDigest("owner/project\ncrash")+".json"))
	var restored forgeReceipt
	if err != nil || json.Unmarshal(receipt, &restored) != nil || restored.Outcome != "outcome_unknown" {
		t.Fatalf("interrupted write receipt not restored: %s (%v)", receipt, err)
	}
	if got := request("reconcile", "crash", "", "", 200); got["outcome"] != "done" || got["run_id"] != float64(102) || fake.posts.Load() != 5 {
		t.Fatalf("crash recovery failed or resent: %v, %d writes", got, fake.posts.Load())
	}
	if got := dispatchTestPost(t, forge, standingPacket("crash-replay"), 403); got["error"].(map[string]any)["type"] != approvalRequired || fake.posts.Load() != 5 {
		t.Fatalf("standing trigger survived its consumption: %v, %d writes", got, fake.posts.Load())
	}
}

func dispatchTestPost(t *testing.T, client *http.Client, body string, want int) map[string]any {
	t.Helper()
	req, err := http.NewRequest(http.MethodPost, "http://forge/v1/forge/dispatch", strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("X-Niwa-Run", fakeNonce)
	res, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	data, err := io.ReadAll(res.Body)
	var got map[string]any
	if err != nil || res.StatusCode != want || json.Unmarshal(data, &got) != nil {
		t.Fatalf("dispatch: HTTP %d %s, %v; want %d", res.StatusCode, data, err, want)
	}
	return got
}
