package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	modelRoute     = "/v1/messages"
	modelAPI       = "https://api.anthropic.com"
	responsesRoute = "/v1/responses"
	responsesAPI   = "https://api.openai.com"
	openAIRoute    = "openai"
	modelWait      = 5 * time.Minute
	modelTimeout   = 10 * time.Minute
	modelBodyMax   = 32 << 20
	modelBodySlots = 4
)

type brokerConfig struct {
	Socket        string              `json:"socket"`
	Isolation     string              `json:"isolation"`
	ModelKeyFile  string              `json:"model_key_file"`
	OpenAIKeyFile string              `json:"openai_key_file"`
	MaxRunTokens  int64               `json:"max_run_tokens"`
	HostCapTokens int64               `json:"host_cap_tokens"`
	TestUpstream  string              `json:"test_upstream"`
	Forge         *forgeConfig        `json:"forge"`
	OwnerDevices  *ownerDevicesConfig `json:"owner_devices"`
	sources       []sourceConfig      // the gateway's configured instances, referenced by forge instances
	wait          time.Duration
}

type brokerRouteStatus struct {
	Up             bool     `json:"up"`
	KeyConfigured  bool     `json:"key_configured"`
	AppConfigured  *bool    `json:"app_configured,omitempty"`
	Instances      []string `json:"instances,omitempty"`       // GitLab instances with a propose credential
	ApplyInstances []string `json:"apply_instances,omitempty"` // GitLab instances with a merge and operate credential
}

type brokerHeartbeat struct {
	Socket      string                       `json:"socket"`
	ForgeSocket string                       `json:"forge_socket,omitempty"`
	Isolation   string                       `json:"isolation"`
	Routes      map[string]brokerRouteStatus `json:"routes"`
}

type broker struct {
	config    brokerConfig
	keys      map[string]string
	grants    string
	now       func() time.Time
	wait      time.Duration
	client    *http.Client
	spending  brokerSpending
	forge     *forgeBroker
	bodies    chan struct{}
	queueMu   sync.Mutex
	queues    map[string]*allowanceQueue
	stop      func()
	closeOnce sync.Once
}

func openBroker(c brokerConfig, inbox string, testMode bool, now func() time.Time) (*broker, error) {
	if !filepath.IsAbs(c.Socket) || c.ModelKeyFile == "" && c.OpenAIKeyFile == "" ||
		(c.Isolation != "container" && c.Isolation != "separate_user" && c.Isolation != "same_user") ||
		c.MaxRunTokens <= 0 || c.MaxRunTokens > maxTokenCount || c.HostCapTokens <= 0 || c.HostCapTokens > maxTokenCount {
		return nil, errors.New("invalid broker config: provide absolute paths, isolation and positive token caps")
	}
	if testMode && c.TestUpstream == "" {
		return nil, errors.New("test-mode broker requires a loopback test_upstream")
	}
	if c.TestUpstream != "" && (!testMode || !brokerLoopbackOrigin(c.TestUpstream)) {
		return nil, errors.New("broker test_upstream requires -test-mode and a loopback HTTP origin")
	}
	grants := filepath.Join(filepath.Dir(inbox), "grants")
	status := filepath.Join(filepath.Dir(inbox), "grants-status")
	shared := []string{inbox, grants, status, filepath.Dir(c.Socket)}
	if c.Forge != nil {
		shared = append(shared, filepath.Dir(c.Forge.Socket), filepath.Join(filepath.Dir(inbox), "forge-receipts"))
	}
	if c.OwnerDevices != nil {
		shared = append(shared, filepath.Dir(c.OwnerDevices.Socket))
	}
	keys := make(map[string]string)
	for _, entry := range []struct{ route, path, label string }{
		{"model", c.ModelKeyFile, "model key"}, {openAIRoute, c.OpenAIKeyFile, "OpenAI key"},
	} {
		if entry.path == "" {
			continue
		}
		if !filepath.IsAbs(entry.path) {
			return nil, errors.New("broker key paths must be absolute")
		}
		key, err := readBrokerCredential(entry.path, entry.label, shared...)
		if err != nil {
			return nil, err
		}
		if strings.Contains(c.Socket, key) || key == keys["model"] {
			return nil, errors.New("broker config contains shared or exposed credential material")
		}
		keys[entry.route] = key
	}
	if err := os.MkdirAll(grants, 0750); err != nil {
		return nil, errors.New("cannot create broker grants directory")
	}
	if info, err := os.Lstat(grants); err != nil || !info.IsDir() || info.Mode().Perm()&0002 != 0 {
		return nil, errors.New("broker grants must be a protected directory")
	}
	if !brokerOwnedDir(filepath.Join(inbox, ".gateway"), 0077) || !brokerOwnedDir(filepath.Dir(c.Socket), 0022) {
		return nil, errors.New("broker state and socket directories must be writable only by the gateway user")
	}
	lock, err := os.OpenFile(filepath.Join(inbox, ".gateway", "broker.lock"), os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, errors.New("cannot open broker lock")
	}
	if syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil {
		lock.Close()
		return nil, errors.New("cannot take exclusive broker lock")
	}
	transport := &http.Transport{DisableCompression: true, ForceAttemptHTTP2: true}
	if c.wait == 0 {
		c.wait = modelWait
	}
	b := &broker{config: c, keys: keys, grants: grants, now: now, wait: c.wait,
		spending: brokerSpending{statusDir: status, ledgerPath: filepath.Join(inbox, ".gateway", "model-spend.json")},
		bodies:   make(chan struct{}, modelBodySlots),
		queues:   make(map[string]*allowanceQueue),
		client: &http.Client{Transport: transport, Timeout: modelTimeout,
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}}
	if err := b.spending.load(now()); err != nil {
		lock.Close()
		return nil, err
	}
	listener, err := listenBrokerSocket(c.Socket, 0660)
	if err != nil {
		lock.Close()
		return nil, err
	}
	ctx, cancel := context.WithCancel(context.Background())
	server := brokerServer(ctx, b)
	stopForge := func() {}
	if c.Forge != nil {
		var err error
		b.forge, stopForge, err = openForge(ctx, b, inbox, testMode, shared)
		if err != nil {
			cancel()
			listener.Close()
			lock.Close()
			return nil, err
		}
	}
	stopDevices := func() {}
	if c.OwnerDevices != nil {
		stopDevices, err = openOwnerDevices(ctx, *c.OwnerDevices, inbox, shared, b.heartbeat, now, b.forge)
		if err != nil {
			cancel()
			listener.Close()
			stopForge()
			lock.Close()
			return nil, err
		}
	}
	b.stop = func() {
		cancel()
		listener.Close()
		stopDevices()
		stopForge()
		server.Shutdown(context.Background())
		transport.CloseIdleConnections()
		lock.Close()
	}
	go server.Serve(listener)
	return b, nil
}

func brokerServer(ctx context.Context, handler http.Handler) *http.Server {
	return &http.Server{Handler: handler, ReadHeaderTimeout: 10 * time.Second, ReadTimeout: time.Minute,
		MaxHeaderBytes: 16 << 10, IdleTimeout: time.Minute, ErrorLog: log.New(io.Discard, "", 0),
		BaseContext: func(net.Listener) context.Context { return ctx }}
}

func brokerLoopbackOrigin(origin string) bool {
	u, err := url.Parse(origin)
	return err == nil && u.String() == origin && u.Scheme == "http" && u.User == nil && u.Port() != "" &&
		net.ParseIP(u.Hostname()).IsLoopback() && u.Path == "" && u.RawQuery == "" && !u.ForceQuery && u.Fragment == ""
}

func readBrokerCredential(path, label string, shared ...string) (string, error) {
	keyPath, err := filepath.EvalSymlinks(path)
	if err != nil {
		return "", fmt.Errorf("cannot resolve broker %s file", label)
	}
	for _, dir := range shared {
		resolved, err := resolveInbox(dir)
		if err != nil || pathInside(resolved, keyPath) || pathInside(dir, path) {
			return "", fmt.Errorf("keep the %s outside shared broker directories", label)
		}
	}
	key, err := readToken(keyPath)
	if err != nil {
		return "", fmt.Errorf("%s file must contain a key, be regular and have mode 0600 or stricter", label)
	}
	return key, nil
}

func brokerOwnedDir(path string, forbidden os.FileMode) bool {
	info, err := os.Lstat(path)
	return err == nil && info.IsDir() && info.Mode().Perm()&forbidden == 0 &&
		info.Sys().(*syscall.Stat_t).Uid == uint32(os.Geteuid())
}

func listenBrokerSocket(path string, mode os.FileMode) (*net.UnixListener, error) {
	if info, err := os.Lstat(path); err == nil {
		if info.Mode()&os.ModeSocket == 0 {
			return nil, errors.New("broker socket path exists and is not a socket")
		}
		conn, err := net.DialTimeout("unix", path, time.Second)
		if err == nil {
			conn.Close()
			return nil, errors.New("broker socket already has a listener")
		}
		if !errors.Is(err, syscall.ECONNREFUSED) || os.Remove(path) != nil {
			return nil, errors.New("cannot recover stale broker socket")
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, errors.New("cannot inspect broker socket path")
	}
	l, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return nil, errors.New("cannot listen on broker socket")
	}
	if os.Chmod(path, mode) != nil {
		l.Close()
		return nil, errors.New("cannot set broker socket mode")
	}
	return l, nil
}

func (b *broker) close() { b.closeOnce.Do(b.stop) }

func (b *broker) isModelKey(value string) bool {
	return value != "" && (value == b.keys["model"] || value == b.keys[openAIRoute])
}

func (b *broker) containsModelKey(data []byte) bool {
	for _, key := range b.keys {
		if bytes.Contains(data, []byte(key)) || bytes.Contains(data, jsonStringContents(key)) {
			return true
		}
	}
	return false
}

func (b *broker) heartbeat() *brokerHeartbeat {
	b.spending.mu.Lock()
	defer b.spending.mu.Unlock()
	status := &brokerHeartbeat{Socket: b.config.Socket, Isolation: b.config.Isolation,
		Routes: make(map[string]brokerRouteStatus)}
	for route := range b.keys {
		status.Routes[route] = brokerRouteStatus{Up: !b.spending.failed, KeyConfigured: true}
	}
	if b.forge != nil {
		status.ForgeSocket = b.config.Forge.Socket
		appConfigured := b.forge.adapter.writeConfigured()
		var propose, apply []string
		for name, g := range b.forge.gitlab {
			if g.token != "" {
				propose = append(propose, name)
			}
			if g.writeConfigured() {
				apply = append(apply, name)
			}
		}
		slices.Sort(propose)
		slices.Sort(apply)
		status.Routes["forge"] = brokerRouteStatus{Up: true, KeyConfigured: b.forge.pat != "", AppConfigured: &appConfigured,
			Instances: propose, ApplyInstances: apply}
	}
	return status
}

// holdsCredential reports whether token is any credential this broker uses.
func (b *broker) holdsCredential(token string) bool {
	return b.isModelKey(token) || b.forge != nil && slices.Contains(b.forge.tokens(), token)
}

type runGrant struct {
	Schema    int       `json:"schema"`
	SessionID string    `json:"session_id"`
	Allowance string    `json:"allowance"`
	Routes    []string  `json:"routes"`
	Model     string    `json:"model"`
	Limit     int64     `json:"limit"`
	ExpiresAt time.Time `json:"expires_at"`
}

var allowanceName = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$`)

func (b *broker) grant(nonce, requiredRoute string) (runGrant, bool) {
	var g runGrant
	if !b.readGrant(nonce, &g) || !g.live(b.now()) {
		return g, false
	}
	for _, route := range g.Routes {
		if route == requiredRoute {
			return g, g.Model != "" && g.Limit > 0
		}
	}
	return g, false
}

func (b *broker) readGrant(nonce string, out any) bool {
	return nonce != "" && len(nonce) <= 1024 && readBrokerJSON(filepath.Join(b.grants, fmt.Sprintf("%x.json", sha256.Sum256([]byte(nonce)))), out) == nil
}

func (g runGrant) live(now time.Time) bool {
	return g.Schema == schema && g.SessionID != "" && allowanceName.MatchString(g.Allowance) && g.ExpiresAt.After(now)
}

func readBrokerJSON(path string, out any) error {
	return readBrokerJSONLimit(path, 16<<10, out)
}

func readBrokerJSONLimit(path string, limit int64, out any) error {
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() {
		return errors.New("invalid broker state file")
	}
	return readBoundedJSON(f, limit, out)
}

func readBoundedJSON(r io.Reader, limit int64, out any) error {
	data, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil || int64(len(data)) > limit || json.Unmarshal(data, out) != nil {
		return errors.New("invalid broker JSON")
	}
	return nil
}

func modelError(w http.ResponseWriter, status int, kind, message string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(map[string]any{"type": "error", "error": map[string]string{"type": kind, "message": message}})
}

func (b *broker) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	route := ""
	switch r.RequestURI {
	case modelRoute, modelRoute + "?beta=true":
		route = "model"
	case responsesRoute:
		route = openAIRoute
	}
	if r.Method != http.MethodPost || b.keys[route] == "" {
		modelError(w, 403, "permission_error", "model route not allowed")
		return
	}
	nonce := r.Header.Get("X-Niwa-Run")
	g, ok := b.grant(nonce, route)
	if !ok || len(r.Header.Values("X-Niwa-Run")) != 1 {
		modelError(w, 403, "permission_error", "no live model grant")
		return
	}
	select {
	case b.bodies <- struct{}{}:
		defer func() { <-b.bodies }()
	default:
		w.Header().Set("Connection", "close") // Do not drain a body we refused to read.
		w.Header().Set("Retry-After", "1")
		modelError(w, 429, "rate_limit_error", "model broker is busy")
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, modelBodyMax))
	if err != nil {
		var tooLarge *http.MaxBytesError
		if errors.As(err, &tooLarge) {
			modelError(w, 413, "invalid_request_error", "model request too large")
		} else {
			modelError(w, 400, "invalid_request_error", "cannot read model request")
		}
		return
	}
	model, units, ok := modelRequest(body, route == openAIRoute)
	if !ok || model != g.Model {
		modelError(w, 400, "invalid_request_error", "invalid model request or model does not match grant")
		return
	}
	leave, ok := b.enter(r.Context(), g.Allowance)
	if !ok {
		if r.Context().Err() == nil {
			w.Header().Set("Retry-After", "1")
			modelError(w, 429, "rate_limit_error", "model allowance is busy")
		}
		return
	}
	defer leave()
	if r.Context().Err() != nil {
		return
	}
	fresh, ok := b.grant(nonce, route)
	if !ok || fresh.Allowance != g.Allowance {
		modelError(w, 403, "permission_error", "no live model grant")
		return
	}
	if fresh.Model != model {
		modelError(w, 400, "invalid_request_error", "model does not match grant")
		return
	}
	charge, refusal := b.admit(fresh, units)
	if refusal != "" {
		message := "model spending not authorized"
		if refusal == allowanceRetired {
			message = "model allowance retired after 30 days of inactivity; start a new approved run"
		}
		modelError(w, 403, refusal, message)
		return
	}
	b.forward(w, r, body, charge, route)
}

func (b *broker) forward(w http.ResponseWriter, r *http.Request, body []byte, charge modelCharge, route string) {
	settled := false
	finish := func(usage *modelUsage) bool {
		settled = true
		return b.settle(charge, usage)
	}
	defer func() {
		if !settled {
			finish(nil)
		}
	}()
	upstream := modelAPI
	if route == openAIRoute {
		upstream = responsesAPI
	}
	if b.config.TestUpstream != "" {
		upstream = b.config.TestUpstream
	}
	up, err := http.NewRequestWithContext(r.Context(), http.MethodPost, upstream+r.RequestURI, bytes.NewReader(body))
	if err != nil {
		finish(nil)
		modelError(w, 502, "api_error", "model request failed")
		return
	}
	if route == openAIRoute {
		up.Header.Set("Authorization", "Bearer "+b.keys[route])
	} else {
		for _, header := range []string{"Anthropic-Version", "Anthropic-Beta"} {
			for _, v := range r.Header.Values(header) {
				up.Header.Add(header, v)
			}
		}
		up.Header.Set("x-api-key", b.keys[route])
	}
	up.Header.Set("Content-Type", "application/json")
	resp, err := b.client.Do(up)
	if err != nil {
		finish(nil)
		modelError(w, 502, "api_error", "model request failed")
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		finish(nil)
		status := resp.StatusCode
		if status < 400 || status > 599 {
			status = 502
		}
		modelError(w, status, "api_error", "upstream model request failed")
		return
	}
	b.reply(w, resp, finish, route == openAIRoute)
}
