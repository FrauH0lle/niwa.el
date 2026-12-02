package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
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
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

const (
	fakeModelKey = "private-fake-anthropic-key"
	fakeNonce    = "synthetic-adapter-nonce"
	modelBody    = `{"model":"claude-pinned","max_tokens":40,"stream":true,"messages":[{"role":"user","content":"hello"}]}`
	modelStream  = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":10,\"cache_creation_input_tokens\":8,\"cache_read_input_tokens\":41,\"output_tokens\":1}}}\n\n" +
		"event: message_delta\ndata: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":6}}\n\n" +
		"event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
)

func brokerFixture(t *testing.T, upstream http.HandlerFunc) (brokerConfig, string) {
	t.Helper()
	provider := httptest.NewServer(upstream)
	t.Cleanup(provider.Close)
	// Linux Unix sockets limit the full path, including any test-name prefix.
	root, err := os.MkdirTemp("", "niwa-broker-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(root) })
	inbox := filepath.Join(root, "inbox")
	for _, dir := range []string{inbox, defaultStateDir(inbox), filepath.Join(root, "grants"), filepath.Join(root, "socket")} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	c := brokerConfig{Socket: filepath.Join(root, "socket", "model.sock"), Isolation: "container",
		ModelKeyFile: filepath.Join(root, "key"), TestUpstream: provider.URL, MaxRunTokens: 200, HostCapTokens: 20000}
	if err := os.WriteFile(c.ModelKeyFile, []byte(fakeModelKey), 0600); err != nil {
		t.Fatal(err)
	}
	return c, inbox
}

func startTestBroker(t *testing.T, c brokerConfig, inbox string, now func() time.Time) (*broker, *http.Client) {
	t.Helper()
	b, err := openBroker(c, inbox, defaultStateDir(inbox), true, now)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(b.close)
	return b, brokerClient(t, c.Socket)
}

func brokerClient(t *testing.T, socket string) *http.Client {
	t.Helper()
	transport := &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "unix", socket)
	}}
	t.Cleanup(transport.CloseIdleConnections)
	return &http.Client{Transport: transport, Timeout: 5 * time.Second}
}

func grantPath(inbox, nonce string) string {
	return filepath.Join(filepath.Dir(inbox), "grants", fmt.Sprintf("%x.json", sha256.Sum256([]byte(nonce))))
}

func putGrant(t *testing.T, inbox, nonce, allowance string, limit int64, expiry time.Time) {
	t.Helper()
	path := grantPath(inbox, nonce)
	if err := writeJSON(filepath.Dir(path), path, map[string]any{
		"schema": 1, "session_id": "child", "allowance": allowance, "run_key": nil,
		"routes": []string{"model"}, "model": "claude-pinned", "limit": limit, "expires_at": expiry,
	}); err != nil {
		t.Fatal(err)
	}
}

func socketRequest(c *http.Client, method, path, nonce, body string) (*http.Response, error) {
	req, err := http.NewRequest(method, "http://broker"+path, strings.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("X-Niwa-Run", nonce)
	req.Header.Set("Authorization", "Bearer placeholder")
	req.Header.Set("X-Api-Key", "placeholder")
	req.Header.Set("Anthropic-Version", "2023-06-01")
	req.Header.Set("Anthropic-Beta", "test-beta")
	req.Header.Set("X-Extra", "do not forward")
	return c.Do(req)
}

func modelReply(t *testing.T, c *http.Client, nonce string) (int, string) {
	return brokerReply(t, c, "/v1/messages", nonce, modelBody)
}

func brokerReply(t *testing.T, c *http.Client, path, nonce, body string) (int, string) {
	t.Helper()
	resp, err := socketRequest(c, "POST", path, nonce, body)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	return resp.StatusCode, string(data)
}

func TestBrokerLiveGrantForwardsOnlyModelHeaders(t *testing.T) {
	var calls atomic.Int32
	c, inbox := brokerFixture(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		body, err := io.ReadAll(r.Body)
		if err != nil || string(body) != modelBody || r.Method != "POST" || r.URL.RequestURI() != "/v1/messages" {
			t.Errorf("unexpected provider request: %s %s %s (%v)", r.Method, r.URL, body, err)
		}
		if r.Header.Get("x-api-key") != fakeModelKey || r.Header.Get("Authorization") != "" ||
			r.Header.Get("X-Niwa-Run") != "" || r.Header.Get("x-extra") != "" ||
			r.Header.Get("anthropic-version") != "2023-06-01" || r.Header.Get("anthropic-beta") != "test-beta" {
			t.Error("provider received wrong headers")
		}
		w.Header().Set("Content-Type", "text/event-stream")
		io.WriteString(w, modelStream)
	})
	_, client := startTestBroker(t, c, inbox, time.Now)
	if s, err := os.Stat(c.Socket); err != nil || s.Mode().Perm() != 0660 {
		t.Fatalf("socket mode: %v, %v", s, err)
	}
	if code, _ := modelReply(t, client, fakeNonce); code != 403 || calls.Load() != 0 {
		t.Fatalf("unknown grant: status %d, provider calls %d", code, calls.Load())
	}
	putGrant(t, inbox, fakeNonce, "root-run", 200, time.Now().Add(-time.Hour))
	if code, _ := modelReply(t, client, fakeNonce); code != 403 || calls.Load() != 0 {
		t.Fatalf("expired grant: status %d, provider calls %d", code, calls.Load())
	}
	putGrant(t, inbox, fakeNonce, "root-run", 200, time.Now().Add(time.Hour))
	if code, body := modelReply(t, client, fakeNonce); code != 200 || body != modelStream {
		t.Fatalf("live grant: status %d, body %s", code, body)
	}
	if err := os.Remove(grantPath(inbox, fakeNonce)); err != nil {
		t.Fatal(err)
	}
	if code, _ := modelReply(t, client, fakeNonce); code != 403 || calls.Load() != 1 {
		t.Fatalf("revoked grant: status %d, provider calls %d", code, calls.Load())
	}
}

func readBrokerStatus(t *testing.T, inbox, allowance string) map[string]any {
	t.Helper()
	var status map[string]any
	data, err := os.ReadFile(filepath.Join(filepath.Dir(inbox), "grants-status", allowance+".json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, &status); err != nil {
		t.Fatal(err)
	}
	return status
}

const (
	fakeOpenAIKey  = "private-fake-openai-key"
	responsesBody  = `{"model":"gpt-pinned","max_output_tokens":40,"store":false,"input":[{"role":"user","content":"hello"}]}`
	responsesUsage = `{"input_tokens":100,"input_tokens_details":{"cached_tokens":20},"output_tokens":6,"output_tokens_details":{"reasoning_tokens":2},"total_tokens":106}`
)

func openAIKeyFixture(t *testing.T, c *brokerConfig, inbox string) {
	t.Helper()
	c.OpenAIKeyFile = filepath.Join(filepath.Dir(inbox), "openai-key")
	if err := os.WriteFile(c.OpenAIKeyFile, []byte(fakeOpenAIKey), 0600); err != nil {
		t.Fatal(err)
	}
}

func putResponsesGrant(t *testing.T, inbox, nonce, allowance string, limit int64) {
	t.Helper()
	path := grantPath(inbox, nonce)
	if err := writeJSON(filepath.Dir(path), path, runGrant{Schema: 1, SessionID: "gptel", Allowance: allowance,
		Routes: []string{"openai"}, Model: "gpt-pinned", Limit: limit, ExpiresAt: time.Now().Add(time.Hour)}); err != nil {
		t.Fatal(err)
	}
}

func TestBrokerOpenAIJSONBillsWeightedUsage(t *testing.T) {
	var calls atomic.Int32
	const reply = `{"status":"completed","output":[],"usage":` + responsesUsage + `}`
	c, inbox := brokerFixture(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		body, err := io.ReadAll(r.Body)
		if err != nil || string(body) != responsesBody || r.Method != "POST" || r.URL.RequestURI() != "/v1/responses" {
			t.Errorf("unexpected provider request: %s %s %s (%v)", r.Method, r.URL, body, err)
		}
		if r.Header.Get("Authorization") != "Bearer "+fakeOpenAIKey || r.Header.Get("X-Api-Key") != "" ||
			r.Header.Get("X-Niwa-Run") != "" || r.Header.Get("Anthropic-Version") != "" || r.Header.Get("X-Extra") != "" {
			t.Error("provider received wrong headers")
		}
		w.Header().Set("Content-Type", "application/json")
		io.WriteString(w, reply)
	})
	openAIKeyFixture(t, &c, inbox)
	c.ModelKeyFile = ""
	_, client := startTestBroker(t, c, inbox, time.Now)
	putResponsesGrant(t, inbox, fakeNonce, "responses-run", 88)
	if code, body := brokerReply(t, client, "/v1/responses", fakeNonce, responsesBody); code != 200 || body != reply {
		t.Fatalf("OpenAI reply: %d %s", code, body)
	}
	if status := readBrokerStatus(t, inbox, "responses-run"); status["input_tokens"] != float64(80) ||
		status["cache_read_input_tokens"] != float64(20) || status["cache_creation_input_tokens"] != float64(0) ||
		status["output_tokens"] != float64(6) || status["weighted_total"] != float64(88) || status["state"] != "limit_reached" {
		t.Fatalf("wrong weighted usage: %v", status)
	}
	if code, body := brokerReply(t, client, "/v1/responses", fakeNonce, responsesBody); code != 403 ||
		!strings.Contains(body, `"type":"budget_exhausted"`) || calls.Load() != 1 {
		t.Fatalf("exhausted grant: %d, %d upstream calls, %s", code, calls.Load(), body)
	}
}

func TestBrokerOpenAIStreamSettlesBeforeTerminalAndSharesHostCap(t *testing.T) {
	const delta = "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"hello\"}\n\n"
	const terminal = "event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"usage\":" + responsesUsage + "}}\n\n"
	release := make(chan struct{})
	var calls atomic.Int32
	c, inbox := brokerFixture(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.Header().Set("Content-Type", "text/event-stream")
		if r.URL.Path == "/v1/messages" {
			io.WriteString(w, modelStream)
			return
		}
		io.WriteString(w, delta)
		w.(http.Flusher).Flush()
		select {
		case <-release:
			io.WriteString(w, terminal)
		case <-r.Context().Done():
		}
	})
	openAIKeyFixture(t, &c, inbox)
	c.HostCapTokens = 1500
	_, client := startTestBroker(t, c, inbox, time.Now)
	putResponsesGrant(t, inbox, fakeNonce, "responses-run", 200)
	putGrant(t, inbox, "acp", "acp-run", 200, time.Now().Add(time.Hour))
	resp, err := socketRequest(client, "POST", "/v1/responses", fakeNonce, `{"stream":true,`+responsesBody[1:])
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	buf := make([]byte, len(delta))
	if _, err := io.ReadFull(resp.Body, buf); err != nil || resp.StatusCode != 200 || string(buf) != delta {
		t.Fatalf("initial stream frame: %d %q %v", resp.StatusCode, buf, err)
	}
	close(release)
	buf = make([]byte, len(terminal))
	if _, err := io.ReadFull(resp.Body, buf); err != nil || string(buf) != terminal {
		t.Fatalf("terminal stream frame: %q %v", buf, err)
	}
	if status := readBrokerStatus(t, inbox, "responses-run"); status["weighted_total"] != float64(88) || status["in_flight"] != false {
		t.Fatalf("terminal reached client before settlement: %v", status)
	}
	if code, body := modelReply(t, client, "acp"); code != 403 || !strings.Contains(body, `"type":"host_cap_reached"`) || calls.Load() != 1 {
		t.Fatalf("ACP did not see gptel spend: %d, %d upstream calls, %s", code, calls.Load(), body)
	}
}

func TestBrokerAccountsCumulativeUsageAndCapsGrant(t *testing.T) {
	var calls atomic.Int32
	c, inbox := brokerFixture(t, func(w http.ResponseWriter, _ *http.Request) {
		calls.Add(1)
		w.Header().Set("Content-Type", "text/event-stream")
		io.WriteString(w, modelStream)
	})
	c.MaxRunTokens = 30
	now := func() time.Time { return time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC) }
	_, client := startTestBroker(t, c, inbox, now)
	grant, err := os.ReadFile("testdata/contract/model-grant-v1.json")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(grantPath(inbox, fakeNonce), grant, 0600); err != nil {
		t.Fatal(err)
	}
	if code, _ := modelReply(t, client, fakeNonce); code != 200 {
		t.Fatalf("initial request: %d", code)
	}
	got := readBrokerStatus(t, inbox, "2026-12-01T09-00-fedcba987654")
	wire, err := os.ReadFile("testdata/contract/model-status-v1.json")
	if err != nil {
		t.Fatal(err)
	}
	var want map[string]any
	if err := json.Unmarshal(wire, &want); err != nil || !reflect.DeepEqual(got, want) {
		t.Fatalf("status does not match fixture: got %v, want %v (%v)", got, want, err)
	}
	if code, body := modelReply(t, client, fakeNonce); code != 403 || !strings.Contains(body, `"type":"budget_exhausted"`) || calls.Load() != 1 {
		t.Fatalf("exhausted grant: status %d, calls %d, body %s", code, calls.Load(), body)
	}
}

func TestBrokerRejectsUnadmittedRequestsWithoutSpend(t *testing.T) {
	var calls atomic.Int32
	c, inbox := brokerFixture(t, func(http.ResponseWriter, *http.Request) { calls.Add(1) })
	_, client := startTestBroker(t, c, inbox, time.Now)
	putGrant(t, inbox, fakeNonce, "root-run", 200, time.Now().Add(time.Hour))
	for _, req := range []struct {
		method, path, body string
		status             int
	}{
		{"GET", "/v1/messages", modelBody, 403},
		{"POST", "/v1/messages/count_tokens", modelBody, 403},
		{"POST", "/v1/messages?forward=elsewhere", modelBody, 403},
		{"POST", "/v1/messages", strings.Replace(modelBody, "claude-pinned", "not-pinned", 1), 400},
		{"POST", "/v1/messages", `{"model":"not-pinned",` + modelBody[1:], 400},
		{"POST", "/v1/messages", `{"mcp_servers":[{"url":"https://example.invalid"}],` + modelBody[1:], 400},
		{"POST", "/v1/messages", `{"tools":[{"type":"web_search_20250305","name":"web_search"}],` + modelBody[1:], 400},
		{"POST", "/v1/messages", `{"tools":[{"type":"web_search_20250305","type":"custom"}],` + modelBody[1:], 400},
		{"POST", "/v1/messages", `{"model":"claude-pinned","max_tokens":40,"messages":[{"role":"user","content":[{"type":"image","source":{"type":"url","url":"https://example.invalid"}}]}]}`, 400},
		{"POST", "/v1/messages", modelBody + strings.Repeat(" ", 32<<20), 413},
	} {
		response, err := socketRequest(client, req.method, req.path, fakeNonce, req.body)
		if err != nil {
			t.Fatal(err)
		}
		response.Body.Close()
		if response.StatusCode != req.status {
			t.Errorf("%s %s: got %d, want %d", req.method, req.path, response.StatusCode, req.status)
		}
	}
	if calls.Load() != 0 {
		t.Fatalf("refusals reached upstream %d times", calls.Load())
	}
	if _, err := os.Stat(filepath.Join(filepath.Dir(inbox), "grants-status", "root-run.json")); !os.IsNotExist(err) {
		t.Fatalf("refused request produced allowance state: %v", err)
	}
}

func TestBrokerAllowanceQueuesSiblingsAndRechecksAfterStream(t *testing.T) {
	for _, outcome := range []string{"rotate", "expire", "timeout", "cut"} {
		t.Run(outcome, func(t *testing.T) {
			var calls atomic.Int32
			release := make(chan struct{})
			var once sync.Once
			unblock := func() { once.Do(func() { close(release) }) }
			c, inbox := brokerFixture(t, func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "text/event-stream")
				if calls.Add(1) == 1 {
					start, rest, _ := strings.Cut(modelStream, "event: message_delta")
					io.WriteString(w, start)
					w.(http.Flusher).Flush()
					select {
					case <-release:
					case <-r.Context().Done():
						return
					}
					if outcome != "cut" {
						io.WriteString(w, "event: message_delta"+rest)
					}
					return
				}
				io.WriteString(w, modelStream)
			})
			defer unblock()
			if outcome == "timeout" {
				c.wait = 50 * time.Millisecond
			}
			var clock atomic.Int64
			clock.Store(time.Now().Unix())
			now := func() time.Time { return time.Unix(clock.Load(), 0) }
			_, client := startTestBroker(t, c, inbox, now)
			limit := int64(200)
			if outcome == "cut" {
				limit = 31
			}
			putGrant(t, inbox, fakeNonce, "root-run", limit, now().Add(time.Hour))
			first, err := socketRequest(client, "POST", "/v1/messages", fakeNonce, modelBody)
			if err != nil {
				t.Fatal(err)
			}
			defer first.Body.Close()
			if first.StatusCode != 200 || readBrokerStatus(t, inbox, "root-run")["in_flight"] != true {
				t.Fatal("start event was not visible during an admitted request")
			}
			if outcome == "rotate" {
				if err := os.Remove(grantPath(inbox, fakeNonce)); err != nil {
					t.Fatal(err)
				}
			}
			putGrant(t, inbox, "sibling-nonce", "root-run", limit, now().Add(time.Minute))
			type result struct {
				resp *http.Response
				err  error
			}
			queued := make(chan result, 1)
			go func() {
				resp, err := socketRequest(client, "POST", "/v1/messages", "sibling-nonce", modelBody)
				queued <- result{resp, err}
			}()
			if outcome != "timeout" {
				select {
				case got := <-queued:
					if got.resp != nil {
						got.resp.Body.Close()
					}
					t.Fatalf("sibling did not wait: %v", got.err)
				case <-time.After(30 * time.Millisecond):
				}
				if calls.Load() != 1 {
					t.Fatal("sibling reached upstream before settlement")
				}
				if outcome == "expire" {
					clock.Add(2 * 60)
				}
				unblock()
				io.Copy(io.Discard, first.Body)
			}
			got := <-queued
			if got.err != nil {
				t.Fatal(got.err)
			}
			defer got.resp.Body.Close()
			body, err := io.ReadAll(got.resp.Body)
			if err != nil {
				t.Fatal(err)
			}
			status := readBrokerStatus(t, inbox, "root-run")
			wantCode, wantCalls := 403, int32(1)
			switch outcome {
			case "rotate":
				wantCode, wantCalls = 200, 2
				if status["weighted_total"] != 60.2 {
					t.Errorf("rotation reset spend: %v", status)
				}
			case "timeout":
				wantCode = 429
				if got.resp.Header.Get("Retry-After") == "" {
					t.Error("queue timeout is missing Retry-After")
				}
			case "cut":
				if status["state"] != usageUnknown || !strings.Contains(string(body), `"type":"usage_unknown"`) {
					t.Errorf("missing usage did not hold siblings: %v %s", status, body)
				}
			}
			if got.resp.StatusCode != wantCode || calls.Load() != wantCalls || status["request_count"] != float64(wantCalls) {
				t.Fatalf("sibling status %d, calls %d, state %v", got.resp.StatusCode, calls.Load(), status)
			}
		})
	}
}

type modelBodyReader func([]byte) (int, error)

func (read modelBodyReader) Read(p []byte) (int, error) { return read(p) }

func TestBrokerBoundsReadersAndQueuedBodiesBeforeReading(t *testing.T) {
	started, release := make(chan struct{}), make(chan struct{})
	var releaseOnce sync.Once
	unblock := func() { releaseOnce.Do(func() { close(release) }) }
	var calls atomic.Int32
	c, inbox := brokerFixture(t, func(w http.ResponseWriter, r *http.Request) {
		if calls.Add(1) == 1 {
			close(started)
			select {
			case <-release:
			case <-r.Context().Done():
				return
			}
		}
		w.Header().Set("Content-Type", "text/event-stream")
		io.WriteString(w, modelStream)
	})
	b, _ := startTestBroker(t, c, inbox, time.Now)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	var handlers sync.WaitGroup
	defer func() { cancel(); unblock(); handlers.Wait() }()
	putGrant(t, inbox, fakeNonce, "root-run", 200, time.Now().Add(time.Hour))
	request := func(nonce string, body io.Reader) *httptest.ResponseRecorder {
		req := httptest.NewRequestWithContext(ctx, http.MethodPost, modelRoute, body)
		req.Header.Set("X-Niwa-Run", nonce)
		w := httptest.NewRecorder()
		b.ServeHTTP(w, req)
		return w
	}
	results := make(chan int, 4)
	start := func(body io.Reader) {
		handlers.Add(1)
		go func() {
			defer handlers.Done()
			results <- request(fakeNonce, body).Code
		}()
	}
	start(strings.NewReader(modelBody))
	select {
	case <-started:
	case <-ctx.Done():
		t.Fatal("first request did not reach provider")
	}
	start(strings.NewReader(modelBody))
	for {
		b.queueMu.Lock()
		q := b.queues["root-run"]
		queued := q != nil && q.refs == 2
		b.queueMu.Unlock()
		if queued {
			break
		}
		if ctx.Err() != nil {
			t.Fatal("sibling did not queue behind first request")
		}
		time.Sleep(time.Millisecond)
	}
	for range 2 {
		reading := make(chan struct{})
		body := strings.NewReader(modelBody)
		start(modelBodyReader(func(p []byte) (int, error) {
			if body.Len() == len(modelBody) {
				close(reading)
			}
			select {
			case <-release:
				return body.Read(p)
			case <-ctx.Done():
				return 0, ctx.Err()
			}
		}))
		select {
		case <-reading:
		case <-ctx.Done():
			t.Fatal("request did not start reading")
		}
	}
	// An unrelated allowance must share the cap without consuming its budget.
	putGrant(t, inbox, "other", "other-run", 200, time.Now().Add(time.Hour))
	w := request("other", modelBodyReader(func([]byte) (int, error) {
		t.Error("excess request body was read")
		return 0, io.EOF
	}))
	if w.Code != 429 || w.Header().Get("Retry-After") == "" {
		t.Fatalf("excess request: %d %v %s", w.Code, w.Header(), w.Body)
	}
	if _, err := os.Stat(filepath.Join(b.spending.statusDir, "other-run.json")); !os.IsNotExist(err) || calls.Load() != 1 {
		t.Fatalf("excess request spent budget: %v, %d upstream calls", err, calls.Load())
	}
	unblock()
	for range 4 {
		if code := <-results; code != 200 {
			t.Fatalf("admitted request: %d", code)
		}
	}
	handlers.Wait()
	if code, _ := modelReply(t, brokerClient(t, c.Socket), "other"); code != 200 {
		t.Fatalf("request could not retry after capacity returned: %d", code)
	}
}

func TestBrokerCrashHelper(t *testing.T) {
	path := os.Getenv("NIWA_TEST_BROKER_CONFIG")
	if path == "" {
		return
	}
	c, _, err := readConfig(path)
	if err != nil || c.Broker == nil || c.Broker.TestUpstream == "" {
		t.Fatal("invalid helper config")
	}
	_, err = openBroker(*c.Broker, c.Inbox, defaultStateDir(c.Inbox), true, time.Now)
	if err != nil {
		t.Fatal(err)
	}
	fmt.Println("ready")
	time.Sleep(time.Minute)
}

func TestBrokerHostReservationSurvivesProcessCrash(t *testing.T) {
	var calls atomic.Int32
	c, inbox := brokerFixture(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		if calls.Add(1) == 1 {
			start, _, _ := strings.Cut(modelStream, "event: message_delta")
			io.WriteString(w, start)
			w.(http.Flusher).Flush()
			<-r.Context().Done()
			return
		}
		io.WriteString(w, modelStream)
	})
	c.HostCapTokens = 2000 // One request can reserve, but not two.
	path := filepath.Join(filepath.Dir(inbox), "config.json")
	if err := writeJSON(filepath.Dir(path), path, config{Inbox: inbox, Sources: githubTestConfig(c.ModelKeyFile, testRepo), PollInterval: "1s", Broker: &c}); err != nil {
		t.Fatal(err)
	}
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	child := exec.CommandContext(ctx, exe, "-test.run=^TestBrokerCrashHelper$")
	child.Env = append(os.Environ(), "NIWA_TEST_BROKER_CONFIG="+path)
	stdout, err := child.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := child.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		if child.ProcessState == nil {
			child.Process.Kill()
			child.Wait()
		}
	}()
	if line, err := bufio.NewReader(stdout).ReadString('\n'); err != nil || line != "ready\n" {
		t.Fatalf("broker helper did not start: %q, %v", line, err)
	}
	client := brokerClient(t, c.Socket)
	putGrant(t, inbox, fakeNonce, "old-run", 200, time.Now().Add(time.Hour))
	putGrant(t, inbox, "other-nonce", "other-run", 200, time.Now().Add(time.Hour))
	first, err := socketRequest(client, "POST", "/v1/messages", fakeNonce, modelBody)
	if err != nil {
		t.Fatal(err)
	}
	defer first.Body.Close()
	assertCap := func(client *http.Client) {
		t.Helper()
		if code, body := modelReply(t, client, "other-nonce"); code != 403 || !strings.Contains(body, `"type":"host_cap_reached"`) || calls.Load() != 1 {
			t.Fatalf("live reservation not counted: status %d, calls %d, body %s", code, calls.Load(), body)
		}
	}
	assertCap(client)
	if err := child.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	child.Wait()
	var clock atomic.Int64
	clock.Store(time.Now().Unix())
	now := func() time.Time { return time.Unix(clock.Load(), 0) }
	_, client = startTestBroker(t, c, inbox, now)
	if status := readBrokerStatus(t, inbox, "old-run"); status["state"] != usageUnknown || status["in_flight"] != false {
		t.Fatalf("in-flight recovery: %v", status)
	}
	if code, body := modelReply(t, client, fakeNonce); code != 403 || !strings.Contains(body, `"type":"usage_unknown"`) {
		t.Fatalf("orphaned allowance did not hold: %d %s", code, body)
	}
	assertCap(client)
	clock.Add(int64((25 * time.Hour).Seconds()))
	putGrant(t, inbox, "other-nonce", "other-run", 200, now().Add(time.Hour))
	if code, _ := modelReply(t, client, "other-nonce"); code != 200 || calls.Load() != 2 {
		t.Fatalf("aged reservation did not expire: status %d, calls %d", code, calls.Load())
	}
}

func TestBrokerExpiresOldStatusWithoutLosingRecentStatus(t *testing.T) {
	c, inbox := brokerFixture(t, func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		io.WriteString(w, `{"type":"message","usage":{"input_tokens":12,"output_tokens":4}}`)
	})
	var clock atomic.Int64
	clock.Store(time.Now().Unix())
	now := func() time.Time { return time.Unix(clock.Load(), 0) }
	b, client := startTestBroker(t, c, inbox, now)
	putGrant(t, inbox, fakeNonce, "old-run", 200, now().Add(time.Hour))
	if code, _ := modelReply(t, client, fakeNonce); code != 200 {
		t.Fatalf("old request: %d", code)
	}
	clock.Add(int64((29 * 24 * time.Hour).Seconds()))
	putGrant(t, inbox, "recent", "recent-run", 200, now().Add(time.Hour))
	if code, _ := modelReply(t, client, "recent"); code != 200 {
		t.Fatalf("recent request: %d", code)
	}
	b.close()
	clock.Add(int64((2 * 24 * time.Hour).Seconds()))
	startTestBroker(t, c, inbox, now)
	if _, err := os.Stat(filepath.Join(filepath.Dir(inbox), "grants-status", "old-run.json")); !os.IsNotExist(err) {
		t.Fatalf("old status still present: %v", err)
	}
	if status := readBrokerStatus(t, inbox, "recent-run"); status["weighted_total"] != 16.0 || status["state"] != active {
		t.Fatalf("recent status was not preserved: %v", status)
	}
}

func TestBrokerRetiresAllowancesAfterReportingExpires(t *testing.T) {
	for _, pruneLive := range []bool{false, true} {
		t.Run(fmt.Sprintf("live-prune=%t", pruneLive), func(t *testing.T) {
			var calls atomic.Int32
			c, inbox := brokerFixture(t, func(w http.ResponseWriter, _ *http.Request) {
				w.Header().Set("Content-Type", "text/event-stream")
				if calls.Add(1) == 2 {
					start, _, _ := strings.Cut(modelStream, "event: message_delta")
					io.WriteString(w, start)
					return
				}
				io.WriteString(w, modelStream)
			})
			var clock atomic.Int64
			clock.Store(time.Now().Unix())
			now := func() time.Time { return time.Unix(clock.Load(), 0) }
			b, client := startTestBroker(t, c, inbox, now)
			for _, tc := range []struct{ allowance, state string }{{"exhausted", limitReached}, {"unknown", usageUnknown}} {
				putGrant(t, inbox, fakeNonce, tc.allowance, 30, now().Add(time.Hour))
				if code, _ := modelReply(t, client, fakeNonce); code != 200 {
					t.Fatalf("initial %s request: %d", tc.allowance, code)
				}
				if status := readBrokerStatus(t, inbox, tc.allowance); status["state"] != tc.state {
					t.Fatalf("initial %s status: %v", tc.allowance, status)
				}
			}
			checkRetired := func(client *http.Client) {
				t.Helper()
				for _, allowance := range []string{"exhausted", "unknown"} {
					status := filepath.Join(b.spending.statusDir, allowance+".json")
					if _, err := os.Stat(status); !os.IsNotExist(err) {
						t.Fatalf("expired %s report still present: %v", allowance, err)
					}
					putGrant(t, inbox, "replacement", allowance, 200, now().Add(time.Hour))
					if code, body := modelReply(t, client, "replacement"); code != 403 || !strings.Contains(body, `"type":"allowance_retired"`) || calls.Load() != 2 {
						t.Errorf("expired %s allowance: %d %s, %d upstream calls", allowance, code, body, calls.Load())
					}
				}
			}
			clock.Add(int64((statusLifetime + time.Hour).Seconds()))
			if pruneLive {
				b.prune()
				checkRetired(client)
			}
			b.close()
			_, client = startTestBroker(t, c, inbox, now)
			checkRetired(client)
		})
	}
}

func TestGatewayPublishesBrokerAndKeepsKeyOutOfErrors(t *testing.T) {
	var calls atomic.Int32
	c, inbox := brokerFixture(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		if r.URL.RequestURI() != "/v1/messages?beta=true" {
			t.Errorf("CLI beta query was changed: %s", r.URL.RequestURI())
		}
		w.Header().Set("Location", "http://127.0.0.1:1/"+fakeModelKey)
		w.Header().Set("X-Diagnostic", fakeModelKey)
		w.WriteHeader(http.StatusBadGateway)
		io.WriteString(w, fakeModelKey)
	})
	root := filepath.Dir(inbox)
	path := filepath.Join(root, "config.json")
	token := filepath.Join(root, "github-key")
	if err := os.WriteFile(token, []byte(testToken), 0600); err != nil {
		t.Fatal(err)
	}
	if err := writeJSON(root, path, config{Inbox: inbox, Sources: githubTestConfig(token, testRepo), PollInterval: "1s", Broker: &c}); err != nil {
		t.Fatal(err)
	}
	makeSource := func(sourceConfig, string) source {
		return fakeSource(func(context.Context, string, string) (Batch, error) { return Batch{}, nil })
	}
	if g, err := openGateway(path, makeSource, time.Now, false); err == nil || !strings.Contains(err.Error(), "-test-mode") || strings.Contains(err.Error(), fakeModelKey) {
		if g != nil {
			g.broker.close()
		}
		t.Fatalf("test upstream was not refused safely: %v", err)
	}
	if err := os.Chmod(c.ModelKeyFile, 0640); err != nil {
		t.Fatal(err)
	}
	if g, err := openGateway(path, makeSource, time.Now, true); err == nil || !strings.Contains(err.Error(), "0600") || strings.Contains(err.Error(), fakeModelKey) {
		if g != nil {
			g.broker.close()
		}
		t.Fatalf("loose model key was not refused safely: %v", err)
	}
	if err := os.Chmod(c.ModelKeyFile, 0600); err != nil {
		t.Fatal(err)
	}
	g, err := openGateway(path, makeSource, func() time.Time { return testTime }, true)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(g.broker.close)
	if err := g.cycle(context.Background()); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(filepath.Join(inbox, "gateway.json"))
	if err != nil {
		t.Fatal(err)
	}
	wire, err := os.ReadFile("testdata/contract/heartbeat-broker-v1.json")
	if err != nil || !bytes.Equal(data, bytes.ReplaceAll(wire, []byte("/srv/niwa/shared/model/anthropic.sock"), []byte(c.Socket))) {
		t.Fatalf("broker heartbeat differs from fixture (%v):\n%s", err, data)
	}
	putGrant(t, inbox, fakeNonce, "root-run", 200, testTime.Add(time.Hour))
	client := brokerClient(t, c.Socket)
	resp, err := socketRequest(client, "POST", "/v1/messages?beta=true", fakeNonce, modelBody)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	data, err = io.ReadAll(resp.Body)
	if err != nil || resp.StatusCode != 502 || calls.Load() != 1 || strings.Contains(string(data), fakeModelKey) ||
		resp.Header.Get("Location") != "" || resp.Header.Get("X-Diagnostic") != "" {
		t.Fatalf("raw upstream diagnostics escaped: %d %v %s (%v)", resp.StatusCode, resp.Header, data, err)
	}
}
