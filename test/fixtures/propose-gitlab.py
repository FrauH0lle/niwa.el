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
from pathlib import Path


ROOT = Path(sys.argv[1])
UPSTREAM = ROOT / "team/project.git"
FORK = ROOT / "bot/project.git"
BOT = "fake-gitlab-bot"
OWNER = "fake-gitlab-owner"
READER = "fake-gitlab-reader"
PROJECTS = {"team/project": UPSTREAM, "19": UPSTREAM, "bot/project": FORK, "43": FORK}
MRS = []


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
        if not split.path.startswith("/gitlab/"):
            return self.reply(404, {})
        path = split.path.removeprefix("/gitlab")
        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if not path.startswith("/api/v4/"):
            return self.git_http(path, split.query, raw)
        path = path.removeprefix("/api/v4")
        token = self.headers.get("PRIVATE-TOKEN")
        if token not in (BOT, OWNER, READER):
            return self.reply(401, {})
        uid = 42 if token == BOT else 11
        with (ROOT / "requests").open("a") as log:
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
        project = PROJECTS.get(urllib.parse.unquote(match[1]))
        action = match[2]
        if not project or not project.is_dir():
            return self.reply(404, {})
        pid = 19 if project == UPSTREAM else 43
        if not action:
            return self.reply(200, dict(id=pid, path_with_namespace="team/project" if pid == 19 else "bot/project",
                                        default_branch="main", archived=False, forking_access_level="enabled",
                                        ci_config_path="ci/custom.yml", forked_from_project={"id": 19},
                                        permissions=dict(project_access=None, group_access={"access_level": 20})))
        if action == "/members/all/42":
            return self.reply(200, dict(id=42, access_level=20))
        if action.startswith("/repository/branches/"):
            branch = urllib.parse.unquote(action.removeprefix("/repository/branches/"))
            try:
                oid = git(project, "rev-parse", "--verify", f"refs/heads/{branch}")
            except subprocess.CalledProcessError:
                return self.reply(404, {})
            return self.reply(200, dict(name=branch, protected=branch == "main", can_push=token == OWNER,
                                        commit=dict(id=oid)))
        if action == "/fork" and self.command == "POST" and token == BOT and pid == 19:
            subprocess.run(["git", "clone", "--bare", str(UPSTREAM), str(FORK)], check=True, capture_output=True)
            git(FORK, "config", "http.receivepack", "true")
            return self.reply(201, {"id": 43})
        if action == "/merge_requests" and self.command == "GET" and pid == 19:
            source_branch = urllib.parse.parse_qs(split.query)["source_branch"][0]
            results = [dict(source_project_id=99, source_branch=source_branch)]
            for mr in MRS:
                if mr["source_branch"] == source_branch:
                    repo = UPSTREAM if mr["source_project_id"] == 19 else FORK
                    result = dict(mr, sha=git(repo, "rev-parse", f"refs/heads/{source_branch}"))
                    if mr["iid"] == 1 and (ROOT / "mr-state").exists():
                        state = (ROOT / "mr-state").read_text().strip()
                        result.update(state=state, closed_at="2026-01-02T00:00:00Z",
                                      merged_at="2026-01-02T00:00:00Z" if state == "merged" else None)
                    results.append(result)
            return self.reply(200, results)
        if action == "/merge_requests" and self.command == "POST":
            data = json.loads(raw)
            if data["target_project_id"] != 19 or (pid, token) not in ((19, OWNER), (43, BOT)):
                return self.reply(403, {})
            mr = dict(data, iid=len(MRS) + 1, source_project_id=pid, state="opened",
                      author={"id": uid}, closed_at=None, merged_at=None)
            MRS.append(mr)
            return self.reply(201, mr)
        if action.startswith("/merge_requests/") and self.command in ("GET", "PUT"):
            iid = int(action.rsplit("/", 1)[1])
            if self.command == "GET" and iid == 12:
                return self.reply(200, dict(iid=12, state="opened", target_project_id=19,
                                            target_branch="main", sha=git(UPSTREAM, "rev-parse", "refs/merge-requests/12/head")))
            mr = next((item for item in MRS if item["iid"] == iid), None)
            if mr and self.command == "GET":
                repo = UPSTREAM if mr["source_project_id"] == 19 else FORK
                return self.reply(200, dict(mr, sha=git(repo, "rev-parse", f"refs/heads/{mr['source_branch']}")))
            if mr and self.command == "PUT" and mr["author"]["id"] == uid and pid == 19:
                mr.update(json.loads(raw))
                return self.reply(200, mr)
        return self.reply(404, {})

    def git_http(self, path, query, raw):
        push = "receive-pack" in path or "receive-pack" in query
        token = (BOT if path.startswith("/bot/") else OWNER) if push else READER
        basic = "Basic " + base64.b64encode(f"oauth2:{token}".encode()).decode()
        if self.headers.get("Authorization") != basic:
            return self.reply(401, {})
        with (ROOT / "requests").open("a") as log:
            log.write(f"git {'push' if push else 'fetch'} {'fork' if path.startswith('/bot/') else 'upstream'}\n")
        environment = dict(os.environ, GIT_PROJECT_ROOT=str(ROOT), GIT_HTTP_EXPORT_ALL="1",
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
context.load_cert_chain(ROOT / "server.pem", ROOT / "server.key")
server.socket = context.wrap_socket(server.socket, server_side=True)
print(server.server_address[1], flush=True)
server.serve_forever()
