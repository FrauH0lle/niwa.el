package main

import (
	"crypto/ecdsa"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const (
	mergeFixtureRepo   = "owner/project"
	mergeFixtureThread = "github:owner/project/pull/42"
	mergeFixtureHead   = "0123456789abcdef0123456789abcdef01234567"
)

type mergeFake struct {
	author   string
	writes   atomic.Int64
	scenario atomic.Value
	merged   atomic.Bool
}

func (f *mergeFake) serve(t *testing.T, w http.ResponseWriter, r *http.Request) {
	const repoPath = "/repos/" + mergeFixtureRepo
	const pullPath = repoPath + "/pulls/42"
	permissions := appPermissions("merge")
	scenario, _ := f.scenario.Load().(string)
	switch r.Method + " " + r.URL.Path {
	case "GET " + repoPath + "/installation":
		json.NewEncoder(w).Encode(map[string]any{"id": 82, "app_id": 456, "permissions": permissions})
	case "POST /app/installations/82/access_tokens":
		w.WriteHeader(201)
		json.NewEncoder(w).Encode(map[string]any{"token": "test-merge-app-token", "permissions": permissions,
			"repositories": []any{map[string]string{"full_name": mergeFixtureRepo}}})
	case "GET " + repoPath + "/rulesets":
		fmt.Fprint(w, `[]`)
	case "POST /graphql":
		var body struct{ Query string }
		if json.NewDecoder(r.Body).Decode(&body) != nil || !strings.HasPrefix(body.Query, "query(") || strings.Contains(body.Query, "mutation") {
			t.Error("only the read-only App protection check may reach GraphQL")
		}
		fmt.Fprint(w, `{"data":{"repository":{"branchProtectionRules":{"pageInfo":{"hasNextPage":false},"nodes":[]}}}}`)
	case "DELETE /installation/token":
		w.WriteHeader(204)
	case "GET " + pullPath:
		if scenario == "unknown" && f.writes.Load() != 0 {
			w.WriteHeader(503)
			return
		}
		base, author, head, state := "main", "octocat", mergeFixtureHead, "open"
		if f.author != "" {
			author = f.author
		}
		merged := f.merged.Load() || scenario == "observed" || scenario == "observed_retarget"
		if scenario == "move" {
			head = strings.Repeat("a", 40)
		}
		if scenario == "author" {
			author = "someone-else"
		}
		if scenario == "base" || scenario == "observed_retarget" || scenario == "retarget" && merged {
			base = "release"
		}
		if merged {
			state = "closed"
		}
		fmt.Fprintf(w, `{"number":42,"state":%q,"merged":%t,"user":{"login":%q},"head":{"sha":%q},"base":{"ref":%q,"repo":{"full_name":%q}}}`,
			state, merged, author, head, base, mergeFixtureRepo)
	case "PUT " + pullPath + "/merge":
		f.writes.Add(1)
		var body map[string]string
		if r.Header.Get("Authorization") != "Bearer test-merge-app-token" || json.NewDecoder(r.Body).Decode(&body) != nil ||
			len(body) != 2 || body["sha"] != mergeFixtureHead || body["merge_method"] != "squash" {
			t.Error("merge did not use the installation token and exact signed head and method")
		}
		switch scenario {
		case "review":
			w.WriteHeader(405)
			fmt.Fprint(w, `{"message":"At least 1 approving review is required"}`)
		case "not_done":
			w.WriteHeader(405)
			fmt.Fprint(w, `{"message":"Required checks have not passed"}`)
		default:
			f.merged.Store(true)
			fmt.Fprint(w, `{"merged":true}`)
		}
	default:
		t.Errorf("unexpected fake GitHub request: %s %s", r.Method, r.URL.Path)
		w.WriteHeader(500)
	}
}

type mergeFixture struct {
	inbox, forgeSocket, deviceSocket, mandate, signer string
	key                                               *ecdsa.PrivateKey
}

func startMergeFixture(t *testing.T, fake *mergeFake, now func() time.Time) mergeFixture {
	t.Helper()
	_, secret := forgeAppTestKey(t)
	c, inbox := forgeTestConfig(t, func(w http.ResponseWriter, r *http.Request) { fake.serve(t, w, r) })
	forgeAppConfigure(t, c.Forge, inbox, secret)
	root := filepath.Dir(inbox)
	stateDir := filepath.Join(root, "owner-private")
	c.OwnerDevices = &ownerDevicesConfig{Socket: filepath.Join(root, "socket", "owner.sock"), AdminSocket: filepath.Join(stateDir, "admin.sock"),
		StateDir: stateDir, Build: "e09-fixture", ViewerOrigin: "https://viewer.example"}
	b, _ := startTestBroker(t, c, inbox, now)
	if err := writeJSON(stateDir, filepath.Join(stateDir, ownerAdmissionFile), ownerAdmission{c.OwnerDevices.Build, c.OwnerDevices.ViewerOrigin, "phone", "Safari", "pass"}); err != nil {
		t.Fatal(err)
	}
	carrier, admin := brokerClient(t, c.OwnerDevices.Socket), brokerClient(t, c.OwnerDevices.AdminSocket)
	key, signer, fingerprint := deviceKey(t)
	code := deviceCode(t, admin)
	state := deviceState(t, carrier)
	deviceCall(t, carrier, ownerDeviceRoute, bootstrapPacket(code, state.Host, state.Bootstrap, signer), 200, nil)
	deviceCall(t, admin, ownerDeviceAdmin, `{"action":"activate","fingerprint":"`+fingerprint+`"}`, 200, nil)
	b.close()
	startTestBroker(t, c, inbox, now)
	mandate := ownerApproval{Kind: "mandate", MandateID: "weekly", Version: 1, Repository: mergeFixtureRepo, Thread: mergeFixtureThread,
		Format: json.RawMessage(`2`), Binding: json.RawMessage(`{"name":"github","kind":"github","baseUrl":"https://github.com"}`),
		Operation: "merge", ExpiresAt: now().Add(time.Hour).Unix(), Base: "main", Method: "squash", Authors: []string{"octocat"}}
	fixture := mergeFixture{inbox: inbox, forgeSocket: c.Forge.Socket, deviceSocket: c.OwnerDevices.Socket, signer: signer, key: key}
	fixture.mandate = fixture.prepare(t, mandate)
	deviceCall(t, carrier, ownerDeviceRoute, approvalPacket("submit-sign", fixture.mandate, signer, approvalProof(t, key, fixture.mandate)), 200, nil)
	deviceCall(t, carrier, ownerDeviceRoute, `{"action":"mandate-resume","payload":{"mandateId":"weekly","version":1}}`, 200, nil)
	return fixture
}

func (f mergeFixture) prepare(t *testing.T, p any) string {
	t.Helper()
	data, err := json.Marshal(p)
	if err != nil {
		t.Fatal(err)
	}
	var result struct{ Payload string }
	deviceCall(t, brokerClient(t, f.deviceSocket), ownerDeviceRoute, approvalPacket("prepare-sign", json.RawMessage(data), "", ""), 200, &result)
	return result.Payload
}

// Closing an unknown merge reads once: a merge that landed on a retargeted base becomes an incident hold.
func TestForgeMergeCloseKeepsRetargetIncident(t *testing.T) {
	for _, tc := range []struct{ after, want string }{{"observed_retarget", "incident"}, {"unknown", "closed"}} {
		t.Run(tc.after, func(t *testing.T) {
			fake := &mergeFake{}
			fake.scenario.Store("unknown")
			fixture := startMergeFixture(t, fake, forgeClock)
			client := brokerClient(t, fixture.forgeSocket)
			grant := strings.NewReplacer(`"pr_update"`, `"merge"`, "/issue/12", "/pull/42", `"niwa/a/assignment/issue-12"`, `""`).Replace(string(forgeGolden(t, "forge-grant")))
			post := func(request ownerForgeRequest) forgeReceipt {
				t.Helper()
				data, _ := json.Marshal(request)
				r, _ := http.NewRequest(http.MethodPost, "http://forge/v1/forge/merge", strings.NewReader(string(data)))
				r.Header.Set("X-Niwa-Run", fakeNonce)
				res, err := client.Do(r)
				if err != nil {
					t.Fatal(err)
				}
				defer res.Body.Close()
				var receipt forgeReceipt
				if res.StatusCode != 200 || json.NewDecoder(res.Body).Decode(&receipt) != nil {
					t.Fatalf("merge status = %d", res.StatusCode)
				}
				return receipt
			}
			if err := os.WriteFile(grantPath(fixture.inbox, fakeNonce), []byte(grant), 0640); err != nil {
				t.Fatal(err)
			}
			approval := ownerApproval{Kind: "approval", MandateID: "weekly", Version: 1, Repository: mergeFixtureRepo, Thread: mergeFixtureThread,
				Operation: "merge", ExpiresAt: forgeClock().Add(time.Minute).Unix(), Base: "main", Method: "squash", Author: "octocat", PR: 42, Head: mergeFixtureHead}
			req := ownerForgeRequest{Schema: 1, ID: "fixture-close", Repository: mergeFixtureRepo, Thread: mergeFixtureThread}
			req.Payload = fixture.prepare(t, approval)
			req.Signer, req.Proof = fixture.signer, approvalProof(t, fixture.key, req.Payload)
			if got := post(req); got.Outcome != "outcome_unknown" {
				t.Fatalf("first outcome %+v", got)
			}
			fake.scenario.Store(tc.after)
			if err := os.WriteFile(grantPath(fixture.inbox, fakeNonce), []byte(strings.ReplaceAll(grant, mergeFixtureHead, "")), 0640); err != nil {
				t.Fatal(err)
			}
			if got := post(ownerForgeRequest{Schema: 1, ID: req.ID, Repository: req.Repository, Thread: req.Thread, Action: "close"}); got.Outcome != tc.want {
				t.Fatalf("close = %+v, want %s", got, tc.want)
			}
			if got := fake.writes.Load(); got != 1 {
				t.Fatalf("merge writes = %d, want 1", got)
			}
		})
	}
}

func TestForgeMergeRejectsMalformedRequests(t *testing.T) {
	c, inbox := forgeTestConfig(t, func(http.ResponseWriter, *http.Request) {
		t.Error("malformed request reached GitHub")
	})
	startTestBroker(t, c, inbox, forgeClock)
	res, err := brokerClient(t, c.Forge.Socket).Post("http://forge/v1/forge/merge", "application/json", strings.NewReader(`{}`))
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	if res.StatusCode != 400 {
		t.Fatalf("merge status = %d, want 400", res.StatusCode)
	}
}

func TestForgeMergeUsesSignedHeadAndReconcilesEvidence(t *testing.T) {
	for _, tc := range []struct {
		scenario, outcome string
		status            int
		writes            int64
	}{
		{"happy", "done", 200, 1},
		{"move", "", 409, 0},
		{"author", "", 403, 0},
		{"base", "incident", 200, 0},
		{"retarget", "incident", 200, 1},
		{"observed_retarget", "incident", 200, 0},
		{"observed", "observed", 200, 0},
		{"review", "waiting_review", 200, 1},
		{"not_done", "not_done", 200, 1},
		{"unknown", "outcome_unknown", 200, 1},
	} {
		t.Run(tc.scenario, func(t *testing.T) {
			fake := &mergeFake{}
			fake.scenario.Store(tc.scenario)
			fixture := startMergeFixture(t, fake, forgeClock)
			client := brokerClient(t, fixture.forgeSocket)
			grant := strings.NewReplacer(`"pr_update"`, `"merge"`, "/issue/12", "/pull/42", `"niwa/a/assignment/issue-12"`, `""`).Replace(string(forgeGolden(t, "forge-grant")))
			writeGrant := func(body string) {
				t.Helper()
				if err := os.WriteFile(grantPath(fixture.inbox, fakeNonce), []byte(body), 0640); err != nil {
					t.Fatal(err)
				}
			}
			writeGrant(grant)
			post := func(request ownerForgeRequest, want int) forgeReceipt {
				t.Helper()
				data, _ := json.Marshal(request)
				r, err := http.NewRequest(http.MethodPost, "http://forge/v1/forge/merge", strings.NewReader(string(data)))
				if err != nil {
					t.Fatal(err)
				}
				r.Header.Set("X-Niwa-Run", fakeNonce)
				res, err := client.Do(r)
				if err != nil {
					t.Fatal(err)
				}
				defer res.Body.Close()
				var receipt forgeReceipt
				if res.StatusCode != want {
					body, _ := io.ReadAll(res.Body)
					t.Fatalf("merge status = %d, want %d: %s", res.StatusCode, want, body)
				}
				if want == 200 && json.NewDecoder(res.Body).Decode(&receipt) != nil {
					t.Fatal("missing typed receipt")
				}
				return receipt
			}
			approval := ownerApproval{Kind: "approval", MandateID: "weekly", Version: 1, Repository: mergeFixtureRepo, Thread: mergeFixtureThread,
				Operation: "merge", ExpiresAt: forgeClock().Add(time.Minute).Unix(), Base: "main", Method: "squash", Author: "octocat", PR: 42, Head: mergeFixtureHead}
			req := ownerForgeRequest{Schema: 1, ID: "fixture-merge", Repository: mergeFixtureRepo, Thread: mergeFixtureThread}
			post(req, 403)
			req.Payload = fixture.prepare(t, approval)
			if fake.writes.Load() != 0 {
				t.Fatal("opening signing review wrote to GitHub")
			}
			req.Signer, req.Proof = fixture.signer, approvalProof(t, fixture.key, req.Payload)
			receipt := post(req, tc.status)
			if receipt.Outcome != tc.outcome || tc.outcome == "incident" && receipt.ActualBase != "release" {
				t.Fatalf("merge receipt = %+v, want %s", receipt, tc.outcome)
			}
			post(req, 403)
			if tc.outcome == "outcome_unknown" || tc.outcome == "incident" {
				held := req
				held.ID = "fixture-held"
				held.Payload = fixture.prepare(t, approval)
				held.Proof = approvalProof(t, fixture.key, held.Payload)
				post(held, 409)
				recover := ownerForgeRequest{Schema: 1, ID: req.ID, Repository: req.Repository, Thread: req.Thread, Action: "close"}
				writeGrant(strings.ReplaceAll(grant, mergeFixtureHead, ""))
				if tc.outcome == "outcome_unknown" {
					fake.scenario.Store("happy")
					recover.Action = "reconcile"
					if got := post(recover, 200); got.Outcome != "done" {
						t.Fatalf("read-only reconciliation = %+v", got)
					}
				} else if got := post(recover, 200); got.Outcome != "incident" {
					t.Fatalf("close must preserve the incident: %+v", got)
				}
			}
			if got := fake.writes.Load(); got != tc.writes {
				t.Fatalf("merge writes = %d, want %d", got, tc.writes)
			}
		})
	}
}
