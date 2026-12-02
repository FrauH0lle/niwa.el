package main

import (
	"context"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"net/http/httptrace"
	"slices"
	"strings"
	"sync/atomic"
)

const (
	forgePush      = "push"
	forgeGit       = "/v1/forge/git"
	gitZero        = "0000000000000000000000000000000000000000"
	gitReceive     = "git-receive-pack"
	gitReceiveMIME = "application/x-" + gitReceive
)

func (f *forgeBroker) servePush(w http.ResponseWriter, r *http.Request) bool {
	route := r.Method + " " + r.RequestURI
	switch route {
	case "GET " + forgeGit + "/receipt":
		w.Header().Set("Cache-Control", "no-store")
	case "GET " + forgeGit + "/info/refs?service=" + gitReceive,
		"POST " + forgeGit + "/" + gitReceive:
	default:
		return false
	}
	noAuthority := func() { modelError(w, 403, "permission_error", "forge operation not authorized") }
	nonce := r.Header.Get("X-Niwa-Run")
	s, ok := f.grantScope(nonce)
	repo := strings.ToLower(s.Repository)
	adapter, p, configured := f.proposer(s.Instance, repo)
	o := forgeOperation{Schema: schema, ID: r.Header.Get("X-Niwa-Operation"), Kind: forgePush, Instance: s.Instance, Repository: repo,
		Fork: p.Fork, Thread: s.Thread, Branch: s.Branch, Head: s.Head, Lease: s.Lease}
	if !ok || !configured || len(r.Header.Values("X-Niwa-Run")) != 1 || len(r.Header.Values("X-Niwa-Operation")) != 1 ||
		!slices.Contains(s.Operations, forgePush) || !o.valid() || !f.permits(o) {
		noAuthority()
		return true
	}
	content, ok := f.operationContent(o)
	if !ok {
		modelError(w, 400, "invalid_request_error", "invalid forge operation")
		return true
	}
	if r.Method == http.MethodGet && r.RequestURI != forgeGit+"/receipt" {
		f.advertisePush(w, r.Context(), adapter, o)
		return true
	}

	var send func(context.Context, forgeOperation) string
	if r.Method == http.MethodPost {
		if r.Header.Get("Content-Type") != gitReceiveMIME+"-request" || r.Header.Get("Content-Encoding") != "" {
			modelError(w, 400, "invalid_request_error", "invalid receive-pack headers")
			return true
		}
		body, size, probe := pushBody(r.Body, r.ContentLength, o)
		if probe {
			w.Header().Set("Content-Type", gitReceiveMIME+"-result")
			return true
		}
		if body == nil {
			modelError(w, 400, "invalid_request_error", "receive-pack must contain only the approved ref update")
			return true
		}
		send = func(ctx context.Context, o forgeOperation) string { return push(ctx, adapter, o, body, size) }
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if r.Context().Err() != nil || !f.allows(nonce, o) {
		noAuthority()
		return true
	}
	receipt, refusal := f.perform(r.Context(), nonce, o, content, send)
	if send == nil || refusal != "" {
		writeForgeResult(w, receipt, refusal)
		return true
	}
	// Git consumes a report-status result; callers recover the durable receipt separately.
	w.Header().Set("Content-Type", gitReceiveMIME+"-result")
	status := "ok " + o.gitRef()
	if receipt.Outcome != forgeDone {
		status = "ng " + o.gitRef() + " " + receipt.Outcome
	}
	fmt.Fprint(w, gitPacket("unpack ok\n"), gitPacket(status+"\n"), "0000")
	return true
}

func (o forgeOperation) gitRef() string { return "refs/heads/" + o.Branch }

func (f *forgeBroker) advertisePush(w http.ResponseWriter, ctx context.Context, adapter forgeProposer, o forgeOperation) {
	sha := adapter.ref(ctx, o.Fork, o.Branch)
	if sha == "" {
		modelError(w, 503, "forge_unavailable", "cannot verify the fork ref")
		return
	}
	ref := o.gitRef()
	if sha == gitZero {
		ref = "capabilities^{}"
	}
	w.Header().Set("Content-Type", gitReceiveMIME+"-advertisement")
	w.Header().Set("Cache-Control", "no-store")
	fmt.Fprint(w, gitPacket("# service="+gitReceive+"\n"), "0000", gitPacket(sha+" "+ref+"\x00report-status\n"), "0000")
}

func gitPacket(s string) string { return fmt.Sprintf("%04x%s", len(s)+4, s) }

func readGitPacket(r io.Reader) (data string, flush bool, err error) {
	var prefix [4]byte
	var size [2]byte
	if _, err := io.ReadFull(r, prefix[:]); err != nil {
		return "", false, err
	}
	if _, err := hex.Decode(size[:], prefix[:]); err != nil {
		return "", false, err
	}
	n := int(size[0])<<8 | int(size[1])
	if n == 0 {
		return "", true, nil
	}
	if n < 4 || n > 65520 {
		return "", false, fmt.Errorf("invalid git pkt-line length")
	}
	payload := make([]byte, n-4)
	_, err = io.ReadFull(r, payload)
	return string(payload), false, err
}

func pushBody(r io.Reader, size int64, o forgeOperation) (io.Reader, int64, bool) {
	line, flush, err := readGitPacket(r)
	if err != nil {
		return nil, 0, false
	}
	if flush {
		// Git probes before a chunked push with an empty receive-pack request.
		var trailing [1]byte
		n, err := io.ReadFull(r, trailing[:])
		return nil, 0, n == 0 && err == io.EOF
	}
	command := o.Lease + " " + o.Head + " " + o.gitRef()
	actual, caps, ok := strings.Cut(strings.TrimSuffix(line, "\n"), "\x00")
	if !ok || actual != command || strings.TrimSpace(caps) != "report-status" {
		return nil, 0, false
	}
	var boundary [8]byte
	if _, err := io.ReadFull(r, boundary[:]); err != nil || string(boundary[:]) != "0000PACK" {
		return nil, 0, false
	}
	// Rebuild the command and capabilities; only the pack comes from the caller.
	prefix := gitPacket(command+"\x00 report-status") + "0000PACK"
	if size > 0 {
		size += int64(len(prefix) - (len(line) + 12))
	}
	return io.MultiReader(strings.NewReader(prefix), r), size, false
}

// push returns forgeRejected (with a bounded reason) when the push is known not to land, else "".
func push(ctx context.Context, adapter forgeProposer, o forgeOperation, body io.Reader, size int64) string {
	var connected atomic.Bool
	ctx = httptrace.WithClientTrace(ctx, &httptrace.ClientTrace{GotConn: func(httptrace.GotConnInfo) { connected.Store(true) }})
	r, err := adapter.receivePack(ctx, o.Fork, body)
	if err != nil {
		return forgeRejected
	}
	r.Header.Set("Content-Type", gitReceiveMIME+"-request")
	r.ContentLength = size
	response, err := adapter.endpoint().client.Do(r)
	if err != nil && !connected.Load() {
		return forgeRejected
	}
	if err != nil {
		return ""
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK && forgeHTTPRejection(response.StatusCode) {
		return forgeRejected
	}
	// Wait for the complete Git report before observing the ref, but never relay raw output.
	if response.StatusCode != http.StatusOK || response.Header.Get("Content-Type") != gitReceiveMIME+"-result" {
		return ""
	}
	result := response.Body
	unpack, flush, err := readGitPacket(result)
	if err != nil || flush || !strings.HasPrefix(unpack, "unpack ") {
		return ""
	}
	status, flush, err := readGitPacket(result)
	if err != nil || flush {
		return ""
	}
	if _, flush, err := readGitPacket(result); err != nil || !flush {
		return ""
	}
	return pushStatusOutcome(status, o.gitRef())
}

// pushStatusOutcome classifies a report-status line; the reason is a bounded code, never forge text.
func pushStatusOutcome(status, ref string) string {
	reason, rejected := strings.CutPrefix(status, "ng "+ref+" ")
	switch {
	case !rejected:
		return ""
	case strings.Contains(reason, "refusing to allow") && strings.Contains(reason, "workflow"):
		return forgeRejected + ":" + pushWorkflowScope
	}
	return forgeRejected
}
