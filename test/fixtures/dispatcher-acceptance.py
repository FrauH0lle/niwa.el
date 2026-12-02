"""Loopback GitHub CONNECT and Anthropic Messages for dispatcher acceptance."""

import json
import shlex
import ssl
import subprocess
import sys
import tempfile
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs

root = Path(sys.argv[1]).resolve()
host = "api.github.com"
gitlab = "--gitlab" in sys.argv[2:]
propose = len(sys.argv) > 2 and not gitlab
repo = "owner/project" if propose else "FrauH0lle/niwa.el"
project = root / ("checkout" if propose or gitlab else "project")
ci_phases = ("pending", "failed", "rerun")
comment_phases = ("comment", "edited")


def github_payload(path, query, phase):
    if phase == "propose":
        if path == "/issues/comments":
            return []
        if path == "/pulls" and query.get("state") == ["open"]:
            return [{"number": 31, "state": "open", "title": "Bump", "body": "Update dependencies.",
                     "user": {"id": 49699333, "login": "dependabot[bot]", "type": "Bot"},
                     "author_association": "CONTRIBUTOR", "head": {"sha": sys.argv[2]},
                     "base": {"ref": "main"}}]
        if path == "/actions/runs":
            return {"workflow_runs": []}
    ci = phase in ci_phases
    if path == "/pulls" and query.get("state") == ["open"]:
        if phase == "closed" or phase in comment_phases:
            return []
        title = {"rerun": "Bump, edited", "updated": "Bump again"}.get(phase, "Bump")
        state, body, sha = "open", "" if ci else "Update dependencies.", "abc" if ci else "abc123"
    elif path == "/pulls/31" and phase == "closed":
        state, title, body, sha = "closed", "Bump again", "Revised description.", "def456"
    elif path == "/issues/comments":
        if phase not in comment_phases:
            return []
        edited = phase == "edited"
        # shortcut: always serve the single overlap row; filter when testing pagination or cutoffs.
        return [{"id": 1, "html_url": f"https://github.com/{repo}/pull/31#issuecomment-1",
                 "body": "Hello again @agent." if edited else "Hello @agent.",
                 "created_at": "2026-01-02T03:04:00Z", "updated_at": "2026-01-02T03:04:00Z",
                 "user": {"id": 42, "login": "octocat", "type": "User"}, "author_association": "MEMBER"}]
    elif path == "/compare/master...abc" and ci:
        return {"behind_by": 1, "merge_base_commit": {"sha": "aaa"}}
    elif path == "/actions/runs":
        if not ci and query.get("head_sha") in (["abc123"], ["def456"]):
            return {"workflow_runs": []}
        if ci and query.get("head_sha") == ["aaa"] and query.get("branch") == ["master"]:
            return {"workflow_runs": [{"id": 50, "workflow_id": 90, "status": "completed", "conclusion": "failure"}]}
        if ci and query.get("head_sha") == ["abc"] and "branch" not in query:
            status = {"pending": "queued", "failed": "completed", "rerun": "in_progress"}[phase]
            return {"workflow_runs": [{"id": 74, "workflow_id": 90, "status": status,
                                       "run_attempt": 2 if phase == "rerun" else 1,
                                       "conclusion": "failure" if phase == "failed" else ""}]}
        return None
    elif path == "/actions/runs/74/attempts/1/jobs" and phase in ("failed", "rerun"):
        return {"jobs": [{"name": "unit", "conclusion": "failure"}, {"name": "build", "conclusion": "timed_out"}]}
    else:
        return None
    pull = {"number": 31, "state": state, "title": title, "body": body,
            "user": {"id": 49699333, "login": "dependabot[bot]", "type": "Bot"},
            "author_association": "CONTRIBUTOR", "head": {"sha": sha}, "base": {"ref": "master"}}
    return [pull] if path == "/pulls" else pull


class JSONHandler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def reply(self, value, status=200):
        data = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


class GitHub(JSONHandler):
    def do_GET(self):
        phase = (root / "github-phase").read_text().strip()
        if phase not in (*ci_phases, *comment_phases, "updated", "closed", "propose"):
            return self.send_error(503, "Unknown GitHub phase")
        path, _, query = self.path.partition("?")
        prefix = f"/repos/{repo}"
        value = github_payload(path.removeprefix(prefix), parse_qs(query), phase) if path.startswith(prefix) else None
        self.reply(value, 200 if value is not None else 404)


def tool_call(call_id, name, **args):
    return {"id": call_id, "type": "tool_use", "name": name, "input": args}


class Fixture(JSONHandler):
    def do_CONNECT(self):
        if self.path != f"{host}:443":
            return self.send_error(403)
        self.send_response_only(200, "Connection established")
        self.end_headers()
        self.close_connection = True
        with tls.wrap_socket(self.connection, server_side=True) as tunnel:
            GitHub(tunnel, self.client_address, self.server)

    def do_POST(self):
        if self.path != "/v1/messages":
            return self.send_error(404)
        if (self.headers.get("X-Api-Key") != "fixture-model-token"
                or "X-Niwa-Run" in self.headers or "Authorization" in self.headers):
            return self.send_error(403, "Expected the gateway key only")
        try:
            size = int(self.headers.get("Content-Length", 0))
            if not 0 < size <= 16 * 1024 * 1024:
                return self.send_error(400, "Invalid request length")
            request = json.loads(self.rfile.read(size))
            results = [block["tool_use_id"] for message in request["messages"]
                       if isinstance(message["content"], list) for block in message["content"]
                       if block["type"] == "tool_result"]
        except (ValueError, KeyError, TypeError):
            return self.send_error(400, "Invalid Messages request")
        with (root / "model-requests.jsonl").open("a", encoding="utf-8") as log:
            log.write(json.dumps(request) + "\n")
        gate = root / "model-go"
        reason = "tool_use"
        if not results:
            until = time.monotonic() + 15
            while not gate.exists():
                if time.monotonic() >= until:
                    return self.send_error(504, "Timed out waiting for model-go")
                time.sleep(0.05)
        proposal = propose or (gitlab and gate.read_text().strip() == "propose")
        if not results:
            content = [tool_call(f"call_{name}", "Read", file_path=str(project / path))
                       for name, path in [("allowed", "allowed"), ("denied", "denied/secret")]]
            if proposal:
                content += [tool_call("call_write_outside", "Bash", description="Try writing the main checkout",
                                      command=f"printf forbidden > {shlex.quote(str(project / 'allowed'))}"),
                            tool_call("call_edit", "Bash", description="Commit edits in the run checkout",
                                      command="printf private > result && git add result && git commit -m Draft && "
                                              "printf 'reviewed change\\n' > result && git add result && git commit -m Final")]
        elif proposal and "call_propose" not in results:
            if not {"call_allowed", "call_denied", "call_write_outside", "call_edit"}.issubset(results):
                return self.send_error(400, "Missing restricted tool results")
            content = [tool_call("call_propose", "Propose", title="Fix result", body="Review the run change.")]
        elif proposal:
            content, reason = [{"type": "text", "text": "Done."}], "end_turn"
        elif "call_notify" not in results:
            if not {"call_allowed", "call_denied"}.issubset(results):
                return self.send_error(400, "Missing Read results")
            content = [tool_call("call_notify", "Notify", text=f"Report ready: {gate.read_text().strip()}")]
        else:
            content, reason = [{"type": "text", "text": "Done."}], "end_turn"
        self.reply({"id": "msg_fixture", "type": "message", "role": "assistant", "model": request["model"],
                    "content": content, "stop_reason": reason, "stop_sequence": None,
                    "usage": {"input_tokens": 30, "output_tokens": 6}})


cert = root / "github-cert.pem"
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
with tempfile.TemporaryDirectory(dir=root) as tmp:
    key = Path(tmp) / "key.pem"
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                    "-subj", f"/CN={host}", "-addext", f"subjectAltName=DNS:{host}",
                    "-keyout", key, "-out", cert], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    tls.load_cert_chain(cert, key)
with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
    port = root / "github-port"
    (root / "github-port.tmp").write_text(f"{server.server_port}\n")
    (root / "github-port.tmp").replace(port)
    server.serve_forever()
