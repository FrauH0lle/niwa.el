package main

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const (
	pushTestRoute  = "/v1/forge/git"
	pushTestBranch = "niwa/a/assignment/issue-12"
	pushTestRef    = "refs/heads/" + pushTestBranch
)

type forgePushFixture struct {
	c                       brokerConfig
	inbox                   string
	client                  *http.Client
	remote, source, receive string
	base, lease, head       string
	posts, attempts         atomic.Int32
}

func pushTestGit(t *testing.T, dir string, args ...string) string {
	t.Helper()
	data, err := pushTestGitOutput(dir, args...)
	if err != nil {
		t.Fatalf("git %v: %v\n%s", args, err, data)
	}
	return strings.TrimSpace(string(data))
}

func pushTestGitOutput(dir string, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "git", append([]string{"-c", "core.hooksPath=/dev/null", "-c", "http.proxy="}, args...)...)
	cmd.Dir = dir
	cmd.Env = append(os.Environ(), "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_TERMINAL_PROMPT=0")
	return cmd.CombinedOutput()
}

func newForgePushFixture(t *testing.T, intercept func(http.ResponseWriter, *http.Request) bool) *forgePushFixture {
	t.Helper()
	dir := t.TempDir()
	f := &forgePushFixture{source: filepath.Join(dir, "source"), receive: filepath.Join(dir, "receive.git")}
	pushTestGit(t, dir, "init", "--object-format=sha1", "--initial-branch=main", f.source)
	f.base = f.commit(t, "base", []byte("base"))
	f.lease = f.commit(t, "lease", []byte("lease"))
	pushTestGit(t, dir, "clone", "--bare", f.source, f.receive)
	pushTestGit(t, f.receive, "update-ref", pushTestRef, f.lease)
	f.head = f.commit(t, "approved", []byte("approved"))
	upstream := f.upstream(t)
	f.c, f.inbox = forgeTestConfig(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			f.posts.Add(1)
		}
		if intercept == nil || !intercept(w, r) {
			upstream(w, r)
		}
	})
	p := f.c.Forge.Repositories["owner/project"]
	p.Operations = append(p.Operations, "push")
	f.c.Forge.Repositories["owner/project"] = p
	f.grant(t, f.lease)
	f.client = brokerClient(t, f.c.Forge.Socket)
	// Git uses HTTP; this test-only adapter dials the actual forge Unix socket.
	proxy := httputil.NewSingleHostReverseProxy(&url.URL{Scheme: "http", Host: "forge"})
	proxy.Transport = f.client.Transport
	proxy.ErrorLog = log.New(io.Discard, "", 0) // The crash test deliberately loses the socket.
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost {
			f.attempts.Add(1)
		}
		proxy.ServeHTTP(w, r)
	}))
	t.Cleanup(server.Close)
	f.remote = server.URL + pushTestRoute
	return f
}

func (f *forgePushFixture) commit(t *testing.T, message string, data []byte) string {
	t.Helper()
	if err := os.WriteFile(filepath.Join(f.source, "change"), data, 0644); err != nil {
		t.Fatal(err)
	}
	pushTestGit(t, f.source, "add", "change")
	pushTestGit(t, f.source, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-m", message)
	return pushTestGit(t, f.source, "rev-parse", "HEAD")
}

func (f *forgePushFixture) grant(t *testing.T, lease string) {
	t.Helper()
	grant := strings.NewReplacer("fedcba9876543210fedcba9876543210fedcba98", lease,
		"0123456789abcdef0123456789abcdef01234567", f.head).Replace(string(forgeGolden(t, "forge-push-grant")))
	if err := os.WriteFile(grantPath(f.inbox, fakeNonce), []byte(grant), 0640); err != nil {
		t.Fatal(err)
	}
}

func (f *forgePushFixture) upstream(t *testing.T) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-Niwa-Run") != "" || r.Header.Get("X-Niwa-Operation") != "" {
			t.Error("caller authorization reached upstream")
		}
		switch r.Method + " " + r.URL.Path {
		case "GET /repos/agent/project/git/matching-refs/heads/" + pushTestBranch:
			if r.Header.Get("Authorization") != "Bearer "+fakeForgePAT {
				t.Error("git ref lookup missing broker authorization")
			}
			refs := pushTestGit(t, f.receive, "for-each-ref", "--format=%(objectname)", pushTestRef)
			if refs == "" {
				io.WriteString(w, "[]")
			} else {
				json.NewEncoder(w).Encode([]any{map[string]any{"ref": pushTestRef, "object": map[string]string{"sha": refs, "type": "commit"}}})
			}
		case "POST /agent/project.git/git-receive-pack":
			if user, pat, ok := r.BasicAuth(); !ok || user != "agent" || pat != fakeForgePAT {
				t.Error("git receive-pack missing broker authorization")
			}
			w.Header().Set("Content-Type", "application/x-git-receive-pack-result")
			cmd := exec.CommandContext(r.Context(), "git", "-c", "core.hooksPath=/dev/null", "receive-pack", "--stateless-rpc", f.receive)
			cmd.Stdin, cmd.Stdout = r.Body, w
			if err := cmd.Run(); err != nil {
				t.Errorf("receive-pack: %v", err)
			}
		default:
			t.Errorf("unexpected upstream request: %s %s", r.Method, r.URL.Path)
			w.WriteHeader(404)
		}
	}
}

func (f *forgePushFixture) push(id, lease string, specs ...string) ([]byte, error) {
	return pushTestGitOutput(f.source, append([]string{
		"-c", "http.extraHeader=X-Niwa-Run: " + fakeNonce, "-c", "http.extraHeader=X-Niwa-Operation: " + id,
		"push", "--force-with-lease=" + pushTestRef + ":" + lease, f.remote,
	}, specs...)...)
}

func (f *forgePushFixture) receipt(t *testing.T, id string) (int, forgeReceipt) {
	t.Helper()
	r, err := http.NewRequest(http.MethodGet, "http://forge"+pushTestRoute+"/receipt", nil)
	if err != nil {
		t.Fatal(err)
	}
	r.Header.Set("X-Niwa-Run", fakeNonce)
	r.Header.Set("X-Niwa-Operation", id)
	response, err := f.client.Do(r)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if response.Header.Get("Cache-Control") != "no-store" {
		t.Fatal("forge receipts must not be cached")
	}
	var got forgeReceipt
	if response.StatusCode == 200 {
		if err := json.NewDecoder(response.Body).Decode(&got); err != nil || got.ID != id || got.Kind != "push" || got.Repository != "owner/project" {
			t.Fatalf("invalid receipt: %+v (%v)", got, err)
		}
	}
	return response.StatusCode, got
}

func TestForgePushApprovedCommitLands(t *testing.T) {
	f := newForgePushFixture(t, nil)
	startTestBroker(t, f.c, f.inbox, forgeClock)
	if data, err := f.push("test-push", f.lease, f.head+":"+pushTestRef); err != nil {
		t.Fatalf("git push: %v\n%s", err, data)
	}
	if refs := pushTestGit(t, f.receive, "for-each-ref", "--format=%(refname) %(objectname)"); refs != "refs/heads/main "+f.lease+"\n"+pushTestRef+" "+f.head || f.posts.Load() != 1 {
		t.Fatalf("receiving refs: %s (posts: %d)", refs, f.posts.Load())
	}
	if status, receipt := f.receipt(t, "test-push"); status != 200 || receipt.Outcome != "done" {
		t.Fatalf("receipt status %d: %+v", status, receipt)
	}
}

func TestForgePushAlreadyAtApprovedCommit(t *testing.T) {
	f := newForgePushFixture(t, nil)
	b, _ := startTestBroker(t, f.c, f.inbox, forgeClock)
	const id = "already-approved"
	if status, _ := f.receipt(t, id); status != 404 {
		t.Fatalf("unattempted push at the lease: HTTP %d", status)
	}
	pushTestGit(t, f.source, "push", f.receive, f.head+":"+pushTestRef)
	if err := os.Remove(grantPath(f.inbox, fakeNonce)); err != nil {
		t.Fatal(err)
	}
	if status, _ := f.receipt(t, id); status != 403 {
		t.Fatalf("no-write receipt without a grant: HTTP %d", status)
	}
	f.grant(t, f.lease)
	if data, err := f.push(id, f.lease, f.head+":"+pushTestRef); err != nil {
		t.Fatalf("git push: %v\n%s", err, data)
	}
	if status, receipt := f.receipt(t, id); status != 200 || receipt.Outcome != forgeDone {
		t.Fatalf("no-write receipt status %d: %+v", status, receipt)
	}
	file := filepath.Join(b.forge.receipts, forgeDigest("owner/project\n"+id)+".json")
	var published forgeReceipt
	if err := readBrokerJSONLimit(file, forgeLimit, &published); err != nil || published.ID != id || published.Outcome != forgeDone {
		t.Fatalf("published receipt: %+v (%v)", published, err)
	}
	f.grant(t, f.base)
	if status, _ := f.receipt(t, id); status != 409 {
		t.Fatalf("different lease reused a no-write operation ID: HTTP %d", status)
	}
	if f.attempts.Load() != 0 || f.posts.Load() != 0 {
		t.Fatalf("no-write push sent %d POSTs to the broker and %d upstream", f.attempts.Load(), f.posts.Load())
	}
}

func TestForgePushRefusesUnapprovedCommands(t *testing.T) {
	f := newForgePushFixture(t, nil)
	startTestBroker(t, f.c, f.inbox, forgeClock)
	for _, tc := range []struct {
		name, remoteLease string
		specs             []string
	}{
		{"extra", f.lease, []string{f.head + ":" + pushTestRef, f.head + ":refs/heads/another"}},
		{"branch", f.lease, []string{f.head + ":refs/heads/another"}},
		{"new-sha", f.lease, []string{f.base + ":" + pushTestRef}},
		{"lease", f.base, []string{f.head + ":" + pushTestRef}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			pushTestGit(t, f.receive, "update-ref", pushTestRef, tc.remoteLease)
			before := f.attempts.Load()
			if data, err := f.push(tc.name, tc.remoteLease, tc.specs...); err == nil || !strings.Contains(string(data), "400") {
				t.Fatalf("expected broker refusal, got %v\n%s", err, data)
			}
			refs := pushTestGit(t, f.receive, "for-each-ref", "--format=%(refname) %(objectname)")
			if f.attempts.Load() != before+1 || f.posts.Load() != 0 || refs != "refs/heads/main "+f.lease+"\n"+pushTestRef+" "+tc.remoteLease {
				t.Fatalf("refusal was not delivered to the broker or changed the fork: %s (%d upstream writes)", refs, f.posts.Load())
			}
			if status, _ := f.receipt(t, tc.name); status != 404 {
				t.Fatalf("invalid push recorded an intent: HTTP %d", status)
			}
		})
	}
}

func TestForgePushCreatesBranchWithChunkedPack(t *testing.T) {
	var chunked atomic.Bool
	f := newForgePushFixture(t, func(w http.ResponseWriter, r *http.Request) bool {
		if r.Method == http.MethodPost {
			chunked.Store(r.ContentLength == -1)
		}
		return false
	})
	large := make([]byte, 2<<20) // Above Git's default HTTP post buffer even after compression.
	rand.Read(large)
	f.head = f.commit(t, "large approved commit", large)
	pushTestGit(t, f.receive, "update-ref", "-d", pushTestRef)
	f.grant(t, strings.Repeat("0", 40))
	startTestBroker(t, f.c, f.inbox, forgeClock)
	if data, err := f.push("chunked", "", f.head+":"+pushTestRef); err != nil {
		t.Fatalf("git push: %v\n%s", err, data)
	}
	if !chunked.Load() || f.posts.Load() != 1 || pushTestGit(t, f.receive, "rev-parse", pushTestRef) != f.head {
		t.Fatal("chunked Git push did not land exactly once")
	}
}

func TestForgePushConcurrentDuplicates(t *testing.T) {
	entered, release := make(chan struct{}), make(chan struct{})
	var first atomic.Bool
	f := newForgePushFixture(t, func(w http.ResponseWriter, r *http.Request) bool {
		if r.Method == http.MethodPost && !first.Swap(true) {
			close(entered)
			select {
			case <-release:
			case <-r.Context().Done():
			}
		}
		return false
	})
	startTestBroker(t, f.c, f.inbox, forgeClock)
	released := false
	defer func() {
		if !released {
			close(release)
		}
	}()
	results := make(chan string, 2)
	push := func() {
		data, err := f.push("duplicate", f.lease, f.head+":"+pushTestRef)
		if err != nil {
			results <- err.Error() + "\n" + string(data)
		} else {
			results <- ""
		}
	}
	go push()
	select {
	case <-entered:
	case <-time.After(5 * time.Second):
		t.Fatal("first push did not start")
	}
	go push()
	deadline := time.Now().Add(5 * time.Second)
	for f.attempts.Load() < 2 && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	if f.attempts.Load() != 2 {
		t.Fatal("second push did not overlap the first")
	}
	close(release)
	released = true
	for range 2 {
		if failure := <-results; failure != "" {
			t.Fatal(failure)
		}
	}
	if status, receipt := f.receipt(t, "duplicate"); status != 200 || receipt.Outcome != "done" || f.posts.Load() != 1 {
		t.Fatalf("duplicate produced %d upstream writes and receipt %d: %+v", f.posts.Load(), status, receipt)
	}
}

func TestForgePushRecoveryHoldsForeignRef(t *testing.T) {
	inFlight := make(chan struct{})
	var first atomic.Bool
	f := newForgePushFixture(t, func(w http.ResponseWriter, r *http.Request) bool {
		if r.Method != http.MethodPost || first.Swap(true) {
			return false
		}
		io.Copy(io.Discard, r.Body)
		close(inFlight)
		<-r.Context().Done()
		return true
	})
	crash := startForgeCrashChild(t, f.c, f.inbox)
	pushed := make(chan error, 1)
	go func() {
		_, err := f.push("interrupted", f.lease, f.head+":"+pushTestRef)
		pushed <- err
	}()
	select {
	case <-inFlight:
	case <-time.After(5 * time.Second):
		t.Fatal("push did not reach crash window")
	}
	crash()
	if err := <-pushed; err == nil {
		t.Fatal("Git returned success despite the crash")
	}
	pushTestGit(t, f.receive, "update-ref", pushTestRef, f.base, f.lease)
	startTestBroker(t, f.c, f.inbox, forgeClock)
	f.client.CloseIdleConnections()
	if status, receipt := f.receipt(t, "interrupted"); status != 200 || receipt.Outcome != "outcome_unknown" {
		t.Fatalf("foreign ref recovery: status %d, receipt %+v", status, receipt)
	}
	f.grant(t, f.base)
	if status, _ := f.receipt(t, "interrupted"); status != 409 {
		t.Fatalf("different lease reused the interrupted push ID: HTTP %d", status)
	}
	if data, err := f.push("fresh", f.base, f.head+":"+pushTestRef); err == nil || !strings.Contains(string(data), "409") {
		t.Fatalf("expected thread hold, got %v\n%s", err, data)
	}
	if f.posts.Load() != 1 || pushTestGit(t, f.receive, "rev-parse", pushTestRef) != f.base {
		t.Fatal("recovery sent another push or overwrote the foreign ref")
	}
	pushTestGit(t, f.source, "push", f.receive, f.head+":"+pushTestRef)
	if status, _ := f.receipt(t, "already-approved-but-held"); status != 409 || f.posts.Load() != 1 {
		t.Fatalf("no-write receipt bypassed the thread hold: HTTP %d, %d upstream writes", status, f.posts.Load())
	}
}

func TestForgePushDefiniteRejectionIsNotDone(t *testing.T) {
	f := newForgePushFixture(t, nil)
	// Let real receive-pack refuse a non-fast-forward rather than spoofing a success code.
	pushTestGit(t, f.receive, "config", "receive.denyNonFastForwards", "true")
	f.head = f.base
	f.grant(t, f.lease)
	startTestBroker(t, f.c, f.inbox, forgeClock)
	if data, err := f.push("rejected", f.lease, f.head+":"+pushTestRef); err == nil || !strings.Contains(string(data), "not_done") {
		t.Fatalf("expected bounded Git rejection, got %v\n%s", err, data)
	}
	if status, receipt := f.receipt(t, "rejected"); status != 200 || receipt.Outcome != "not_done" || f.posts.Load() != 1 {
		t.Fatalf("receipt status %d: %+v (writes %d)", status, receipt, f.posts.Load())
	}
	if _, receipt := f.receipt(t, "rejected"); receipt.Reason != "" {
		t.Fatalf("a non-fast-forward rejection reported reason %q", receipt.Reason)
	}
	if pushTestGit(t, f.receive, "rev-parse", pushTestRef) != f.lease {
		t.Fatal("rejected push changed the ref")
	}
}

func TestForgePushStatusReasonIsBounded(t *testing.T) {
	ref := "refs/heads/" + openBranch
	for status, want := range map[string]string{
		"ok " + ref: "",
		"ng " + ref + " refusing to allow a Personal Access Token to create or update workflow `.github/workflows/a.yml` without `workflow` scope": forgeRejected + ":" + pushWorkflowScope,
		"ng " + ref + " non-fast-forward":                forgeRejected,
		"ng refs/heads/other refusing to allow workflow": "",
	} {
		if got := pushStatusOutcome(status, ref); got != want {
			t.Errorf("%q: got %q, want %q", status, got, want)
		}
	}
}
