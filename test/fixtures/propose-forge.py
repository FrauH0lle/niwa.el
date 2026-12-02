"""Loopback GitHub for publisher ERT; refs are read from real Git repos."""

import base64
import json
import os
import subprocess
import sys
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlsplit

root = Path(sys.argv[1])
state_file = root / "forge.json"


def sha(repo, ref):
    result = subprocess.run(
        ["git", "-C", root / repo, "rev-parse", "--verify", ref],
        capture_output=True, text=True, check=False,
    )
    return result.stdout.strip() if result.returncode == 0 else None


class Forge(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def respond(self, status, value):
        raw = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("X-OAuth-Scopes", "public_repo, workflow")
        self.end_headers()
        self.wfile.write(raw)

    def request_json(self):
        return json.loads(self.rfile.read(int(self.headers["Content-Length"])))

    def receive_pack(self):
        expected = "Basic " + base64.b64encode(b"agent:ghp_fixture").decode()
        if self.headers.get("Authorization") != expected:
            return self.respond(401, {})
        size = self.headers["Content-Length"]
        if json.loads(state_file.read_text()).get("reject_workflow_push"):
            # GitHub's report for a token without the workflow scope.
            request = self.rfile.read(int(size))
            ref = request[4:int(request[:4], 16)].split(b"\0")[0].split(b" ")[2].decode()
            lines = ["unpack ok\n", f"ng {ref} refusing to allow a Personal Access Token to create or update "
                     "workflow `.github/workflows/check.yml` without `workflow` scope\n"]
            body = "".join(f"{len(line) + 4:04x}{line}" for line in lines).encode() + b"0000"
            self.send_response(200)
            self.send_header("Content-Type", "application/x-git-receive-pack-result")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        env = dict(os.environ, GIT_PROJECT_ROOT=str(root), GIT_HTTP_EXPORT_ALL="1",
                   REQUEST_METHOD="POST", PATH_INFO="/fork/git-receive-pack", REMOTE_USER="agent",
                   CONTENT_TYPE=self.headers["Content-Type"], CONTENT_LENGTH=size)
        reply = subprocess.run(["git", "http-backend"], env=env,
                               input=self.rfile.read(int(size)), capture_output=True, check=True)
        headers, body = reply.stdout.split(b"\r\n\r\n", 1)
        self.send_response(200)
        for header in headers.decode().splitlines():
            name, value = header.split(":", 1)
            self.send_header(name, value.strip())
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def model(self):
        request = self.request_json()
        if any(message["role"] == "tool" for message in request["messages"]):
            message = {"role": "assistant", "content": "The pull request is ready."}
            reason = "stop"
        elif any(tool["function"]["name"] == "Propose" for tool in request.get("tools", [])):
            deadline = time.monotonic() + 10
            while not (root / "phone-model-release").exists():
                if time.monotonic() >= deadline:
                    return self.respond(504, {"error": {"message": "Phone model release timed out"}})
                time.sleep(0.01)
            message = {"role": "assistant", "content": None, "tool_calls": [{
                "id": "phone-proposal", "type": "function", "function": {
                    "name": "Propose", "arguments": json.dumps({
                        "title": "Fix result", "body": "Review the phone request."}),
                },
            }]}
            reason = "tool_calls"
        else:
            return self.respond(400, {"error": {"message": "Missing Propose tool"}})
        return self.respond(200, {"choices": [{"message": message, "finish_reason": reason}]})

    def dispatch(self):
        if self.command == "POST" and self.path == "/v1/chat/completions":
            return self.model()
        with (root / "calls").open("a") as log:
            log.write(f"{self.command} {self.path}\n")
        if self.command == "POST" and self.path == "/agent/project.git/git-receive-pack":
            return self.receive_pack()
        account = {"Bearer ghp_fixture": "agent", "Bearer github_pat_owner": "owner"}.get(
            self.headers.get("Authorization")
        )
        if not account:
            return self.respond(401, {})
        account_id = 99 if account == "agent" else 98
        parsed = urlsplit(self.path)
        path = unquote(parsed.path)
        state = json.loads(state_file.read_text())
        prs = state.setdefault("prs", [])
        if self.command == "POST" and path == "/graphql":
            # The PR's title and body history, as GitHub's userContentEdits and RenamedTitleEvent.
            number = self.request_json()["variables"]["number"]
            pr = next((pr for pr in prs if pr["number"] == number), None)
            if not pr:
                return self.respond(200, {"data": {"repository": {"pullRequest": None}}})
            return self.respond(200, {"data": {"repository": {"pullRequest": {
                "userContentEdits": {"nodes": pr.get("edits", [])},
                "timelineItems": {"nodes": pr.get("renames", [])}}}}})
        if self.command != "GET":
            with (root / "writes").open("a") as log:
                log.write(f"{self.command} {path}\n")
        if self.command == "GET" and path == "/user":
            login = state.get("owner_login", "owner") if account == "owner" else account
            return self.respond(200, {"login": login, "id": account_id})
        if self.command == "GET" and path == "/repos/owner/project":
            return self.respond(200, {
                "id": 1, "full_name": "owner/project", "private": False,
                "default_branch": "main", "permissions": {
                    "push": (state.get("owner_can_push", True) if account == "owner"
                             else state.get("agent_can_push", False)), "admin": False,
                },
            })
        if self.command == "GET" and path == "/repos/agent/project":
            if state.get("fork_missing"):
                return self.respond(404, {})
            return self.respond(200, {
                "full_name": "agent/project", "fork": True,
                "owner": {"login": "agent", "id": 99},
                "parent": {"id": state.get("fork_parent", 1), "full_name": "owner/project"},
                "permissions": {"push": True},
            })
        if self.command == "GET" and "/git/matching-refs/heads/" in path:
            _, _, login, repo, _, _, branch = path.split("/", 6)
            if repo == "project" and login in ("agent", "owner"):
                oid = sha("fork" if login == "agent" else "upstream", branch)
                return self.respond(200, [{"ref": f"refs/{branch}", "object": {"sha": oid, "type": "commit"}}] if oid else [])
        if self.command == "GET" and "/git/ref/heads/" in path:
            _, _, login, repo, _, _, branch = path.split("/", 6)
            if repo == "project" and login in ("agent", "owner"):
                oid = sha("fork" if login == "agent" else "upstream", branch)
                if oid:
                    return self.respond(200, {"ref": f"refs/{branch}", "object": {"sha": oid}})
        if self.command == "GET" and path == "/repos/owner/project/pulls/31":
            return self.respond(200, {
                "number": 31, "state": state.get("source_state", "open"),
                "merged": state.get("source_merged", False),
                "merge_commit_sha": state.get("source_merge_sha"),
                "head": {"sha": sha("upstream", "refs/pull/31/head")},
                "base": {"ref": state.get("source_base", "main"),
                         "repo": {"full_name": state.get("source_repo", "owner/project")}},
            })
        if self.command == "GET" and path.startswith("/repos/owner/project/pulls/"):
            for pr in prs:
                if str(pr["number"]) == path.rsplit("/", 1)[1]:
                    if pr["state"] == "open":
                        pr["head"]["sha"] = sha("fork", f"refs/heads/{pr['head']['ref']}")
                    return self.respond(200, pr)
        if self.command == "GET" and path == "/repos/owner/project/pulls":
            # Like GitHub, filter by the head repository's owner, not by the caller.
            owner, _, branch = parse_qs(parsed.query).get("head", [""])[0].partition(":")
            results = [pr for pr in prs if pr["head"]["ref"] == branch
                       and pr["head"]["repo"]["full_name"].split("/")[0] == owner]
            for pr in results:
                if pr["state"] == "open":
                    pr["head"]["sha"] = sha("fork" if account == "agent" else "upstream", f"refs/heads/{branch}")
            return self.respond(200, results)
        if self.command == "POST" and path == "/repos/owner/project/forks":
            if account != "agent" or not state.get("fork_missing"):
                return self.respond(422, {})
            self.request_json()
            state["fork_missing"] = False
            pr, status = {}, 202
        elif self.command == "POST" and path == "/repos/owner/project/pulls":
            if state.get("disconnect_before_write"):
                self.close_connection = True
                return
            data = self.request_json()
            if (account == "agent") != data["head"].startswith("agent:"):
                return self.respond(422, {})
            branch = data["head"].removeprefix(f"{account}:")
            if any(pr["head"]["ref"] == branch for pr in prs):
                return self.respond(422, {})
            oid = sha("fork" if account == "agent" else "upstream", f"refs/heads/{branch}")
            if oid and (account == "owner" or data["maintainer_can_modify"] is False):
                pr = {
                    "number": len(prs) + 1, "state": "open", "closed_at": None,
                    "merged_at": None, "title": data["title"], "body": data["body"],
                    "user": {"id": account_id},
                    "head": {"ref": branch, "sha": oid, "repo": {"full_name": f"{account}/project"}},
                    "base": {"ref": data["base"], "repo": {"full_name": "owner/project"}},
                }
                prs.append(pr)
                status = 201
            else:
                return self.respond(422, {})
        elif self.command == "PATCH" and path.startswith("/repos/owner/project/pulls/"):
            pr = next((pr for pr in prs if str(pr["number"]) == path.rsplit("/", 1)[1]), None)
            if not pr or pr["state"] != "open":
                return self.respond(422, {})
            data = self.request_json()
            # A maintainer edit can land just before this PATCH.
            edit = state.pop("edit_before_patch", None)
            for login, text in ([("maintainer", dict(pr, **edit))] if edit else []) + [(account, data)]:
                if text["title"] != pr["title"]:
                    renames = pr.setdefault("renames", [])
                    renames.append({"id": f"r{len(renames)}", "actor": {"login": login}, "previousTitle": pr["title"]})
                if text["body"] != pr["body"]:
                    edits = pr.setdefault("edits", [])
                    edits.append({"id": f"e{len(edits)}", "editor": {"login": login}, "diff": text["body"]})
                pr.update(title=text["title"], body=text["body"])
            status = 200
        else:
            return self.respond(404, {})
        temp = state_file.with_suffix(".tmp")
        temp.write_text(json.dumps(state))
        os.replace(temp, state_file)
        if state.get("disconnect") in (self.command, path):
            self.close_connection = True
            return
        self.respond(status, pr)

    do_GET = do_POST = do_PATCH = dispatch


with HTTPServer(("127.0.0.1", 0), Forge) as server:
    print(server.server_port, flush=True)
    server.serve_forever()
