package main

import (
	"bytes"
	"crypto/ecdsa"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

const (
	labMRThread = "lab:team/project/merge_requests/7"
	labBotName  = "project_19_bot_0123abcd"
	labAuthor   = "555"
)

// fakeGitLabApply is the API a project access token sees: protected branches, merge, pipelines and variables.
// Tests edit its state between calls; the enclosing fake holds its lock while serving.
type fakeGitLabApply struct {
	token     string
	get       map[string]any // GET path -> body
	status    map[string]int // GET path -> status override
	mr        map[string]any
	pipelines []map[string]any
	variables map[int64][]map[string]string
	writes    int
	onWrite   func(w http.ResponseWriter, r *http.Request) bool // crash windows: true when handled
	now       func() time.Time
}

func newFakeGitLabApply(token string) *fakeGitLabApply {
	a := &fakeGitLabApply{token: token, status: map[string]int{}, pipelines: []map[string]any{},
		variables: map[int64][]map[string]string{}, now: forgeClock}
	a.get = map[string]any{
		"/user":                        map[string]any{"id": 900, "username": labBotName, "state": "active", "bot": true},
		"/personal_access_tokens/self": map[string]any{"id": 91, "user_id": 900, "active": true, "revoked": false, "scopes": []string{"api"}, "expires_at": "2099-01-01"},
		"/projects/team%2Fproject": map[string]any{"id": 19, "path_with_namespace": labRepo, "archived": false,
			"ci_pipeline_variables_minimum_override_role": "developer"},
		"/projects/19/members/all/900":          map[string]any{"id": 900, "access_level": 30},
		"/projects/19/repository/branches/main": map[string]any{"name": "main", "protected": true, "can_push": false},
		"/projects/19/protected_branches":       []any{labRule("main", 40, 30)},
	}
	a.mr = map[string]any{"iid": 7, "state": "opened", "title": "Fix", "description": "", "source_project_id": 43, "target_project_id": 19,
		"source_branch": "feature", "target_branch": "main", "sha": labHead, "author": map[string]any{"id": 555},
		"diff_refs": map[string]any{"head_sha": labHead, "base_sha": labLease}}
	return a
}

func labRule(name string, push, merge int) map[string]any {
	level := func(l int) []any { return []any{map[string]any{"access_level": l, "user_id": nil, "group_id": nil}} }
	return map[string]any{"name": name, "allow_force_push": false, "push_access_levels": level(push),
		"merge_access_levels": level(merge), "unprotect_access_levels": []any{}}
}

// recordPipeline creates the requested pipeline and returns its ID.
func (a *fakeGitLabApply) recordPipeline(r *http.Request) int64 {
	var body struct {
		Ref       string              `json:"ref"`
		Variables []map[string]string `json:"variables"`
	}
	json.NewDecoder(r.Body).Decode(&body)
	id := int64(5000 + len(a.pipelines))
	a.pipelines = append(a.pipelines, map[string]any{"id": id, "ref": body.Ref, "source": "api", "created_at": a.now().Format(time.RFC3339)})
	a.variables[id] = body.Variables
	return id
}

func (a *fakeGitLabApply) serve(t *testing.T, w http.ResponseWriter, r *http.Request, api string) {
	w.Header().Set("Content-Type", "application/json")
	reply := func(status int, v any) {
		w.WriteHeader(status)
		json.NewEncoder(w).Encode(v)
	}
	if r.Method != http.MethodGet {
		a.writes++
		if a.onWrite != nil && a.onWrite(w, r) {
			return
		}
	}
	switch {
	case r.Method == http.MethodGet && api == "/projects/19/merge_requests/7":
		reply(200, a.mr)
	case r.Method == http.MethodPut && api == "/projects/19/merge_requests/7/merge":
		var body map[string]any
		json.NewDecoder(r.Body).Decode(&body)
		if len(body) != 3 || body["sha"] != labHead || body["should_remove_source_branch"] != false {
			t.Errorf("merge not pinned to the signed head, or asked for more: %v", body)
		}
		if a.mr["sha"] != labHead {
			reply(409, map[string]any{"message": "SHA does not match HEAD of source branch"})
			return
		}
		a.mr["state"] = "merged"
		reply(200, a.mr)
	case r.Method == http.MethodPost && api == "/projects/19/pipeline":
		reply(201, map[string]any{"id": a.recordPipeline(r)})
	case r.Method == http.MethodGet && api == "/projects/19/pipelines":
		if q := r.URL.Query(); q.Get("username") != labBotName || q.Get("source") != "api" || q.Get("ref") != "main" {
			t.Errorf("pipelines not filtered by bot, source and ref: %s", r.URL.RawQuery)
		}
		reply(200, a.pipelines)
	case r.Method == http.MethodGet && strings.HasPrefix(api, "/projects/19/pipelines/") && strings.HasSuffix(api, "/variables"):
		id, _ := strconv.ParseInt(strings.TrimSuffix(strings.TrimPrefix(api, "/projects/19/pipelines/"), "/variables"), 10, 64)
		reply(200, a.variables[id])
	case r.Method == http.MethodGet && a.get[api] != nil:
		status := 200
		if s, ok := a.status[api]; ok {
			status = s
		}
		reply(status, a.get[api])
	default:
		t.Errorf("unexpected apply-token request %s %s", r.Method, api)
		reply(404, map[string]any{})
	}
}

type gitlabApplyFixture struct {
	lab                             *fakeGitLabBroker
	b                               *broker
	c                               brokerConfig
	inbox, signer, mandate, binding string
	key                             *ecdsa.PrivateKey
}

// startGitLabApply provisions lab's project access token and an enrolled owner device on a fresh broker.
func startGitLabApply(t *testing.T, lab *fakeGitLabBroker) *gitlabApplyFixture {
	t.Helper()
	lab.apply = newFakeGitLabApply("glpat-fake-apply-" + lab.name)
	c, inbox := gitlabBroker(t, lab)
	root := filepath.Dir(inbox)
	file := filepath.Join(root, lab.name+"-apply-token")
	writeFixture(t, file, []byte(lab.apply.token), 0600)
	instance := c.Forge.Instances[lab.name]
	instance.ApplyTokenFiles = map[string]string{labRepo: file}
	c.Forge.Instances[lab.name] = instance
	stateDir := filepath.Join(root, "owner-private")
	c.OwnerDevices = &ownerDevicesConfig{Socket: filepath.Join(root, "socket", "owner.sock"), AdminSocket: filepath.Join(stateDir, "admin.sock"),
		StateDir: stateDir, Build: "f10-fixture", ViewerOrigin: "https://viewer.example"}
	b, _ := startTestBroker(t, c, inbox, forgeClock)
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
	b, _ = startTestBroker(t, c, inbox, forgeClock)
	return &gitlabApplyFixture{lab: lab, b: b, c: c, inbox: inbox, signer: signer, key: key,
		binding: `{"name":"lab","kind":"gitlab","baseUrl":"` + lab.source.BaseURL + `"}`}
}

// prepare asks the broker to prepare p for signing; it returns the payload, or the refusal's error type.
func (f *gitlabApplyFixture) prepare(t *testing.T, p ownerApproval) (string, string) {
	t.Helper()
	data, _ := json.Marshal(p)
	r, err := brokerClient(t, f.c.OwnerDevices.Socket).Post("http://broker"+ownerDeviceRoute, "application/json",
		strings.NewReader(approvalPacket("prepare-sign", json.RawMessage(data), "", "")))
	if err != nil {
		t.Fatal(err)
	}
	defer r.Body.Close()
	var reply struct {
		Payload string
		Error   struct{ Type string }
	}
	json.NewDecoder(r.Body).Decode(&reply)
	return reply.Payload, reply.Error.Type
}

// sign prepares, signs, submits and resumes mandate m; it returns the prepare refusal, if any.
func (f *gitlabApplyFixture) sign(t *testing.T, m ownerApproval) string {
	t.Helper()
	payload, refusal := f.prepare(t, m)
	if refusal != "" {
		return refusal
	}
	carrier := brokerClient(t, f.c.OwnerDevices.Socket)
	deviceCall(t, carrier, ownerDeviceRoute, approvalPacket("submit-sign", payload, f.signer, approvalProof(t, f.key, payload)), 200, nil)
	deviceCall(t, carrier, ownerDeviceRoute, `{"action":"mandate-resume","payload":{"mandateId":"`+m.MandateID+`","version":1}}`, 200, nil)
	f.mandate = payload
	return ""
}

func (f *gitlabApplyFixture) mergeMandate() ownerApproval {
	return ownerApproval{Kind: "mandate", MandateID: "lab-merge", Version: 1, Repository: labRepo, Thread: labMRThread,
		Format: json.RawMessage(`2`), Binding: json.RawMessage(f.binding), Operation: "merge",
		ExpiresAt: forgeClock().Add(time.Hour).Unix(), Base: "main", Method: "squash", Authors: []string{labAuthor}}
}

func (f *gitlabApplyFixture) mergeApproval() ownerApproval {
	return ownerApproval{Kind: "approval", MandateID: "lab-merge", Version: 1, Repository: labRepo, Thread: labMRThread,
		Format: json.RawMessage(`2`), Binding: json.RawMessage(f.binding), Operation: "merge",
		ExpiresAt: forgeClock().Add(time.Minute).Unix(), Base: "main", Method: "squash", Author: labAuthor, PR: 7, Head: labHead}
}

func (f *gitlabApplyFixture) dispatchMandate() ownerApproval {
	inputs := map[string]any{"TARGET": []any{"staging", "production"}}
	return ownerApproval{Kind: "mandate", MandateID: "lab-operate", Version: 1, Repository: labRepo, Thread: labMRThread,
		Format: json.RawMessage(`2`), Binding: json.RawMessage(f.binding), Operation: forgeDispatch, ExpiresAt: forgeClock().Add(time.Hour).Unix(),
		Workflows: []ownerWorkflowScope{{Ref: "main", RefKind: "branch", RefMode: "evolving", Inputs: &inputs}}}
}

func (f *gitlabApplyFixture) dispatchApproval() ownerApproval {
	inputs := map[string]any{"TARGET": "staging"}
	return ownerApproval{Kind: "approval", MandateID: "lab-operate", Version: 1, Repository: labRepo, Thread: labMRThread,
		Format: json.RawMessage(`2`), Binding: json.RawMessage(f.binding), Operation: forgeDispatch, ExpiresAt: forgeClock().Add(time.Minute).Unix(),
		Ref: "main", RefKind: "branch", RefMode: "evolving", Inputs: &inputs}
}

// grant writes a one-route forge grant for kind on lab's MR thread.
func (f *gitlabApplyFixture) grant(t *testing.T, kind, head string) {
	t.Helper()
	scope := map[string]any{"instance": "lab", "destination": f.lab.source.BaseURL, "repository": labRepo, "thread": labMRThread,
		"operations": []string{kind}}
	if head != "" {
		scope["head"] = head
	}
	gitlabGrant(t, f.inbox, fakeNonce, scope)
}

// write signs approval p and posts it to route as operation id; it returns the status and body.
func (f *gitlabApplyFixture) write(t *testing.T, route, id string, p ownerApproval) (int, []byte) {
	t.Helper()
	payload, refusal := f.prepare(t, p)
	if refusal != "" {
		t.Fatalf("prepare refused %s", refusal)
	}
	return f.post(t, route, ownerForgeRequest{Schema: 1, ID: id, Repository: labRepo, Thread: labMRThread, Action: map[string]string{
		forgeMergeRoute: "", forgeDispatchRoute: forgeDispatch}[route], Payload: payload, Signer: f.signer, Proof: approvalProof(t, f.key, payload)})
}

func (f *gitlabApplyFixture) post(t *testing.T, route string, req ownerForgeRequest) (int, []byte) {
	t.Helper()
	data, _ := json.Marshal(req)
	status, body := gitlabRequest(t, brokerClient(t, f.c.Forge.Socket), http.MethodPost, route, fakeNonce, data, f.lab)
	if bytes.Contains(body, []byte(f.lab.apply.token)) {
		t.Fatal("apply token in forge response")
	}
	return status, body
}

func errorType(data []byte) string {
	var reply struct{ Error struct{ Type string } }
	json.Unmarshal(data, &reply)
	return reply.Error.Type
}

// noTokenAt fails if any of the lab's credentials appears in a file under dir.
func noTokenAt(t *testing.T, lab *fakeGitLabBroker, dirs ...string) {
	t.Helper()
	for _, dir := range dirs {
		filepath.Walk(dir, func(path string, info os.FileInfo, err error) error {
			if data, _ := os.ReadFile(path); err == nil && !info.IsDir() && !strings.HasSuffix(path, "-token") &&
				(bytes.Contains(data, []byte(lab.apply.token)) || bytes.Contains(data, []byte(lab.token))) {
				t.Errorf("credential in %s", path)
			}
			return nil
		})
	}
}

// Each unsafe setup refuses the card and, when it appears after signing, the write, with its one fix.
func TestForgeGitLabApplyRefusesUnsafeSetups(t *testing.T) {
	maintainer := func(a *fakeGitLabApply) { a.get["/projects/19/members/all/900"].(map[string]any)["access_level"] = 40 }
	for _, tc := range []struct {
		name, want string
		operate    bool
		mutate     func(a *fakeGitLabApply)
	}{
		{"unprotected target", "target_unprotected", false, func(a *fakeGitLabApply) {
			a.get["/projects/19/repository/branches/main"].(map[string]any)["protected"] = false
		}},
		{"no rule matches the target", "target_unprotected", false, func(a *fakeGitLabApply) {
			a.get["/projects/19/protected_branches"] = []any{labRule("release/*", 40, 30)}
		}},
		{"token role may push", "target_pushable", false, func(a *fakeGitLabApply) {
			a.get["/projects/19/protected_branches"] = []any{labRule("main", 30, 30)}
		}},
		{"wildcard rule lets the role push", "target_pushable", false, func(a *fakeGitLabApply) {
			a.get["/projects/19/protected_branches"] = []any{labRule("main", 40, 30), labRule("ma*", 30, 30)}
		}},
		{"Maintainer token may force-push", "target_pushable", false, func(a *fakeGitLabApply) {
			maintainer(a)
			rule := labRule("main", 40, 40)
			rule["allow_force_push"] = true
			a.get["/projects/19/protected_branches"] = []any{rule}
		}},
		{"branch reports the token can push", "target_pushable", false, func(a *fakeGitLabApply) {
			a.get["/projects/19/repository/branches/main"].(map[string]any)["can_push"] = true
		}},
		{"bot named in a merge rule", "bot_in_branch_rule", false, func(a *fakeGitLabApply) {
			rule := labRule("main", 40, 30)
			rule["merge_access_levels"] = append(rule["merge_access_levels"].([]any), map[string]any{"access_level": 30, "user_id": 900})
			a.get["/projects/19/protected_branches"] = []any{rule}
		}},
		{"bot named in an unprotect rule", "bot_in_branch_rule", false, func(a *fakeGitLabApply) {
			rule := labRule("main", 40, 30)
			rule["unprotect_access_levels"] = []any{map[string]any{"access_level": 40, "user_id": 900}}
			a.get["/projects/19/protected_branches"] = []any{rule}
		}},
		{"bot named on another branch", "bot_in_branch_rule", false, func(a *fakeGitLabApply) {
			other := labRule("release", 40, 40)
			other["push_access_levels"] = []any{map[string]any{"access_level": 40, "user_id": 900}}
			a.get["/projects/19/protected_branches"] = []any{labRule("main", 40, 30), other}
		}},
		{"rules unreadable", "rules_unreadable", false, func(a *fakeGitLabApply) { a.status["/projects/19/protected_branches"] = 403 }},
		{"rules paginated", "rules_unreadable", false, func(a *fakeGitLabApply) {
			a.get["/projects/19/protected_branches"] = []any{labRule("main", 40, 30), map[string]any{"name": "main"}}
		}},
		{"membership unreadable", "rules_unreadable", false, func(a *fakeGitLabApply) { a.status["/projects/19/members/all/900"] = 404 }},
		{"Maintainer where Developers may merge", "apply_role_too_high", false, func(a *fakeGitLabApply) {
			maintainer(a)
			a.get["/projects/19/protected_branches"] = []any{labRule("main", 0, 30)}
		}},
		{"Developer cannot merge", "merge_not_allowed", false, func(a *fakeGitLabApply) {
			a.get["/projects/19/protected_branches"] = []any{labRule("main", 40, 40)}
		}},
		{"token with more than api", "apply_token_invalid", false, func(a *fakeGitLabApply) {
			a.get["/personal_access_tokens/self"].(map[string]any)["scopes"] = []string{"api", "write_repository"}
		}},
		{"personal token, not a bot", "apply_token_invalid", false, func(a *fakeGitLabApply) {
			a.get["/user"].(map[string]any)["bot"] = false
		}},
		{"token rejected", "apply_token_rejected", false, func(a *fakeGitLabApply) { a.status["/personal_access_tokens/self"] = 401 }},
		{"pipeline variables role too high", "pipeline_variables_role", true, func(a *fakeGitLabApply) {
			a.get["/projects/team%2Fproject"].(map[string]any)["ci_pipeline_variables_minimum_override_role"] = "maintainer"
		}},
		{"pipeline variables role unreadable", "rules_unreadable", true, func(a *fakeGitLabApply) {
			delete(a.get["/projects/team%2Fproject"].(map[string]any), "ci_pipeline_variables_minimum_override_role")
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			lab := newFakeGitLabBroker(t, "lab")
			f := startGitLabApply(t, lab)
			mandate, approval, route := f.mergeMandate(), f.mergeApproval(), forgeMergeRoute
			if tc.operate {
				mandate, approval, route = f.dispatchMandate(), f.dispatchApproval(), forgeDispatchRoute
			}
			saved := newFakeGitLabApply(lab.apply.token)
			tc.mutate(lab.apply)
			if refusal := f.sign(t, mandate); refusal != tc.want {
				t.Fatalf("setup refusal %q, want %q", refusal, tc.want)
			}
			// Negative control: the same card signs under a correct setup, and the write is refused once it breaks.
			lab.apply.get, lab.apply.status = saved.get, saved.status
			if refusal := f.sign(t, mandate); refusal != "" {
				t.Fatalf("correct setup refused: %s", refusal)
			}
			payload, _ := f.prepare(t, approval)
			tc.mutate(lab.apply)
			f.grant(t, approval.Operation, approval.Head)
			action := map[string]string{forgeMergeRoute: "", forgeDispatchRoute: forgeDispatch}[route]
			status, data := f.post(t, route, ownerForgeRequest{Schema: 1, ID: "f10-refused", Repository: labRepo, Thread: labMRThread,
				Action: action, Payload: payload, Signer: f.signer, Proof: approvalProof(t, f.key, payload)})
			if errorType(data) != tc.want || status < 400 {
				t.Fatalf("write HTTP %d: %s; want %s", status, data, tc.want)
			}
			if lab.apply.writes != 0 {
				t.Fatal("a refused setup reached a GitLab write")
			}
		})
	}
}

// Merge crash windows end done, not done, observed or unknown by evidence; a retargeted MR is an incident.
func TestForgeGitLabMergeOutcomes(t *testing.T) {
	for _, tc := range []struct {
		name, want string
		status     int
		writes     int
		setup      func(a *fakeGitLabApply)
	}{
		{"merged at the signed head", forgeDone, 200, 1, nil},
		{"head moved before the read", "head_changed", 409, 0, func(a *fakeGitLabApply) {
			a.mr["sha"], a.mr["diff_refs"] = labLease, map[string]any{"head_sha": labLease}
		}},
		{"diff refs disagree with the head", "forge_unavailable", 503, 0, func(a *fakeGitLabApply) { a.mr["diff_refs"] = map[string]any{"head_sha": labLease} }},
		{"another author", "permission_error", 403, 0, func(a *fakeGitLabApply) { a.mr["author"] = map[string]any{"id": 556} }},
		{"retargeted before", forgeIncident, 200, 0, func(a *fakeGitLabApply) { a.mr["target_branch"] = "release" }},
		{"retargeted during the merge", forgeIncident, 200, 1, func(a *fakeGitLabApply) {
			a.onWrite = func(w http.ResponseWriter, r *http.Request) bool {
				a.mr["state"], a.mr["target_branch"] = "merged", "release"
				w.WriteHeader(200)
				json.NewEncoder(w).Encode(a.mr)
				return true
			}
		}},
		{"head moved at merge time", forgeNotDone, 200, 1, func(a *fakeGitLabApply) {
			a.onWrite = func(w http.ResponseWriter, r *http.Request) bool {
				w.WriteHeader(409)
				return true
			}
		}},
		{"not mergeable", forgeNotDone, 200, 1, func(a *fakeGitLabApply) {
			a.onWrite = func(w http.ResponseWriter, r *http.Request) bool {
				w.WriteHeader(405)
				return true
			}
		}},
		{"accepted but queued, not merged", forgeUnknown, 200, 1, func(a *fakeGitLabApply) {
			a.onWrite = func(w http.ResponseWriter, r *http.Request) bool {
				a.mr["merge_when_pipeline_succeeds"] = true
				w.WriteHeader(200)
				json.NewEncoder(w).Encode(a.mr)
				return true
			}
		}},
		{"response lost before effect", forgeUnknown, 200, 1, func(a *fakeGitLabApply) {
			a.onWrite = func(w http.ResponseWriter, r *http.Request) bool { dropConnection(nil, w, r); return true }
		}},
		{"response lost after effect", forgeObserved, 200, 1, func(a *fakeGitLabApply) {
			a.onWrite = func(w http.ResponseWriter, r *http.Request) bool {
				a.mr["state"] = "merged"
				dropConnection(nil, w, r)
				return true
			}
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			lab := newFakeGitLabBroker(t, "lab")
			f := startGitLabApply(t, lab)
			if refusal := f.sign(t, f.mergeMandate()); refusal != "" {
				t.Fatal(refusal)
			}
			if tc.setup != nil {
				tc.setup(lab.apply)
			}
			f.grant(t, "merge", labHead)
			status, data := f.write(t, forgeMergeRoute, "f10-merge", f.mergeApproval())
			got := outcomeOf(t, data).Outcome
			if status != 200 {
				got = errorType(data)
			}
			if status != tc.status || got != tc.want {
				t.Fatalf("HTTP %d: %s; want %d %s", status, data, tc.status, tc.want)
			}
			if receipt := outcomeOf(t, data); tc.want == forgeIncident && (receipt.ActualBase != "release" || receipt.Instance != "lab") {
				t.Fatalf("incident receipt %+v", receipt)
			}
			// A repeated request never resends, whatever the first outcome.
			if status == 200 {
				f.write(t, forgeMergeRoute, "f10-merge", f.mergeApproval())
			}
			if lab.apply.writes != tc.writes {
				t.Fatalf("%d merge writes, want %d", lab.apply.writes, tc.writes)
			}
			noTokenAt(t, lab, f.inbox, filepath.Join(filepath.Dir(f.inbox), "forge-receipts"))
		})
	}
}

// Operate creates one pipeline with NIWA_OP; a lost response is reconciled by one exact marker match and never resent.
func TestForgeGitLabDispatchOutcomes(t *testing.T) {
	for _, tc := range []struct {
		name, want string
		setup      func(a *fakeGitLabApply)
	}{
		{"created", forgeDone, nil},
		{"refused by GitLab", forgeNotDone, func(a *fakeGitLabApply) {
			a.onWrite = func(w http.ResponseWriter, r *http.Request) bool { w.WriteHeader(400); return true }
		}},
		{"lost before effect", forgeUnknown, func(a *fakeGitLabApply) {
			a.onWrite = func(w http.ResponseWriter, r *http.Request) bool { dropConnection(nil, w, r); return true }
		}},
		{"lost after effect", forgeDone, func(a *fakeGitLabApply) {
			a.onWrite = func(w http.ResponseWriter, r *http.Request) bool {
				a.recordPipeline(r)
				dropConnection(nil, w, r)
				return true
			}
		}},
		{"a foreign pipeline carries another marker", forgeUnknown, func(a *fakeGitLabApply) {
			a.pipelines = append(a.pipelines, map[string]any{"id": 4000, "ref": "main", "source": "api", "created_at": forgeClock().Format(time.RFC3339)})
			a.variables[4000] = []map[string]string{{"key": gitlabOperationVariable, "value": "niwa-op-other"}}
			a.onWrite = func(w http.ResponseWriter, r *http.Request) bool { dropConnection(nil, w, r); return true }
		}},
		{"an unreadable candidate leaves it unknown", forgeUnknown, func(a *fakeGitLabApply) {
			a.pipelines = append(a.pipelines, map[string]any{"id": 4001, "ref": "main", "source": "api", "created_at": forgeClock().Format(time.RFC3339)})
			a.onWrite = func(w http.ResponseWriter, r *http.Request) bool {
				a.recordPipeline(r)
				dropConnection(nil, w, r)
				return true
			} // pipeline 4001's variables are absent: GitLab answers null, which is unverifiable
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			lab := newFakeGitLabBroker(t, "lab")
			f := startGitLabApply(t, lab)
			if refusal := f.sign(t, f.dispatchMandate()); refusal != "" {
				t.Fatal(refusal)
			}
			if tc.setup != nil {
				tc.setup(lab.apply)
			}
			f.grant(t, forgeDispatch, "")
			status, data := f.write(t, forgeDispatchRoute, "f10-dispatch", f.dispatchApproval())
			receipt := outcomeOf(t, data)
			if status != 200 || receipt.Outcome != tc.want || receipt.Instance != "lab" || (tc.want == forgeDone) != (receipt.RunID >= 5000) {
				t.Fatalf("HTTP %d: %s; want %s", status, data, tc.want)
			}
			if tc.want == forgeDone {
				vars := lab.apply.variables[receipt.RunID]
				if len(vars) != 2 || vars[0]["key"] != "TARGET" || vars[0]["value"] != "staging" || vars[1]["key"] != gitlabOperationVariable ||
					!strings.HasPrefix(vars[1]["value"], "niwa-op-") {
					t.Fatalf("pipeline variables %v", vars)
				}
			}
			f.write(t, forgeDispatchRoute, "f10-dispatch", f.dispatchApproval())
			if lab.apply.writes != 1 {
				t.Fatalf("%d pipeline writes; a dispatch is never resent", lab.apply.writes)
			}
			noTokenAt(t, lab, f.inbox, filepath.Join(filepath.Dir(f.inbox), "forge-receipts"))
		})
	}
}

// A crash leaves one persisted GitLab merge or dispatch state; after restart, reconcile settles it by evidence alone.
func TestForgeGitLabApplyRestartReconciles(t *testing.T) {
	for _, tc := range []struct {
		name, kind, state, evidence, want string
	}{
		{"merge sent, then merged", "merge", forgeSent, "merged", forgeObserved},
		{"merge accepted, then merged", "merge", mergeAccepted, "merged", forgeDone},
		{"merge sent, still open", "merge", forgeSent, "open", forgeUnknown},
		{"merge sent, retargeted", "merge", forgeSent, "retargeted", forgeIncident},
		{"dispatch sent, pipeline found", forgeDispatch, forgeSent, "found", forgeDone},
		{"dispatch sent, none found", forgeDispatch, forgeSent, "none", forgeUnknown},
	} {
		t.Run(tc.name, func(t *testing.T) {
			lab := newFakeGitLabBroker(t, "lab")
			f := startGitLabApply(t, lab)
			o := forgeOperation{Schema: schema, ID: "f10-restart", Kind: tc.kind, Instance: "lab", Repository: labRepo, Thread: labMRThread}
			if tc.kind == "merge" {
				o.Head, o.PullRequest, o.Base, o.Method, o.Author = labHead, 7, "main", "squash", labAuthor
				switch tc.evidence {
				case "merged":
					lab.apply.mr["state"] = "merged"
				case "retargeted":
					lab.apply.mr["state"], lab.apply.mr["target_branch"] = "merged", "release"
				}
			} else {
				inputs := map[string]any{"TARGET": "staging"}
				o.Dispatch = &ownerWorkflowScope{Ref: "main", RefKind: "branch", RefMode: "evolving", Inputs: &inputs}
				if tc.evidence == "found" {
					lab.apply.pipelines = append(lab.apply.pipelines, map[string]any{"id": 6000, "ref": "main", "source": "api",
						"created_at": forgeClock().Format(time.RFC3339)})
					lab.apply.variables[6000] = []map[string]string{{"key": "TARGET", "value": "staging"}, {"key": gitlabOperationVariable, "value": o.dispatchMarker()}}
				}
			}
			content, _ := json.Marshal(o)
			entry := forgeEntry{Operation: o, Fingerprint: forgeDigest(string(content)), State: tc.state, Destination: lab.source.BaseURL}
			if tc.kind == forgeDispatch {
				entry.Dispatch = &forgeDispatchEvidence{Started: forgeClock(), Actor: labBotName}
			}
			if err := writeJSON(defaultStateDir(f.inbox), filepath.Join(defaultStateDir(f.inbox), o.ledgerName()), entry); err != nil {
				t.Fatal(err)
			}
			f.b.close()
			startTestBroker(t, f.c, f.inbox, forgeClock)
			f.grant(t, tc.kind, "")
			route := map[string]string{"merge": forgeMergeRoute, forgeDispatch: forgeDispatchRoute}[tc.kind]
			status, data := f.post(t, route, ownerForgeRequest{Schema: 1, ID: o.ID, Repository: labRepo, Thread: labMRThread, Action: "reconcile"})
			if r := outcomeOf(t, data); status != 200 || r.Outcome != tc.want || r.Instance != "lab" {
				t.Fatalf("HTTP %d: %s; want %s", status, data, tc.want)
			}
			if lab.apply.writes != 0 {
				t.Fatal("restart reconciliation resent a write")
			}
		})
	}
}

// Signed bindings name one instance and destination: replays across instances, URLs or legacy forms are refused.
// Closing an unknown merge reads once: a merge that landed on a retargeted branch stays an incident hold.
func TestForgeGitLabMergeCloseReadsOnce(t *testing.T) {
	for _, tc := range []struct {
		name, target, want string
	}{
		{"retargeted", "release", forgeIncident},
		{"same target", "main", forgeClosed},
	} {
		t.Run(tc.name, func(t *testing.T) {
			lab := newFakeGitLabBroker(t, "lab")
			f := startGitLabApply(t, lab)
			o := forgeOperation{Schema: schema, ID: "f10-close", Kind: "merge", Instance: "lab", Repository: labRepo, Thread: labMRThread,
				Head: labHead, PullRequest: 7, Base: "main", Method: "squash", Author: labAuthor}
			content, _ := json.Marshal(o)
			entry := forgeEntry{Operation: o, Fingerprint: forgeDigest(string(content)), State: forgeUnknown, Evidence: forgeSent,
				Destination: lab.source.BaseURL}
			if err := writeJSON(defaultStateDir(f.inbox), filepath.Join(defaultStateDir(f.inbox), o.ledgerName()), entry); err != nil {
				t.Fatal(err)
			}
			lab.apply.mr["state"], lab.apply.mr["target_branch"] = "merged", tc.target
			f.grant(t, "merge", "")
			status, data := f.post(t, forgeMergeRoute, ownerForgeRequest{Schema: 1, ID: o.ID, Repository: labRepo, Thread: labMRThread, Action: "close"})
			if r := outcomeOf(t, data); status != 200 || r.Outcome != tc.want || (tc.want == forgeIncident) != (r.ActualBase == "release") {
				t.Fatalf("HTTP %d: %s; want %s", status, data, tc.want)
			}
			if lab.apply.writes != 0 {
				t.Fatal("close wrote to GitLab")
			}
		})
	}
}

func TestForgeGitLabApplyBindingReplay(t *testing.T) {
	lab := newFakeGitLabBroker(t, "lab")
	f := startGitLabApply(t, lab)
	if refusal := f.sign(t, f.mergeMandate()); refusal != "" {
		t.Fatal(refusal)
	}
	payload, _ := f.prepare(t, f.mergeApproval())
	proof := approvalProof(t, f.key, payload)
	for _, tc := range []struct {
		name  string
		grant map[string]any
		req   ownerForgeRequest
	}{
		{"grant for another instance", map[string]any{"instance": "other", "destination": "https://other.invalid"}, ownerForgeRequest{}},
		{"grant for another destination", map[string]any{"instance": "lab", "destination": "https://moved.invalid/gitlab"}, ownerForgeRequest{}},
		{"grant without instance", map[string]any{}, ownerForgeRequest{}},
		{"payload replayed on another instance's thread", nil, ownerForgeRequest{Thread: "other:team/project/merge_requests/7"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			scope := map[string]any{"instance": "lab", "destination": lab.source.BaseURL, "repository": labRepo, "thread": labMRThread,
				"operations": []string{"merge"}, "head": labHead}
			for k, v := range tc.grant {
				scope[k] = v
			}
			if tc.grant != nil && len(tc.grant) == 0 {
				delete(scope, "instance")
				delete(scope, "destination")
			}
			gitlabGrant(t, f.inbox, fakeNonce, scope)
			req := ownerForgeRequest{Schema: 1, ID: "f10-replay", Repository: labRepo, Thread: labMRThread, Payload: payload, Signer: f.signer, Proof: proof}
			if tc.req.Thread != "" {
				req.Thread = tc.req.Thread
			}
			if status, data := f.post(t, forgeMergeRoute, req); status != 403 {
				t.Fatalf("HTTP %d: %s", status, data)
			}
		})
	}
	// Approvals and mandates bound elsewhere never prepare: another instance, another URL, legacy or GitHub forms.
	for name, mutate := range map[string]func(p *ownerApproval){
		"other instance": func(p *ownerApproval) {
			p.Binding = json.RawMessage(`{"name":"other","kind":"gitlab","baseUrl":"` + lab.source.BaseURL + `"}`)
		},
		"other base URL": func(p *ownerApproval) {
			p.Binding = json.RawMessage(`{"name":"lab","kind":"gitlab","baseUrl":"https://moved.invalid/gitlab"}`)
		},
		"legacy, unbound": func(p *ownerApproval) { p.Format, p.Binding = nil, nil },
		"github binding": func(p *ownerApproval) {
			p.Binding = json.RawMessage(`{"name":"github","kind":"github","baseUrl":"https://github.com"}`)
		},
		"github.com name": func(p *ownerApproval) {
			p.Binding = json.RawMessage(`{"name":"github.com","kind":"gitlab","baseUrl":"` + lab.source.BaseURL + `"}`)
		},
		"username author": func(p *ownerApproval) { p.Author = "someone" },
		"rebase method":   func(p *ownerApproval) { p.Method = "rebase" },
	} {
		p := f.mergeApproval()
		mutate(&p)
		if payload, refusal := f.prepare(t, p); payload != "" || refusal == "" {
			t.Errorf("%s: prepared %q", name, payload)
		}
	}
	if lab.apply.writes != 0 {
		t.Fatal("a replayed binding reached a GitLab write")
	}
	// The approved form still merges: the refusals above are not a broken fixture.
	f.grant(t, "merge", labHead)
	if status, data := f.write(t, forgeMergeRoute, "f10-control", f.mergeApproval()); status != 200 || outcomeOf(t, data).Outcome != forgeDone {
		t.Fatalf("control HTTP %d: %s", status, data)
	}
}

// Standing merges verify against gateway event evidence from the mandate's own instance.
func TestForgeGitLabStandingNeedsTheInstancesEvent(t *testing.T) {
	for _, tc := range []struct {
		name, source string
		moved        bool
		want         int
	}{
		{"event from lab", "lab", false, 200},
		{"same IDs from github", "", false, 403},
		{"same IDs from another instance", "other", false, 403},
		{"lab at a new URL", "lab", true, 403},
	} {
		t.Run(tc.name, func(t *testing.T) {
			lab := newFakeGitLabBroker(t, "lab")
			f := startGitLabApply(t, lab)
			m := f.mergeMandate()
			m.Standing = &ownerStanding{Kinds: []string{"pr_updated"}, Authors: []int64{555}}
			if refusal := f.sign(t, m); refusal != "" {
				t.Fatal(refusal)
			}
			if tc.moved {
				moved := newFakeGitLabBroker(t, "lab")
				moved.apply = newFakeGitLabApply(lab.apply.token)
				f.b.close()
				f.c.sources[0] = moved.source
				f.b, _ = startTestBroker(t, f.c, f.inbox, forgeClock)
				lab = moved
			}
			id := strings.Repeat("ab", 32)
			if err := writeJSON(defaultStateDir(f.inbox), filepath.Join(defaultStateDir(f.inbox), publishedEventName(id)),
				publishedEvent{tc.source, labRepo, labMRThread, labHead, []string{"pr_updated"}, 555}); err != nil {
				t.Fatal(err)
			}
			gitlabGrant(t, f.inbox, fakeNonce, map[string]any{"instance": "lab", "destination": lab.source.BaseURL, "repository": labRepo,
				"thread": labMRThread, "operations": []string{"merge"}, "head": labHead, "inbox_entry_id": id, "mandate_id": m.MandateID, "mandate_version": 1})
			a := f.mergeApproval()
			a.Host, a.Build, a.ViewerOrigin = "", "", ""
			payload, _ := json.Marshal(a)
			status, data := f.post(t, forgeMergeRoute, ownerForgeRequest{Schema: 1, ID: "f10-standing", Repository: labRepo, Thread: labMRThread,
				Action: forgeStandingAction, Payload: string(payload)})
			if status != tc.want && !(tc.want == 403 && !tc.moved && errorType(data) == approvalRequired) {
				t.Fatalf("HTTP %d: %s", status, data)
			}
			if (lab.apply.writes == 1) != (tc.want == 200) {
				t.Fatalf("%d writes", lab.apply.writes)
			}
		})
	}
}

// The apply token reports its expiry for Emacs's notice, and is never used for, or reachable by, a push.
func TestForgeGitLabApplyTokenChecksAndNoPush(t *testing.T) {
	lab := newFakeGitLabBroker(t, "lab")
	f := startGitLabApply(t, lab)
	forge := brokerClient(t, f.c.Forge.Socket)
	read := func() map[string]any {
		_, data := gitlabRequest(t, forge, http.MethodPost, forgeReadRoute, "",
			[]byte(`{"schema":1,"kind":"apply_check","instance":"lab","repository":"team/project"}`), lab)
		var facts map[string]any
		json.Unmarshal(data, &facts)
		return facts
	}
	if facts := read(); facts["ok"] != true || facts["token_expires_at"] != "2099-01-01" || facts["token_id"] != float64(91) {
		t.Fatalf("apply check %v", facts)
	}
	lab.apply.status["/personal_access_tokens/self"] = 401
	if facts := read(); facts["ok"] != false || facts["credential_rejected"] != true || facts["reason"] != "apply_token_rejected" {
		t.Fatalf("rejected apply check %v", facts)
	}
	// An apply-only instance has no push route: the token is never sent to receive-pack.
	f.b.close()
	c, inbox := f.c, f.inbox
	instance := c.Forge.Instances["lab"]
	instance.TokenFile, instance.Repositories = "", nil
	c.Forge.Instances["lab"] = instance
	b, err := openBroker(c, inbox, defaultStateDir(inbox), true, forgeClock)
	if err != nil {
		t.Fatal(err)
	}
	defer b.close()
	if hb, _ := json.Marshal(b.heartbeat()); !bytes.Contains(hb, []byte(`"apply_instances":["lab"]`)) || bytes.Contains(hb, []byte(`"instances":["lab"]`)) {
		t.Fatalf("heartbeat %s", hb)
	}
	before, _ := lab.counts()
	gitlabGrant(t, inbox, fakeNonce, gitlabScope(lab, forgePush))
	r, _ := http.NewRequest(http.MethodPost, "http://forge"+forgeGit+"/"+gitReceive, strings.NewReader(gitPacket(labLease+" "+labHead+" refs/heads/"+labBranch+"\x00 report-status")+"0000PACK"))
	r.Header.Set("X-Niwa-Run", fakeNonce)
	r.Header.Set("X-Niwa-Operation", "f10-push")
	r.Header.Set("Content-Type", gitReceiveMIME+"-request")
	response, err := brokerClient(t, c.Forge.Socket).Do(r)
	if err != nil {
		t.Fatal(err)
	}
	io.Copy(io.Discard, response.Body)
	response.Body.Close()
	if after, _ := lab.counts(); response.StatusCode < 400 || after != before {
		t.Fatalf("push on an apply-only instance: HTTP %d, %d requests", response.StatusCode, after-before)
	}
	if !b.holdsCredential(lab.apply.token) {
		t.Fatal("apply token missing from the scrubbed credential set")
	}
}

func TestForgeGitLabApplyStartupRefusals(t *testing.T) {
	for _, tc := range []struct {
		name   string
		mutate func(c *brokerConfig, lab *fakeGitLabBroker, root string)
	}{
		{"instance named github.com", func(c *brokerConfig, lab *fakeGitLabBroker, _ string) {
			lab.source.Name = "github.com"
			c.sources = []sourceConfig{lab.source}
			c.Forge.Instances["github.com"] = c.Forge.Instances["lab"]
			delete(c.Forge.Instances, "lab")
		}},
		{"apply token shared with the bot", func(c *brokerConfig, _ *fakeGitLabBroker, root string) {
			i := c.Forge.Instances["lab"]
			i.ApplyTokenFiles = map[string]string{labRepo: i.TokenFile}
			c.Forge.Instances["lab"] = i
		}},
		{"relative apply token", func(c *brokerConfig, _ *fakeGitLabBroker, _ string) {
			i := c.Forge.Instances["lab"]
			i.ApplyTokenFiles = map[string]string{labRepo: "apply-token"}
			c.Forge.Instances["lab"] = i
		}},
		{"uppercase apply project", func(c *brokerConfig, _ *fakeGitLabBroker, root string) {
			file := filepath.Join(root, "upper-token")
			os.WriteFile(file, []byte("glpat-upper"), 0600)
			i := c.Forge.Instances["lab"]
			i.ApplyTokenFiles = map[string]string{"Team/Project": file}
			c.Forge.Instances["lab"] = i
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			lab := newFakeGitLabBroker(t, "lab")
			c, inbox := gitlabBroker(t, lab)
			tc.mutate(&c, lab, filepath.Dir(inbox))
			if b, err := openBroker(c, inbox, defaultStateDir(inbox), true, forgeClock); err == nil {
				b.close()
				t.Fatal("accepted an invalid GitLab apply configuration")
			}
		})
	}
}
