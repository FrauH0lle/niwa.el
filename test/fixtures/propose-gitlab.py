"""Loopback GitLab API and real git-http-backend for the Emacs and broker publishers."""

import base64
import http.server
import json
import os
import re
import ssl
import subprocess
import sys
import urllib.parse
from datetime import datetime, timezone
from pathlib import Path


ROOT = Path(sys.argv[1])
BOT = "fake-gitlab-bot"
OWNER = "fake-gitlab-owner"
READER = "fake-gitlab-reader"
CHAIN = "--chain" in sys.argv[3:]
INSTANCES = {name: [] for name in (("gitlab-a", "gitlab-b") if CHAIN else ("gitlab",))}


def git(repo, *args):
    return subprocess.check_output(["git", f"--git-dir={repo}", *args], text=True).strip()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def handle(self):
        try:
            super().handle()
        except (BrokenPipeError, ConnectionResetError):
            pass

    def reply(self, status, data):
        body = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def request(self):
        split = urllib.parse.urlsplit(self.path)
        instance, _, rest = split.path.lstrip("/").partition("/")
        if instance not in INSTANCES or not rest:
            return self.reply(404, {})
        self.root = ROOT / instance if CHAIN else ROOT
        self.suffix = "-" + instance if CHAIN else ""
        upstream = self.root / "team/project.git"
        fork = self.root / "bot/project.git"
        mrs = INSTANCES[instance]
        path = "/" + rest
        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if not path.startswith("/api/v4/"):
            return self.git_http(path, split.query, raw)
        path = path.removeprefix("/api/v4")
        token = self.headers.get("PRIVATE-TOKEN", "")
        if CHAIN:
            if not token.endswith(self.suffix):
                return self.reply(401, {})
            token = token.removesuffix(self.suffix)
            if token == "poll":
                return self.poll(path, urllib.parse.parse_qs(split.query), instance, upstream)
        if token not in (BOT, OWNER, READER):
            return self.reply(401, {})
        uid = 42 if token == BOT else 11
        with (self.root / "requests").open("a") as log:
            log.write(f"{self.command} {path}\n")
        if path == "/personal_access_tokens/self":
            return self.reply(200, dict(id={BOT: 71, OWNER: 72, READER: 73}[token],
                                        user_id=uid, active=True, revoked=False, expires_at="2099-01-01",
                                        scopes=["read_repository" if token == READER else "api"]))
        if token == READER:
            return self.reply(403, {})
        if path == "/user":
            return self.reply(200, dict(id=uid, username="bot" if token == BOT else "owner",
                                        state="active", locked=False, external=False, email="primary@example.test",
                                        commit_email="private@noreply.example.test", can_create_project=True))
        if path == "/metadata":
            return self.reply(200, dict(enterprise=False))
        if path == "/version":
            return self.reply(200, dict(version="18.11.0"))
        match = re.fullmatch(r"/projects/([^/]+)(/.*)?", path)
        if not match:
            return self.reply(404, {})
        project = {"team/project": upstream, "19": upstream, "bot/project": fork, "43": fork}.get(
            urllib.parse.unquote(match[1]))
        action = match[2]
        if not project or not project.is_dir():
            return self.reply(404, {})
        pid = 19 if project == upstream else 43
        if not action:
            return self.reply(200, dict(id=pid, path_with_namespace="team/project" if pid == 19 else "bot/project",
                                        default_branch="main", archived=False, forking_access_level="enabled",
                                        ci_config_path="ci/custom.yml", forked_from_project={"id": 19},
                                        permissions=dict(project_access=None, group_access={"access_level": 20})))
        if action == "/members/all/42":
            return self.reply(200, dict(id=42, access_level=20))
        if action == "/members/all/11":
            level = self.root / "owner-level"
            return self.reply(200, dict(id=11, access_level=int(level.read_text()) if level.exists() else 30))
        if action.startswith("/repository/branches/"):
            branch = urllib.parse.unquote(action.removeprefix("/repository/branches/"))
            try:
                oid = git(project, "rev-parse", "--verify", f"refs/heads/{branch}")
            except subprocess.CalledProcessError:
                return self.reply(404, {})
            return self.reply(200, dict(name=branch, protected=branch == "main", can_push=token == OWNER,
                                        commit=dict(id=oid)))
        if action == "/fork" and self.command == "POST" and token == BOT and pid == 19:
            subprocess.run(["git", "clone", "--bare", str(upstream), str(fork)], check=True, capture_output=True)
            git(fork, "config", "http.receivepack", "true")
            return self.reply(201, {"id": 43})
        if action == "/merge_requests" and self.command == "GET" and pid == 19:
            source_branch = urllib.parse.parse_qs(split.query)["source_branch"][0]
            results = [dict(source_project_id=99, source_branch=source_branch)]
            for mr in mrs:
                if mr["source_branch"] == source_branch:
                    repo = upstream if mr["source_project_id"] == 19 else fork
                    result = dict(mr, sha=git(repo, "rev-parse", f"refs/heads/{source_branch}"))
                    if mr["iid"] == 1 and (self.root / "mr-state").exists():
                        state = (self.root / "mr-state").read_text().strip()
                        result.update(state=state, closed_at="2026-01-02T00:00:00Z",
                                      merged_at="2026-01-02T00:00:00Z" if state == "merged" else None)
                    results.append(result)
            return self.reply(200, results)
        if action == "/merge_requests" and self.command == "POST":
            data = json.loads(raw)
            if data["target_project_id"] != 19 or (pid, token) not in ((19, OWNER), (43, BOT)):
                return self.reply(403, {})
            mr = dict(data, iid=len(mrs) + 1, source_project_id=pid, state="opened",
                      author={"id": uid}, closed_at=None, merged_at=None)
            mrs.append(mr)
            if CHAIN:
                (self.root / "published.json").write_text(json.dumps(mr))
            return self.reply(201, mr)
        if action.startswith("/merge_requests/") and self.command in ("GET", "PUT"):
            iid = int(action.rsplit("/", 1)[1])
            if self.command == "GET" and iid == 12:
                return self.reply(200, dict(iid=12, state="opened", target_project_id=19,
                                            target_branch="main", sha=git(upstream, "rev-parse", "refs/merge-requests/12/head")))
            mr = next((item for item in mrs if item["iid"] == iid), None)
            if mr and self.command == "GET":
                repo = upstream if mr["source_project_id"] == 19 else fork
                return self.reply(200, dict(mr, lock_version=mr.get("lock_version", 0),
                                            sha=git(repo, "rev-parse", f"refs/heads/{mr['source_branch']}")))
            if mr and self.command == "PUT" and mr["author"]["id"] == uid and pid == 19:
                data = json.loads(raw)
                version = mr.get("lock_version", 0)
                # Like GitLab 19.7+, a stale lock_version leaves the title and description alone.
                if data.pop("lock_version", version) != version:
                    return self.reply(409, {"message": "409 Conflict"})
                if any(data.get(key, mr.get(key)) != mr.get(key) for key in ("title", "description")):
                    mr["lock_version"] = version + 1
                mr.update(data)
                return self.reply(200, mr)
        return self.reply(404, {})

    def poll(self, path, query, instance, upstream):
        phase = (ROOT / "gitlab-phase").read_text().strip()
        project = "/projects/team%2Fproject"
        mrs = project + "/merge_requests"
        if path == "/version":
            return self.reply(200, {"version": "18.11.0"})
        if path == "/personal_access_tokens/self":
            return self.reply(200, {"id": 74, "scopes": ["read_api"], "expires_at": "2099-01-01"})
        if path == mrs:
            if query.get("author_id") == ["42"] or (phase == "note" and instance == "gitlab-a"):
                return self.reply(200, [{"iid": 12, "state": "opened", "author": {"id": 42}}])
            return self.reply(200, [])
        if path == mrs + "/12":
            head = git(upstream, "rev-parse", "refs/merge-requests/12/head")
            title = "Updated dependency" if phase == "propose" and instance == "gitlab-b" else "Bump dependency"
            return self.reply(200, dict(iid=12, title=title, description="Dependency update",
                                        state="opened", target_branch="main", diff_refs={"head_sha": head},
                                        author={"id": 42, "username": "dependency-bot"}))
        if path == mrs + "/12/notes" and instance == "gitlab-a" and phase == "note":
            at = datetime.now(timezone.utc).isoformat()
            return self.reply(200, [dict(id=101, body="Please check @team/agents",
                                         author={"id": 42, "username": "note-author"},
                                         created_at=at, updated_at=at)])
        if path == project + "/issues":
            return self.reply(200, [])
        return self.reply(404, {})

    def git_http(self, path, query, raw):
        push = "receive-pack" in path or "receive-pack" in query
        token = (BOT if path.startswith("/bot/") else OWNER) if push else READER
        basic = "Basic " + base64.b64encode(f"oauth2:{token}{self.suffix}".encode()).decode()
        if self.headers.get("Authorization") != basic:
            return self.reply(401, {})
        with (self.root / "requests").open("a") as log:
            log.write(f"git {'push' if push else 'fetch'} {'fork' if path.startswith('/bot/') else 'upstream'}\n")
        environment = dict(os.environ, GIT_PROJECT_ROOT=str(self.root), GIT_HTTP_EXPORT_ALL="1",
                           PATH_INFO=path, REQUEST_METHOD=self.command, QUERY_STRING=query,
                           CONTENT_TYPE=self.headers.get("Content-Type", ""), CONTENT_LENGTH=str(len(raw)))
        result = subprocess.run(["git", "http-backend"], input=raw, env=environment,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True).stdout
        headers, body = result.split(b"\r\n\r\n", 1)
        pairs = [line.decode().split(": ", 1) for line in headers.splitlines()]
        self.send_response(next((int(value.split()[0]) for name, value in pairs if name == "Status"), 200))
        for name, value in pairs:
            if name.lower() not in ("status", "content-length"):
                self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = do_POST = do_PUT = request


server = http.server.ThreadingHTTPServer((sys.argv[2], 0), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
if CHAIN:
    for args in (
        ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=GitLab fixture CA",
         "-out", "ca.pem", "-keyout", "ca.key", "-addext", "basicConstraints=critical,CA:TRUE",
         "-addext", "keyUsage=critical,keyCertSign"],
        ["req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=127.0.0.1",
         "-out", "server.csr", "-keyout", "server.key", "-addext", "subjectAltName=IP:127.0.0.1"],
        ["x509", "-req", "-in", "server.csr", "-out", "server.pem", "-days", "1",
         "-CA", "ca.pem", "-CAkey", "ca.key", "-copy_extensions", "copy"],
    ):
        subprocess.run(["openssl", *args], cwd=ROOT, check=True, capture_output=True)
context.load_cert_chain(ROOT / "server.pem", ROOT / "server.key")
server.socket = context.wrap_socket(server.socket, server_side=True)
print(server.server_address[1], flush=True)
server.serve_forever()
