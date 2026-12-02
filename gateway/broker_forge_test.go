package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const fakeForgePAT = "private-fake-agent-pat"

func forgeClock() time.Time { return time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC) }

func forgeGolden(t *testing.T, name string) []byte {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("testdata", "contract", name+"-v1.json"))
	if err != nil {
		t.Fatal(err)
	}
	return data
}

func forgeTestConfig(t *testing.T, fake http.HandlerFunc) (brokerConfig, string) {
	t.Helper()
	c, inbox := brokerFixture(t, fake)
	root := filepath.Dir(inbox)
	dir := filepath.Join(root, "forge")
	c.Forge = &forgeConfig{Socket: filepath.Join(dir, "forge.sock"), PATFile: filepath.Join(root, "forge-pat"),
		TestUpstream: c.TestUpstream, Repositories: map[string]forgeRepository{
			"owner/project": {Fork: "agent/project", AgentID: 123, Base: "main", Branches: []string{"niwa/a/*/*"}, Operations: []string{forgeKind}},
		}}
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(c.Forge.PATFile, []byte(fakeForgePAT), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(grantPath(inbox, fakeNonce), forgeGolden(t, "forge-grant"), 0640); err != nil {
		t.Fatal(err)
	}
	return c, inbox
}

func forgeTestPost(t *testing.T, client *http.Client, nonce string, body []byte) (int, []byte) {
	t.Helper()
	r, err := http.NewRequest(http.MethodPost, "http://forge"+forgeRoute, bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	if nonce != "" {
		r.Header.Set("X-Niwa-Run", nonce)
	}
	r.Header.Set("Authorization", "Bearer ignored-caller-key")
	response, err := client.Do(r)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	data, err := io.ReadAll(response.Body)
	if err != nil || bytes.Contains(data, []byte(fakeForgePAT)) {
		t.Fatal("could not read a credential-free forge response")
	}
	return response.StatusCode, data
}

func forgeTestPR(w http.ResponseWriter, text forgeText, head, branch string) {
	json.NewEncoder(w).Encode(map[string]any{
		"title": text.Title, "body": text.Body, "number": 42, "state": "open", "user": map[string]any{"id": 123},
		"head": map[string]any{"sha": head, "ref": branch, "repo": map[string]any{"full_name": "agent/project"}},
		"base": map[string]any{"ref": "main", "repo": map[string]any{"full_name": "owner/project"}},
	})
}

func forgeTestOperation(t *testing.T) ([]byte, forgeOperation) {
	t.Helper()
	data := forgeGolden(t, "forge-operation")
	var o forgeOperation
	if err := json.Unmarshal(data, &o); err != nil || !o.valid() {
		t.Fatal("invalid golden operation", err)
	}
	return data, o
}

// forgeTestHistory answers the PR text history query with edit and rename nodes, oldest first.
func forgeTestHistory(w http.ResponseWriter, edits, renames []map[string]any) {
	json.NewEncoder(w).Encode(map[string]any{"data": map[string]any{"repository": map[string]any{"pullRequest": map[string]any{
		"userContentEdits": map[string]any{"nodes": append([]map[string]any{}, edits...)},
		"timelineItems":    map[string]any{"nodes": append([]map[string]any{}, renames...)}}}}})
}

func TestForgeSocketAuthorizationLedgerAndReceipt(t *testing.T) {
	body, op := forgeTestOperation(t)
	var gets, patches atomic.Int64
	c, inbox := forgeTestConfig(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost && r.URL.Path == "/graphql" {
			forgeTestHistory(w, nil, nil)
			return
		}
		if r.URL.RequestURI() != "/repos/owner/project/pulls/42" || r.Header.Get("Authorization") != "Bearer "+fakeForgePAT || r.Header.Get("X-Niwa-Run") != "" {
			t.Error("forge did not build a fresh scoped upstream request")
		}
		switch r.Method {
		case http.MethodGet:
			gets.Add(1)
			text := op.Previous
			if patches.Load() != 0 {
				text = op.Approved
			}
			forgeTestPR(w, text, op.Head, op.Branch)
		case http.MethodPatch:
			patches.Add(1)
			var payload brokerObject
			if err := readBoundedJSON(r.Body, 1024, &payload); err != nil || len(payload) != 2 || payload.text("title") != op.Approved.Title || payload.text("body") != *op.Approved.Body {
				t.Error("PATCH did not send exactly the approved title and body")
			}
			fmt.Fprint(w, fakeForgePAT) // Never pass through provider content.
		default:
			t.Error("unexpected upstream method")
		}
	})
	putGrant(t, inbox, "model-nonce", "model-run", 200, forgeClock().Add(time.Hour))
	b, model := startTestBroker(t, c, inbox, forgeClock)
	forge := brokerClient(t, c.Forge.Socket)
	for _, tc := range []struct {
		client *http.Client
		nonce  string
		body   []byte
	}{
		{model, fakeNonce, body},
		{forge, "", body},
		{forge, "model-nonce", body},
		{forge, fakeNonce, bytes.ReplaceAll(body, []byte("01234567"), []byte("fedcba98"))},
	} {
		if status, _ := forgeTestPost(t, tc.client, tc.nonce, tc.body); status != 403 {
			t.Errorf("unexpected authorization status: %d", status)
		}
	}
	grant := forgeGolden(t, "forge-grant")
	for _, tc := range []struct{ old, new string }{
		{`"2026-12-01T10:05:00Z"`, `"2026-12-01T10:00:00Z"`}, // expired
		{`"2026-12-01T10:05:00Z"`, `"2026-12-01T10:06:00Z"`}, // too long
		{`"routes": ["forge"]`, `"routes": ["forge", "model"]`},
		{`"routes": ["forge"]`, `"model": null, "routes": ["forge"]`},
		{`"routes": ["forge"]`, `"limit": null, "routes": ["forge"]`},
	} {
		if err := os.WriteFile(grantPath(inbox, "bad-grant"), bytes.ReplaceAll(grant, []byte(tc.old), []byte(tc.new)), 0640); err != nil {
			t.Fatal(err)
		}
		if status, _ := forgeTestPost(t, forge, "bad-grant", body); status != 403 {
			t.Errorf("invalid grant status: %d", status)
		}
	}
	for _, tc := range []struct{ old, new string }{
		{"owner/project", "unlisted/project"},
		{"niwa/a/assignment/issue-12", "niwa/disallowed"},
	} {
		if err := os.WriteFile(grantPath(inbox, "outside-policy"), bytes.ReplaceAll(grant, []byte(tc.old), []byte(tc.new)), 0640); err != nil {
			t.Fatal(err)
		}
		modified := bytes.ReplaceAll(body, []byte(tc.old), []byte(tc.new))
		if status, _ := forgeTestPost(t, forge, "outside-policy", modified); status != 403 {
			t.Errorf("static policy status: %d", status)
		}
	}
	if gets.Load()+patches.Load() != 0 {
		t.Fatal("refused operations reached GitHub")
	}
	var want forgeReceipt
	if err := json.Unmarshal(forgeGolden(t, "forge-receipt"), &want); err != nil {
		t.Fatal(err)
	}
	// Close after settling and delete the receipt: replay must recover it from the ledger alone.
	for i := 0; i < 2; i++ {
		status, data := forgeTestPost(t, forge, fakeNonce, body)
		var got forgeReceipt
		if status != 200 || json.Unmarshal(data, &got) != nil || !reflect.DeepEqual(got, want) {
			t.Fatalf("expected golden receipt, got HTTP %d: %s", status, data)
		}
		file := filepath.Join(b.forge.receipts, op.receiptName())
		published, err := os.ReadFile(file)
		if err != nil || bytes.Contains(published, []byte(fakeForgePAT)) || json.Unmarshal(published, &got) != nil || !reflect.DeepEqual(got, want) {
			t.Fatal("receipt file differs from golden", err)
		}
		if i == 0 {
			b.close()
			if err := os.Remove(file); err != nil {
				t.Fatal(err)
			}
			b, _ = startTestBroker(t, c, inbox, forgeClock)
			forge = brokerClient(t, c.Forge.Socket)
		}
	}
	modified := bytes.ReplaceAll(body, []byte("Approved title"), []byte("Different title"))
	if status, data := forgeTestPost(t, forge, fakeNonce, modified); status != 409 || !bytes.Contains(data, []byte("operation_conflict")) {
		t.Fatalf("changed payload status %d: %s", status, data)
	}
	// GETs: the pre-read, the check just before the PATCH, and the read-back.
	if gets.Load() != 3 || patches.Load() != 1 {
		t.Fatalf("upstream requests: GET %d PATCH %d", gets.Load(), patches.Load())
	}
}

func TestForgeHeartbeatAndStartupRefusals(t *testing.T) {
	c, inbox := forgeTestConfig(t, func(http.ResponseWriter, *http.Request) { t.Error("startup reached GitHub") })
	configPath := filepath.Join(filepath.Dir(inbox), "config.json")
	secret := filepath.Join(filepath.Dir(inbox), "poll-key")
	if err := os.WriteFile(secret, []byte("poll-fixture-key"), 0600); err != nil {
		t.Fatal(err)
	}
	makeConfig := func(c brokerConfig) {
		t.Helper()
		if err := writeJSON(filepath.Dir(configPath), configPath, config{Inbox: inbox, PollInterval: "1m", Sources: githubTestConfig(secret, "owner/project"), Broker: &c}); err != nil {
			t.Fatal(err)
		}
	}
	makeConfig(c)
	g, err := openGateway(configPath, nil, forgeClock, true)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(g.broker.close)
	if err := g.cycle(context.Background()); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(filepath.Join(inbox, "gateway.json"))
	var hb heartbeat
	if err != nil || bytes.Contains(data, []byte(fakeForgePAT)) || json.Unmarshal(data, &hb) != nil || hb.Broker == nil {
		t.Fatal("could not read a credential-free broker heartbeat", err)
	}
	route := hb.Broker.Routes["forge"]
	if hb.Broker.Socket != c.Socket || hb.Broker.ForgeSocket != c.Forge.Socket || !route.Up || !route.KeyConfigured || route.AppConfigured == nil || *route.AppConfigured {
		t.Fatal("forge route state not advertised as expected")
	}
	g.broker.close()
	assertRefusal := func(c brokerConfig, testMode bool, message string) {
		t.Helper()
		makeConfig(c)
		g, err := openGateway(configPath, nil, forgeClock, testMode)
		if err == nil {
			g.broker.close()
			t.Fatal("unexpectedly started forge")
		}
		if !strings.Contains(err.Error(), message) || strings.Contains(err.Error(), fakeForgePAT) {
			t.Fatal("unexpected startup refusal")
		}
	}
	production := c
	production.TestUpstream = ""
	assertRefusal(production, false, "forge test_upstream requires -test-mode")
	sameDir := c
	policy := *c.Forge
	sameDir.Forge = &policy
	policy.Socket = filepath.Join(filepath.Dir(c.Socket), "forge.sock")
	assertRefusal(sameDir, true, "separate from the model socket")
	if err := os.Chmod(c.Forge.PATFile, 0640); err != nil {
		t.Fatal(err)
	}
	assertRefusal(c, true, "mode 0600 or stricter")
}

type forgeTestTransport func(*http.Request) (*http.Response, error)

func (f forgeTestTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestForgeProductionPRUpdateReadsBeforeAndAfterPatch(t *testing.T) {
	body, op := forgeTestOperation(t)
	c, inbox := forgeTestConfig(t, func(w http.ResponseWriter, r *http.Request) {
		t.Errorf("production PR update used the test override: %s %s", r.Method, r.URL.Path)
	})
	c.TestUpstream, c.Forge.TestUpstream = "", ""
	b, err := openBroker(c, inbox, defaultStateDir(inbox), false, forgeClock)
	if err != nil {
		t.Fatal(err)
	}
	defer b.close()
	var calls atomic.Int64
	// The pre-read, history, the check before the PATCH, the PATCH, history again, and the read-back.
	steps := []string{"GET /repos/owner/project/pulls/42", "POST /graphql", "GET /repos/owner/project/pulls/42",
		"PATCH /repos/owner/project/pulls/42", "POST /graphql", "GET /repos/owner/project/pulls/42"}
	b.forge.client.Transport = forgeTestTransport(func(r *http.Request) (*http.Response, error) {
		step := calls.Add(1)
		if step > int64(len(steps)) || r.Method+" "+strings.TrimPrefix(r.URL.String(), "https://api.github.com") != steps[step-1] {
			t.Errorf("step %d sent %s %s", step, r.Method, r.URL)
			return httptest.NewRecorder().Result(), nil
		}
		w := httptest.NewRecorder()
		switch step {
		case 1, 3:
			forgeTestPR(w, op.Previous, op.Head, op.Branch)
		case 2, 5:
			forgeTestHistory(w, nil, nil)
		case 6:
			forgeTestPR(w, op.Approved, op.Head, op.Branch)
		}
		return w.Result(), nil
	})
	status, data := forgeTestPost(t, brokerClient(t, c.Forge.Socket), fakeNonce, body)
	if status != 200 || !bytes.Contains(data, []byte(`"outcome":"done"`)) || calls.Load() != 6 {
		t.Fatalf("expected before/PATCH/after and done, got HTTP %d: %s", status, data)
	}
}

func TestForgeRefusesChangedPRAndRevokedGrantBeforePatch(t *testing.T) {
	for _, change := range []string{"title", "head", "grant"} {
		t.Run(change, func(t *testing.T) {
			body, op := forgeTestOperation(t)
			var grantFile string
			c, inbox := forgeTestConfig(t, func(w http.ResponseWriter, r *http.Request) {
				if r.Method != http.MethodGet {
					t.Error("PATCH reached GitHub after approval lost its basis")
					return
				}
				text, head := op.Previous, op.Head
				switch change {
				case "title":
					text.Title = "Unapproved edit before preflight"
				case "head":
					head = strings.Repeat("a", 40)
				case "grant":
					if err := os.Remove(grantFile); err != nil {
						t.Error(err)
					}
				}
				forgeTestPR(w, text, head, op.Branch)
			})
			grantFile = grantPath(inbox, fakeNonce)
			startTestBroker(t, c, inbox, forgeClock)
			status, data := forgeTestPost(t, brokerClient(t, c.Forge.Socket), fakeNonce, body)
			if change == "grant" {
				if status != 403 {
					t.Fatalf("expected revocation refusal, got %d: %s", status, data)
				}
			} else if status != 200 || !bytes.Contains(data, []byte(forgeUnknown)) {
				t.Fatalf("expected outcome unknown, got %d: %s", status, data)
			}
		})
	}
}

func TestForgeHoldsThreadWhenPRChangesAfterPatch(t *testing.T) {
	body, op := forgeTestOperation(t)
	var patches atomic.Int64
	c, inbox := forgeTestConfig(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPatch {
			patches.Add(1)
			return
		}
		if r.Method == http.MethodPost {
			forgeTestHistory(w, nil, nil)
			return
		}
		text := op.Previous
		if patches.Load() != 0 {
			text.Title = "Intervening edit"
		}
		forgeTestPR(w, text, op.Head, op.Branch)
	})
	startTestBroker(t, c, inbox, forgeClock)
	client := brokerClient(t, c.Forge.Socket)
	for i := 0; i < 2; i++ {
		status, data := forgeTestPost(t, client, fakeNonce, body)
		var receipt forgeReceipt
		if status != 200 || json.Unmarshal(data, &receipt) != nil || receipt.Outcome != forgeUnknown {
			t.Fatalf("expected an unknown receipt, got HTTP %d: %s", status, data)
		}
	}
	op.ID += "-next"
	next, _ := json.Marshal(op)
	status, data := forgeTestPost(t, client, fakeNonce, next)
	if status != 409 || !bytes.Contains(data, []byte("thread_held")) || patches.Load() != 1 {
		t.Fatalf("expected thread hold after one PATCH, got HTTP %d: %s", status, data)
	}
}

func TestForgeCrashChild(t *testing.T) {
	path := os.Getenv("NIWA_TEST_FORGE_CRASH_CONFIG")
	if path == "" {
		return
	}
	if _, err := openGateway(path, nil, forgeClock, true); err != nil {
		t.Fatal(err)
	}
	time.Sleep(20 * time.Second)
	t.Fatal("parent did not crash the child")
}

func startForgeCrashChild(t *testing.T, c brokerConfig, inbox string) func() {
	t.Helper()
	root := filepath.Dir(inbox)
	secret, cfg := filepath.Join(root, "poll-key"), filepath.Join(root, "config.json")
	if err := os.WriteFile(secret, []byte("poll-fixture-key"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := writeJSON(root, cfg, config{Inbox: inbox, PollInterval: "1m", Sources: githubTestConfig(secret, "owner/project"), Broker: &c}); err != nil {
		t.Fatal(err)
	}
	var logs bytes.Buffer
	child := exec.Command(os.Args[0], "-test.run=^TestForgeCrashChild$")
	child.Env = append(os.Environ(), "NIWA_TEST_FORGE_CRASH_CONFIG="+cfg)
	child.Stdout, child.Stderr = &logs, &logs
	if err := child.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { child.Process.Kill(); child.Wait() })
	deadline := time.Now().Add(5 * time.Second)
	for {
		conn, err := net.DialTimeout("unix", c.Forge.Socket, 100*time.Millisecond)
		if err == nil {
			conn.Close()
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("child did not open the forge socket")
		}
		time.Sleep(10 * time.Millisecond)
	}
	return func() {
		t.Helper()
		if err := child.Process.Kill(); err != nil || child.Wait() == nil {
			t.Fatal("did not crash the broker child", err)
		}
		if strings.Contains(logs.String(), fakeForgePAT) {
			t.Fatal("credential in child logs")
		}
	}
}

func TestForgeCrashRecovery(t *testing.T) {
	for _, tc := range []struct {
		name, crashAt, state, want string
		patches                    int64
	}{
		{"intent", "preflight", "previous", forgeNotDone, 0},
		{"lost-not-observed", "patch", "previous", forgeUnknown, 1},
		{"lost-observed", "patch", "approved", forgeDone, 1},
		{"response-rejected", "readback", "previous", forgeNotDone, 1},
		{"response-applied", "readback", "approved", forgeDone, 1},
		{"edited-after-response", "readback", "edited", forgeUnknown, 1},
		{"edited-before-write", "preflight", "edited", forgeUnknown, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			body, op := forgeTestOperation(t)
			var reads, writes atomic.Int64
			var recovering atomic.Bool
			blocked := make(chan struct{})
			c, inbox := forgeTestConfig(t, func(w http.ResponseWriter, r *http.Request) {
				if r.Method == http.MethodPost && r.URL.Path == "/graphql" {
					forgeTestHistory(w, nil, nil)
					return
				}
				if r.Method == http.MethodPatch {
					io.Copy(io.Discard, r.Body)
					writes.Add(1)
					if tc.crashAt == "patch" && !recovering.Load() {
						close(blocked)
						<-r.Context().Done()
						return
					}
					if tc.state != "approved" {
						w.WriteHeader(422)
					}
					fmt.Fprint(w, fakeForgePAT)
					return
				}
				call := reads.Add(1)
				// Read 2 is the check just before the PATCH; read 3 is the read-back.
				if !recovering.Load() && (call == 1 && tc.crashAt == "preflight" || call == 3 && tc.crashAt == "readback") {
					close(blocked)
					<-r.Context().Done()
					return
				}
				text := op.Previous
				if recovering.Load() {
					switch tc.state {
					case "approved":
						text = op.Approved
					case "edited":
						text.Title = "Unapproved intervening edit"
					}
				}
				forgeTestPR(w, text, op.Head, op.Branch)
			})
			crash := startForgeCrashChild(t, c, inbox)
			client := brokerClient(t, c.Forge.Socket)
			start := make(chan error, 1)
			go func() {
				r, _ := http.NewRequest(http.MethodPost, "http://forge"+forgeRoute, bytes.NewReader(body))
				r.Header.Set("X-Niwa-Run", fakeNonce)
				resp, err := client.Do(r)
				if resp != nil {
					resp.Body.Close()
				}
				start <- err
			}()
			select {
			case <-blocked:
			case err := <-start:
				t.Fatal("operation ended before crash window", err)
			case <-time.After(5 * time.Second):
				t.Fatal("operation did not reach crash window")
			}
			crash()
			if err := <-start; err == nil {
				t.Fatal("operation returned before the crash")
			}
			recovering.Store(true)
			b, _ := startTestBroker(t, c, inbox, forgeClock)
			forge := brokerClient(t, c.Forge.Socket)
			if tc.name == "lost-not-observed" {
				newID := bytes.ReplaceAll(body, []byte(op.ID), []byte("new-id"))
				if status, data := forgeTestPost(t, forge, fakeNonce, newID); status != 409 || !bytes.Contains(data, []byte("thread_held")) {
					t.Fatal("new ID was not held while reconciling pending operation")
				}
			}
			status, data := forgeTestPost(t, forge, fakeNonce, body)
			var got forgeReceipt
			if status != 200 || json.Unmarshal(data, &got) != nil || got.Outcome != tc.want || writes.Load() != tc.patches {
				t.Fatalf("reconciliation status %d, outcome %q, PATCHes %d; want outcome %q and %d PATCHes", status, got.Outcome, writes.Load(), tc.want, tc.patches)
			}
			if err := readBrokerJSON(filepath.Join(b.forge.receipts, op.receiptName()), &got); err != nil || got.Outcome != tc.want {
				t.Fatal("reconciled receipt was not published", err)
			}
			if tc.want == forgeUnknown {
				newID := bytes.ReplaceAll(body, []byte(op.ID), []byte("new-id"))
				before := reads.Load()
				status, data := forgeTestPost(t, forge, fakeNonce, newID)
				if status != 409 || !bytes.Contains(data, []byte("thread_held")) || reads.Load() != before || writes.Load() != tc.patches {
					t.Fatal("unknown outcome did not hold later writes")
				}
			}
		})
	}
}
