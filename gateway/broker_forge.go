package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	forgeRoute        = "/v1/forge/operations"
	forgeReceiptRoute = "/v1/forge/receipt"
	forgeKind         = "pr_update"
	forgeLimit        = 256 << 10
	forgeTTL          = 5 * time.Minute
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
	Instances    map[string]forgeInstance   `json:"instances,omitempty"`
	// RestoreGitHubCollisions restores an overwritten PR edit from GitHub's edit history.
	// Enable it only after the E10 live check confirms UserContentEdit.diff is the full body.
	RestoreGitHubCollisions bool `json:"restore_github_collisions,omitempty"`
}

// forgeInstance is a GitLab source's propose credential and policy, and its per-project merge and operate
// credentials; its URL and CA come from the source.
type forgeInstance struct {
	TokenFile       string                     `json:"token_file,omitempty"`
	Repositories    map[string]forgeRepository `json:"repositories,omitempty"`
	ApplyTokenFiles map[string]string          `json:"apply_token_files,omitempty"`
}

type forgeRepository struct {
	Fork       string   `json:"fork"`
	AgentID    int64    `json:"agent_id"`
	Base       string   `json:"base"`
	Branches   []string `json:"branches"`
	Operations []string `json:"operations"`
}

type forgeBroker struct {
	forgeEndpoint
	broker    *broker
	pat       string
	adapter   forgeAdapter
	gitlab    map[string]*gitlabForge
	owners    atomic.Pointer[ownerDevices]
	ledger    string
	receipts  string
	mu        sync.Mutex
	nextPrune time.Time
}

// forgeEndpoint is the configured forge's origins and the one client the broker and its adapter share.
type forgeEndpoint struct {
	client   http.Client
	api, git string
}

func (e *forgeEndpoint) endpoint() *forgeEndpoint { return e }

// forgeProposer is one forge kind's propose requests, evidence reads and credential check.
// The broker core keeps operations, grants, ledger, receipts and push inspection.
type forgeProposer interface {
	endpoint() *forgeEndpoint
	check(ctx context.Context, repo string, p forgeRepository) map[string]any
	// ref returns the branch head, gitZero when absent, or "" when unverifiable.
	ref(ctx context.Context, repo, branch string) string
	receivePack(ctx context.Context, fork string, body io.Reader) (*http.Request, error)
	readPR(ctx context.Context, repo string, number int64) (*forgePR, int)
	branchPR(ctx context.Context, repo, fork, branch string) (*forgePR, bool)
	// openPR reports whether the write is known not to have landed.
	openPR(ctx context.Context, o forgeOperation) bool
	// updatePR returns forgeRejected when the write is known not to have landed, forgeCollision when
	// an unapproved edit collided and its text is in place, forgeUnknown when that is unverifiable, or "".
	updatePR(ctx context.Context, o forgeOperation) string
	// createFork reports whether fork creation is known not to have landed; forkState observes it.
	createFork(ctx context.Context, o forgeOperation) bool
	forkState(ctx context.Context, repo string, p forgeRepository) string
}

// forgeAdapter adds the apply and operate writes to the propose operations.
type forgeAdapter interface {
	forgeProposer
	// Apply and operate use a write credential scoped to one repository and operation kind.
	writeConfigured() bool
	withWriteToken(ctx context.Context, repo, kind string, use func(token string) error) error
	// checkMerge refuses a merge target the credential could also push to; GitHub checks at token minting.
	checkMerge(ctx context.Context, token string, o forgeOperation) error
	readMerge(ctx context.Context, token string, o forgeOperation) (mergePull, bool)
	merge(ctx context.Context, token string, o forgeOperation) string
	// dispatchActor is the account the forge records as the dispatch's creator, or "" when unverifiable.
	dispatchActor(ctx context.Context, token string) string
	checkWorkflow(ctx context.Context, token, repo string, scope ownerWorkflowScope) error
	sendDispatch(ctx context.Context, token string, e *forgeEntry)
	observeDispatch(ctx context.Context, token string, e *forgeEntry)
}

func openForge(ctx context.Context, b *broker, inbox, state string, testMode bool, shared []string) (*forgeBroker, func(), error) {
	c := b.config.Forge
	var origin string
	if testMode || c.TestUpstream != "" {
		if !testMode || !brokerLoopbackOrigin(c.TestUpstream) {
			return nil, nil, errors.New("forge test_upstream requires -test-mode and a loopback HTTP origin")
		}
		origin = c.TestUpstream
	}
	if b.config.Isolation != "container" && b.config.Isolation != "separate_user" {
		// Emacs can read a same-user gateway's files, so it keeps its own publisher and no forge credential.
		return nil, nil, errors.New("forge requires an isolated gateway (container or separate_user)")
	}
	dir := filepath.Dir(c.Socket)
	modelDir, err := resolveInbox(filepath.Dir(b.config.Socket))
	forgeDir, dirErr := resolveInbox(dir)
	if !filepath.IsAbs(c.Socket) || err != nil || dirErr != nil ||
		pathInside(modelDir, forgeDir) || pathInside(forgeDir, modelDir) || !brokerOwnedDir(dir, 0022) {
		return nil, nil, errors.New("forge requires absolute paths and a protected socket directory separate from the model socket")
	}
	if len(c.Repositories) == 0 && len(c.Instances) == 0 {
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
		if err := p.validPropose(repo, validRepository); err != nil {
			return nil, nil, err
		}
	}
	var pat string
	if needsPAT || c.PATFile != "" {
		if !filepath.IsAbs(c.PATFile) {
			return nil, nil, errors.New("forge propose operations require an absolute pat_file path")
		}
		pat, err = readForgeCredential(b, c.PATFile, "forge PAT", shared)
		if err != nil {
			return nil, nil, err
		}
	}
	if b.containsModelKey([]byte(c.Socket)) {
		return nil, nil, errors.New("invalid or shared broker credential material")
	}
	f := &forgeBroker{broker: b, pat: pat, forgeEndpoint: forgeEndpoint{client: *b.client, api: origin, git: origin},
		ledger: state, receipts: filepath.Join(filepath.Dir(inbox), "forge-receipts")}
	f.client.Timeout = 10 * time.Second
	if f.adapter, err = newGitHubForge(b, &f.forgeEndpoint, pat, hasApp, shared); err != nil {
		return nil, nil, err
	}
	if f.gitlab, err = openGitLabForges(b, c.Instances, shared, pat); err != nil {
		return nil, nil, err
	}
	if err := os.MkdirAll(f.receipts, 0750); err != nil || !brokerOwnedDir(f.receipts, 0022) {
		return nil, nil, errors.New("forge receipts require a protected gateway-owned directory")
	}
	if err := f.restoreDispatchReceipts(); err != nil {
		return nil, nil, errors.New("cannot restore dispatch receipts")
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

func (p forgeRepository) validPropose(repo string, validRepo func(string) bool) error {
	if !validRepo(p.Fork) ||
		strings.EqualFold(repo, p.Fork) || p.AgentID <= 0 || p.Base == "" || len(p.Branches) == 0 ||
		len(p.Operations) == 0 || slices.ContainsFunc(p.Operations, func(kind string) bool {
		return kind != forgeKind && kind != forgePush && kind != forgeOpen
	}) {
		return errors.New("invalid forge repository policy")
	}
	for _, pattern := range p.Branches {
		if _, err := path.Match(pattern, ""); err != nil {
			return errors.New("invalid forge branch pattern")
		}
	}
	return nil
}

func readForgeCredential(b *broker, file, label string, shared []string) (string, error) {
	token, err := readBrokerCredential(file, label, shared...)
	if err != nil {
		return "", err
	}
	if b.isModelKey(token) || strings.Contains(b.config.Forge.Socket, token) || strings.Contains(b.config.Socket, token) ||
		strings.IndexFunc(token, func(c rune) bool { return c <= ' ' || c >= 127 }) >= 0 {
		return "", errors.New("invalid or shared broker credential material")
	}
	return token, nil
}

// tokens lists every forge credential the broker holds, for scrubbing and distinctness checks.
func (f *forgeBroker) tokens() []string {
	var tokens []string
	if f.pat != "" {
		tokens = append(tokens, f.pat)
	}
	for _, g := range f.gitlab {
		if g.token != "" {
			tokens = append(tokens, g.token)
		}
		for _, token := range g.apply {
			tokens = append(tokens, token)
		}
	}
	return tokens
}

// proposer resolves an operation's instance to its adapter and repository policy; absence means github.
func (f *forgeBroker) proposer(instance, repo string) (forgeProposer, forgeRepository, bool) {
	if instance == "" {
		p, ok := f.broker.config.Forge.Repositories[repo]
		return f.adapter, p, ok
	}
	g := f.gitlab[instance]
	if g == nil {
		return nil, forgeRepository{}, false
	}
	p, ok := g.repos[repo]
	return g, p, ok
}

// applier resolves an instance to the adapter holding its merge and operate credentials; absence means github.
func (f *forgeBroker) applier(instance string) forgeAdapter {
	if instance == "" {
		return f.adapter
	}
	if g := f.gitlab[instance]; g != nil {
		return g
	}
	return nil
}

// applyConfigured reports whether repo has a merge and operate policy on instance.
func (f *forgeBroker) applyConfigured(instance, repo string) bool {
	if instance == "" {
		_, ok := f.broker.config.Forge.Repositories[repo]
		return ok
	}
	g := f.gitlab[instance]
	return g != nil && g.apply[repo] != ""
}

// boundTo reports whether signed p names instance and the base URL the gateway resolves it to.
func (f *forgeBroker) boundTo(p ownerApproval, instance string) bool {
	signed, base, ok := p.forgeBinding()
	return ok && signed == instance && base == f.destination(instance)
}

// destination is the resolved base URL a ledger entry is bound to; empty for github's unchanged entries.
func (f *forgeBroker) destination(instance string) string {
	if g := f.gitlab[instance]; g != nil {
		return g.base
	}
	return ""
}

type forgeScope struct {
	Instance       string   `json:"instance,omitempty"`
	Destination    string   `json:"destination,omitempty"` // the base URL Emacs approved for instance
	Repository     string   `json:"repository"`
	Thread         string   `json:"thread"`
	Operations     []string `json:"operations"`
	Branch         string   `json:"branch"`
	Head           string   `json:"head"`
	Lease          string   `json:"lease"`
	MandateID      string   `json:"mandate_id"`
	MandateVersion int64    `json:"mandate_version"`
	InboxEntryID   string   `json:"inbox_entry_id"`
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
	Schema      int                 `json:"schema"`
	ID          string              `json:"operation_id"`
	Kind        string              `json:"kind"`
	Instance    string              `json:"instance,omitempty"`
	Repository  string              `json:"repository"`
	Thread      string              `json:"thread"`
	Branch      string              `json:"branch"`
	Head        string              `json:"head"`
	PullRequest int64               `json:"pull_request,omitempty"`
	Previous    forgeText           `json:"previous,omitzero"`
	Approved    forgeText           `json:"approved,omitzero"`
	Fork        string              `json:"fork,omitempty"`
	Lease       string              `json:"lease,omitempty"`
	Base        string              `json:"base,omitempty"`
	Method      string              `json:"method,omitempty"`
	Author      string              `json:"author,omitempty"`
	Dispatch    *ownerWorkflowScope `json:"dispatch,omitempty"`
}

func (o *forgeOperation) UnmarshalJSON(data []byte) error {
	var fields brokerObject
	invalid := errors.New("invalid forge operation")
	if json.Unmarshal(data, &fields) != nil {
		return invalid
	}
	keys := []string{"schema", "operation_id", "kind", "repository", "thread", "branch", "head"}
	texts := []string{"approved"}
	switch fields.text("kind") {
	case forgeKind:
		keys = append(keys, "pull_request", "previous", "approved")
		texts = append(texts, "previous")
	case forgeOpen:
		keys = append(keys, "fork", "base", "approved")
	case forgePush:
		keys, texts = append(keys, "fork", "lease"), nil
	case forgeFork:
		keys, texts = append(keys, "fork"), nil
	case "merge":
		keys, texts = append(keys, "pull_request", "base", "method", "author"), nil
	case forgeDispatch:
		keys, texts = append(keys, "dispatch"), nil
	default:
		return invalid
	}
	for _, key := range texts {
		var text brokerObject
		if json.Unmarshal(fields[key], &text) != nil || len(text) != 2 || text["title"] == nil || text["body"] == nil {
			return invalid
		}
	}
	if len(fields) != len(keys) {
		// An instance's absence means github.
		if fields["instance"] == nil || fields.text("instance") == "" || len(fields) != len(keys)+1 {
			return invalid
		}
	}
	for _, key := range keys {
		if fields[key] == nil {
			return invalid
		}
	}
	type operation forgeOperation
	if fields.text("kind") == forgeDispatch {
		dec := json.NewDecoder(bytes.NewReader(data))
		dec.DisallowUnknownFields()
		dec.UseNumber()
		if dec.Decode((*operation)(o)) != nil || o.Dispatch == nil || !o.Dispatch.validFor(o.Instance != "", false) {
			return invalid
		}
		return nil
	}
	return json.Unmarshal(data, (*operation)(o))
}

func (o forgeOperation) valid() bool {
	if o.Kind == "merge" {
		return o.Schema == schema && allowanceName.MatchString(o.ID) && o.validRepo(o.Repository) &&
			mergeThread(o.Instance, o.Repository, o.PullRequest) == o.Thread && forgeHead.MatchString(o.Head) &&
			o.Branch == "" && o.PullRequest > 0 && validOwnerRef(o.Base) && validMergeAuthor(o.Instance, o.Author) &&
			validMergeMethod(o.Instance, o.Method)
	}
	if o.Schema != schema || !allowanceName.MatchString(o.ID) || !o.validRepo(o.Repository) ||
		o.Thread == "" || len(o.Thread) > 512 || strings.ContainsAny(o.Thread, "\r\n\x00") {
		return false
	}
	if o.Kind == forgeDispatch {
		return o.Dispatch != nil && o.Branch == "" && o.Head == "" && validForgeThread(o.Instance, o.Thread, o.Repository)
	}
	if len(o.Branch) > 512 || !forgeBranchName.MatchString(o.Branch) || !forgeHead.MatchString(o.Head) {
		return false
	}
	switch o.Kind {
	case forgeKind:
		return o.PullRequest > 0 && o.Previous.valid() && o.Approved.valid()
	case forgeOpen:
		return o.validRepo(o.Fork) && validForgeBase(o.Base) && o.Approved.valid()
	case forgePush:
		return o.validRepo(o.Fork) && forgeHead.MatchString(o.Lease) && o.Head != gitZero && o.Head != o.Lease
	case forgeFork:
		return o.validRepo(o.Fork) && o.Head != gitZero
	default:
		return false
	}
}

// validRepo checks a project path for the operation's forge kind; a named instance is GitLab.
func (o forgeOperation) validRepo(repo string) bool {
	if o.Instance == "" {
		return validRepository(repo)
	}
	return o.Instance != defaultSourceName && sourceName.MatchString(o.Instance) && validGitLabProject(repo)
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
	// The grant names the destination Emacs verified; a reconfigured instance cannot take the write.
	if !ok || s.Instance != o.Instance || s.Destination != f.destination(o.Instance) || (o.Kind == forgePush && s.Lease != o.Lease) ||
		((o.Kind == forgePush || o.Kind == forgeOpen || o.Kind == forgeFork) && (s.Branch != o.Branch || s.Head != o.Head)) {
		return false
	}
	if o.Kind == forgeDispatch {
		return strings.EqualFold(s.Repository, o.Repository) && s.Thread == o.Thread && slices.Equal(s.Operations, []string{forgeDispatch}) &&
			s.Branch == "" && s.Head == "" && s.Lease == ""
	}
	return strings.EqualFold(s.Repository, o.Repository) && s.Thread == o.Thread && slices.Contains(s.Operations, o.Kind) &&
		(s.Branch != "" || s.Head != "") && (s.Branch == "" || s.Branch == o.Branch) && (s.Head == "" || s.Head == o.Head)
}

func (f *forgeBroker) permits(o forgeOperation) bool {
	_, p, ok := f.proposer(o.Instance, o.Repository)
	return ok && (o.Kind == forgeKind || p.Fork == o.Fork) && (o.Kind != forgeOpen || p.Base == o.Base) &&
		(slices.Contains(p.Operations, o.Kind) || (o.Kind == forgeFork && slices.Contains(p.Operations, forgePush))) &&
		p.branchAllowed(o.Branch)
}

func (p forgeRepository) branchAllowed(branch string) bool {
	return forgeBranchName.MatchString(branch) && slices.ContainsFunc(p.Branches, func(pattern string) bool {
		match, _ := path.Match(pattern, branch)
		return match
	})
}

func (f *forgeBroker) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method == http.MethodPost && r.RequestURI == forgeMergeRoute {
		f.serveMerge(w, r)
		return
	}
	if r.Method == http.MethodPost && r.RequestURI == forgeDispatchRoute {
		f.serveDispatch(w, r)
		return
	}
	if f.servePush(w, r) {
		return
	}
	if r.Method == http.MethodPost && r.RequestURI == forgeAppCheckRoute {
		f.serveAppCheck(w, r)
		return
	}
	if r.Method == http.MethodPost && r.RequestURI == forgeReadRoute {
		f.serveRead(w, r)
		return
	}
	if r.Method != http.MethodPost || (r.RequestURI != forgeRoute && r.RequestURI != forgeReceiptRoute) {
		modelError(w, 403, "permission_error", "forge route not allowed")
		return
	}
	var o forgeOperation
	if readBoundedJSON(r.Body, forgeLimit, &o) != nil || (o.Kind != forgeKind && o.Kind != forgeOpen && o.Kind != forgeFork) || !o.valid() {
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
	var send func(context.Context, forgeOperation) string // the receipt route only recovers recorded intent
	if r.RequestURI == forgeRoute {
		a, _, _ := f.proposer(o.Instance, o.Repository)
		send = a.updatePR
		if o.Kind == forgeOpen {
			send = knownNotSent(a.openPR)
		}
		if o.Kind == forgeFork {
			send = knownNotSent(a.createFork)
		}
	}
	receipt, refusal := f.perform(r.Context(), nonce, o, content, send)
	writeForgeResult(w, receipt, refusal)
}

func (f *forgeBroker) operationContent(o forgeOperation) ([]byte, bool) {
	content, _ := json.Marshal(o)
	for _, token := range f.tokens() {
		if bytes.Contains(content, jsonStringContents(token)) {
			return nil, false
		}
	}
	return content, len(content) <= forgeLimit && !f.broker.containsModelKey(content)
}

func writeForgeResult(w http.ResponseWriter, receipt forgeReceipt, refusal string) {
	switch refusal {
	case "":
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(receipt)
	case "operation_conflict", "thread_held":
		modelError(w, 409, refusal, "forge operation conflicts with the operation ledger")
	case "head_changed":
		modelError(w, 409, refusal, "pull request head no longer matches the signed head")
	case "permission_error":
		modelError(w, 403, refusal, "forge operation not authorized")
	case approvalRequired:
		modelError(w, 403, refusal, "forge operation requires a one-call approval")
	case "operation_not_found":
		modelError(w, 404, refusal, "forge operation has no recorded intent")
	default:
		modelError(w, 503, "forge_unavailable", "cannot verify durable forge operation state")
	}
}

// forgePR is the forge-neutral view of a change request; its JSON is the read route's contract.
type forgePR struct {
	forgeText
	Number int64  `json:"number"`
	State  string `json:"state"`
	User   struct {
		ID int64 `json:"id"`
	} `json:"user"`
	Head           forgePRRef `json:"head"`
	Base           forgePRRef `json:"base"`
	HTMLURL        string     `json:"html_url"`
	Merged         *bool      `json:"merged,omitempty"` // absent from PR listings
	MergeCommitSHA *string    `json:"merge_commit_sha"`
	ClosedAt       *string    `json:"closed_at"`
	MergedAt       *string    `json:"merged_at"`
}

type forgePRRef struct {
	Ref  string `json:"ref"`
	SHA  string `json:"sha"`
	Repo struct {
		Name string `json:"full_name"`
	} `json:"repo"`
}

func (f *forgeBroker) observe(ctx context.Context, o forgeOperation) string {
	a, _, ok := f.proposer(o.Instance, o.Repository)
	if !ok {
		return forgeUnknown
	}
	if o.Kind == forgePush {
		switch a.ref(ctx, o.Fork, o.Branch) {
		case o.Head:
			return forgeDone
		case o.Lease:
			return forgeNotDone
		default:
			return forgeUnknown
		}
	}
	if o.Kind == forgeOpen {
		return f.observeOpen(ctx, a, o)
	}
	if o.Kind == forgeFork {
		return f.observeFork(ctx, a, o)
	}
	pr, status := a.readPR(ctx, o.Repository, o.PullRequest)
	if status != 200 || !f.openAt(*pr, o) {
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

// openAt reports whether pr is the agent's open PR from its fork branch at o's head into the configured base.
func (f *forgeBroker) openAt(pr forgePR, o forgeOperation) bool {
	_, p, ok := f.proposer(o.Instance, o.Repository)
	return ok && pr.State == "open" && pr.User.ID == p.AgentID &&
		pr.Head.Ref == o.Branch && pr.Head.SHA == o.Head && strings.EqualFold(pr.Head.Repo.Name, p.Fork) &&
		pr.Base.Ref == p.Base && strings.EqualFold(pr.Base.Repo.Name, o.Repository)
}

func forgeHTTPRejection(status int) bool {
	switch status {
	case 400, 401, 403, 404, 422:
		return true
	default:
		return false
	}
}
