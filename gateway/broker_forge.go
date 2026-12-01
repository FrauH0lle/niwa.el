package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
)

const (
	forgeRoute = "/v1/forge/operations"
	forgeKind  = "pr_update"
	forgeLimit = 256 << 10
	forgeTTL   = 5 * time.Minute
)

var (
	forgeBranchName = regexp.MustCompile(`^niwa/[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$`)
	forgeHead       = regexp.MustCompile(`^[0-9a-f]{40}$`)
)

type forgeConfig struct {
	Socket       string                     `json:"socket"`
	PATFile      string                     `json:"pat_file"`
	AppID        int64                      `json:"app_id"`
	AppKeyFile   string                     `json:"app_key_file"`
	TestUpstream string                     `json:"test_upstream"`
	Repositories map[string]forgeRepository `json:"repositories"`
}

type forgeRepository struct {
	Fork       string   `json:"fork"`
	AgentID    int64    `json:"agent_id"`
	Base       string   `json:"base"`
	Branches   []string `json:"branches"`
	Operations []string `json:"operations"`
}

type forgeBroker struct {
	broker    *broker
	testMode  bool
	pat       string
	app       *forgeApp
	client    http.Client
	ledger    string
	receipts  string
	mu        sync.Mutex
	nextPrune time.Time
}

func openForge(ctx context.Context, b *broker, inbox string, testMode bool, shared []string) (*forgeBroker, func(), error) {
	c := b.config.Forge
	if !testMode || !brokerLoopbackOrigin(c.TestUpstream) {
		return nil, nil, errors.New("forge requires -test-mode and a loopback HTTP test_upstream")
	}
	dir := filepath.Dir(c.Socket)
	modelDir, err := resolveInbox(filepath.Dir(b.config.Socket))
	forgeDir, dirErr := resolveInbox(dir)
	if !filepath.IsAbs(c.Socket) || err != nil || dirErr != nil ||
		pathInside(modelDir, forgeDir) || pathInside(forgeDir, modelDir) || !brokerOwnedDir(dir, 0022) {
		return nil, nil, errors.New("forge requires absolute paths and a protected socket directory separate from the model socket")
	}
	if len(c.Repositories) == 0 {
		return nil, nil, errors.New("forge requires a static repository policy")
	}
	hasApp := c.AppID != 0 || c.AppKeyFile != ""
	needsPAT := false
	for repo, p := range c.Repositories {
		if !validRepository(repo) || repo != strings.ToLower(repo) {
			return nil, nil, errors.New("invalid forge repository policy")
		}
		if len(p.Operations) == 0 && hasApp {
			continue
		}
		needsPAT = true
		if !validRepository(p.Fork) ||
			strings.EqualFold(repo, p.Fork) || p.AgentID <= 0 || p.Base == "" || len(p.Branches) == 0 ||
			len(p.Operations) == 0 || slices.ContainsFunc(p.Operations, func(kind string) bool {
			return kind != forgeKind && kind != forgePush
		}) {
			return nil, nil, errors.New("invalid forge repository policy")
		}
		for _, pattern := range p.Branches {
			if _, err := path.Match(pattern, ""); err != nil {
				return nil, nil, errors.New("invalid forge branch pattern")
			}
		}
	}
	var pat string
	if needsPAT || c.PATFile != "" {
		if !filepath.IsAbs(c.PATFile) {
			return nil, nil, errors.New("forge propose operations require an absolute pat_file path")
		}
		pat, err = readBrokerCredential(c.PATFile, "forge PAT", shared...)
		if err != nil {
			return nil, nil, err
		}
		if pat == b.key || strings.Contains(c.Socket, pat) || strings.Contains(b.config.Socket, pat) ||
			strings.IndexFunc(pat, func(c rune) bool { return c <= ' ' || c >= 127 }) >= 0 {
			return nil, nil, errors.New("invalid or shared broker credential material")
		}
	}
	if strings.Contains(c.Socket, b.key) {
		return nil, nil, errors.New("invalid or shared broker credential material")
	}
	f := &forgeBroker{broker: b, testMode: testMode, pat: pat, client: *b.client,
		ledger: filepath.Join(inbox, ".gateway"), receipts: filepath.Join(filepath.Dir(inbox), "forge-receipts")}
	if hasApp {
		f.app, err = loadForgeApp(c, b, shared)
		if err != nil {
			return nil, nil, err
		}
	}
	f.client.Timeout = 10 * time.Second
	if err := os.MkdirAll(f.receipts, 0750); err != nil || !brokerOwnedDir(f.receipts, 0022) {
		return nil, nil, errors.New("forge receipts require a protected gateway-owned directory")
	}
	listener, err := listenBrokerSocket(c.Socket, 0660)
	if err != nil {
		return nil, nil, err
	}
	server := brokerServer(ctx, f)
	go server.Serve(listener)
	return f, func() {
		listener.Close()
		server.Shutdown(context.Background())
	}, nil
}

type forgeScope struct {
	Repository string   `json:"repository"`
	Thread     string   `json:"thread"`
	Operations []string `json:"operations"`
	Branch     string   `json:"branch"`
	Head       string   `json:"head"`
	Lease      string   `json:"lease"`
}

type forgeGrant struct {
	runGrant
	Model json.RawMessage `json:"model"`
	Limit json.RawMessage `json:"limit"`
	Forge forgeScope      `json:"forge"`
}

type forgeText struct {
	Title string  `json:"title"`
	Body  *string `json:"body"`
}

func (t forgeText) valid() bool { return t.Title != "" && t.Body != nil }
func (t forgeText) same(other forgeText) bool {
	return t.valid() && other.valid() && t.Title == other.Title && *t.Body == *other.Body
}

type forgeOperation struct {
	Schema      int       `json:"schema"`
	ID          string    `json:"operation_id"`
	Kind        string    `json:"kind"`
	Repository  string    `json:"repository"`
	Thread      string    `json:"thread"`
	Branch      string    `json:"branch"`
	Head        string    `json:"head"`
	PullRequest int64     `json:"pull_request,omitempty"`
	Previous    forgeText `json:"previous,omitzero"`
	Approved    forgeText `json:"approved,omitzero"`
	Fork        string    `json:"fork,omitempty"`
	Lease       string    `json:"lease,omitempty"`
}

func (o *forgeOperation) UnmarshalJSON(data []byte) error {
	var fields brokerObject
	invalid := errors.New("invalid forge operation")
	if json.Unmarshal(data, &fields) != nil {
		return invalid
	}
	keys := []string{"schema", "operation_id", "kind", "repository", "thread", "branch", "head"}
	switch fields.text("kind") {
	case forgeKind:
		keys = append(keys, "pull_request", "previous", "approved")
		for _, key := range []string{"previous", "approved"} {
			var text brokerObject
			if json.Unmarshal(fields[key], &text) != nil || len(text) != 2 || text["title"] == nil || text["body"] == nil {
				return invalid
			}
		}
	case forgePush:
		keys = append(keys, "fork", "lease")
	default:
		return invalid
	}
	if len(fields) != len(keys) {
		return invalid
	}
	for _, key := range keys {
		if fields[key] == nil {
			return invalid
		}
	}
	type operation forgeOperation
	return json.Unmarshal(data, (*operation)(o))
}

func (o forgeOperation) valid() bool {
	if o.Schema != schema || !allowanceName.MatchString(o.ID) || !validRepository(o.Repository) ||
		o.Thread == "" || len(o.Thread) > 512 || strings.ContainsAny(o.Thread, "\r\n\x00") ||
		len(o.Branch) > 512 || !forgeBranchName.MatchString(o.Branch) || !forgeHead.MatchString(o.Head) {
		return false
	}
	switch o.Kind {
	case forgeKind:
		return o.PullRequest > 0 && o.Previous.valid() && o.Approved.valid()
	case forgePush:
		return validRepository(o.Fork) && forgeHead.MatchString(o.Lease) && o.Head != gitZero && o.Head != o.Lease
	default:
		return false
	}
}

func (f *forgeBroker) grantScope(nonce string) (forgeScope, bool) {
	var g forgeGrant
	now := f.broker.now()
	if !f.broker.readGrant(nonce, &g) || !g.live(now) || g.ExpiresAt.After(now.Add(forgeTTL)) ||
		!slices.Equal(g.Routes, []string{"forge"}) || g.Model != nil || g.Limit != nil {
		return forgeScope{}, false
	}
	return g.Forge, true
}

func (f *forgeBroker) allows(nonce string, o forgeOperation) bool {
	s, ok := f.grantScope(nonce)
	if !ok || (o.Kind == forgePush && (s.Lease != o.Lease || s.Branch != o.Branch || s.Head != o.Head)) {
		return false
	}
	return strings.EqualFold(s.Repository, o.Repository) && s.Thread == o.Thread && slices.Contains(s.Operations, o.Kind) &&
		(s.Branch != "" || s.Head != "") && (s.Branch == "" || s.Branch == o.Branch) && (s.Head == "" || s.Head == o.Head)
}

func (f *forgeBroker) permits(o forgeOperation) bool {
	p := f.broker.config.Forge.Repositories[o.Repository]
	return (o.Kind != forgePush || p.Fork == o.Fork) && slices.Contains(p.Operations, o.Kind) && slices.ContainsFunc(p.Branches, func(pattern string) bool {
		match, _ := path.Match(pattern, o.Branch)
		return match
	})
}

func (f *forgeBroker) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if f.servePush(w, r) {
		return
	}
	if r.Method == http.MethodPost && r.RequestURI == forgeAppCheckRoute {
		f.serveAppCheck(w, r)
		return
	}
	if r.Method != http.MethodPost || r.RequestURI != forgeRoute {
		modelError(w, 403, "permission_error", "forge route not allowed")
		return
	}
	// shortcut: fake-only PR PATCH until the forge can enforce the reviewed text precondition.
	if !f.testMode || !brokerLoopbackOrigin(f.broker.config.Forge.TestUpstream) {
		modelError(w, 403, "permission_error", "automatic PR text updates require a forge-enforced write precondition")
		return
	}
	var o forgeOperation
	if readBoundedJSON(r.Body, forgeLimit, &o) != nil || o.Kind != forgeKind || !o.valid() {
		modelError(w, 400, "invalid_request_error", "invalid forge operation")
		return
	}
	o.Repository = strings.ToLower(o.Repository)
	content, ok := f.operationContent(o)
	if !ok {
		modelError(w, 400, "invalid_request_error", "invalid forge operation")
		return
	}
	nonce := r.Header.Get("X-Niwa-Run")
	if len(r.Header.Values("X-Niwa-Run")) != 1 || !f.permits(o) || !f.allows(nonce, o) {
		modelError(w, 403, "permission_error", "forge operation not authorized")
		return
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if r.Context().Err() != nil || !f.allows(nonce, o) {
		modelError(w, 403, "permission_error", "forge operation not authorized")
		return
	}
	receipt, refusal := f.perform(r.Context(), nonce, o, content, f.patchPR)
	writeForgeResult(w, receipt, refusal)
}

func (f *forgeBroker) operationContent(o forgeOperation) ([]byte, bool) {
	content, _ := json.Marshal(o)
	return content, len(content) <= forgeLimit && (f.pat == "" || !bytes.Contains(content, jsonStringContents(f.pat))) &&
		!bytes.Contains(content, jsonStringContents(f.broker.key))
}

func writeForgeResult(w http.ResponseWriter, receipt forgeReceipt, refusal string) {
	switch refusal {
	case "":
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(receipt)
	case "operation_conflict", "thread_held":
		modelError(w, 409, refusal, "forge operation conflicts with the operation ledger")
	case "permission_error":
		modelError(w, 403, refusal, "forge operation not authorized")
	case "operation_not_found":
		modelError(w, 404, refusal, "forge operation has no recorded intent")
	default:
		modelError(w, 503, "forge_unavailable", "cannot verify durable forge operation state")
	}
}

type forgePR struct {
	forgeText
	Number int64              `json:"number"`
	State  string             `json:"state"`
	User   struct{ ID int64 } `json:"user"`
	Head   forgePRRef         `json:"head"`
	Base   forgePRRef         `json:"base"`
}

type forgePRRef struct {
	Ref  string `json:"ref"`
	SHA  string `json:"sha"`
	Repo struct {
		Name string `json:"full_name"`
	} `json:"repo"`
}

func (f *forgeBroker) upstream(ctx context.Context, o forgeOperation, method string, body []byte) (*http.Response, error) {
	return f.github(ctx, f.pat, method, fmt.Sprintf("/repos/%s/pulls/%d", o.Repository, o.PullRequest), body)
}

func (f *forgeBroker) github(ctx context.Context, token, method, path string, body []byte) (*http.Response, error) {
	u := f.broker.config.Forge.TestUpstream + path
	r, err := http.NewRequestWithContext(ctx, method, u, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	r.Header.Set("Authorization", "Bearer "+token)
	r.Header.Set("Accept", "application/vnd.github+json")
	r.Header.Set("X-GitHub-Api-Version", "2022-11-28")
	if body != nil {
		r.Header.Set("Content-Type", "application/json")
	}
	return f.client.Do(r)
}

func (f *forgeBroker) observe(ctx context.Context, o forgeOperation) string {
	if o.Kind == forgePush {
		switch f.pushRef(ctx, o) {
		case o.Head:
			return forgeDone
		case o.Lease:
			return forgeNotDone
		default:
			return forgeUnknown
		}
	}
	r, err := f.upstream(ctx, o, http.MethodGet, nil)
	if err != nil {
		return forgeUnknown
	}
	defer r.Body.Close()
	var pr forgePR
	p := f.broker.config.Forge.Repositories[o.Repository]
	if r.StatusCode != 200 || readBoundedJSON(r.Body, 1<<20, &pr) != nil ||
		pr.Number != o.PullRequest || pr.State != "open" || pr.User.ID != p.AgentID ||
		pr.Head.Ref != o.Branch || pr.Head.SHA != o.Head || !strings.EqualFold(pr.Head.Repo.Name, p.Fork) ||
		pr.Base.Ref != p.Base || !strings.EqualFold(pr.Base.Repo.Name, o.Repository) {
		return forgeUnknown
	}
	if pr.forgeText.same(o.Approved) {
		return forgeDone
	}
	if pr.forgeText.same(o.Previous) {
		return forgeNotDone
	}
	return forgeUnknown
}

func (f *forgeBroker) patchPR(ctx context.Context, o forgeOperation) bool {
	payload, _ := json.Marshal(o.Approved)
	response, err := f.upstream(context.WithoutCancel(ctx), o, http.MethodPatch, payload)
	if err != nil {
		return false
	}
	response.Body.Close()
	return forgeHTTPRejection(response.StatusCode)
}

func forgeHTTPRejection(status int) bool {
	switch status {
	case 400, 401, 403, 404, 422:
		return true
	default:
		return false
	}
}
