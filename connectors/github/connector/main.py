"""GitHub.com connector: repository-wide intake and idempotent thread replies."""

from collections import OrderedDict
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import subprocess
import time
from urllib.error import HTTPError
from urllib.parse import quote, urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

from wire import (FetchError, MentionLinks, NETWORK_ERRORS, POLL_ERRORS, Rejected, reference_facts, reference_link,
                  retry_deadline, run, thread_rejection)


API = "https://api.github.com"
REPO = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+\Z")
LOGIN = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]*(?:\[bot\])?\Z")
THREAD = re.compile(r"(issue|pr|discussion):([1-9][0-9]*)\Z")
FETCH_COMMENT = re.compile(r"(comment|review-comment):([1-9][0-9]*)\Z")
FETCH_DISCUSSION_COMMENT = re.compile(r"discussion-comment:([A-Za-z0-9_+/=-]{1,128})\Z")
FETCH_OPENED = re.compile(r"(?:(issue|pr):([1-9][0-9]*):opened|discussion:([1-9][0-9]*):opened:(.+))\Z")
NEXT = re.compile(r'<([^>]+)>;\s*rel="next"')
ACTOR = " author { login ... on User { databaseId } ... on Bot { databaseId } }"
DISCUSSION = "id number body bodyHTML url createdAt closedAt locked lastEditedAt" + ACTOR
COMMENT = "id body bodyHTML url createdAt lastEditedAt" + ACTOR
PAGE = "pageInfo { hasNextPage endCursor }"
FULL = "application/vnd.github.full+json"
REVIEW_FULL = "application/vnd.github-commitcomment.full+json"
REVIEW_LIMIT = 32000


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def load_token():
    token = os.environ.get("GITHUB_TOKEN", "").strip()
    if not token:
        try:
            token = subprocess.run(["gh", "auth", "token", "--hostname", "github.com"],
                                   check=True, capture_output=True, text=True, timeout=5).stdout.strip()
        except subprocess.TimeoutExpired:
            raise TimeoutError from None
        except (OSError, subprocess.SubprocessError):
            pass
    if not token or any(char.isspace() for char in token):
        raise ValueError("Set GITHUB_TOKEN or authenticate gh for github.com")
    return token


def timestamp(text):
    return datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()


def since_arg(seconds):
    return datetime.fromtimestamp(seconds, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def check_repo(repo):
    if not isinstance(repo, str) or not REPO.fullmatch(repo) or repo.split("/")[1] in (".", ".."):
        raise ValueError("Repository must be a GitHub owner/repository")


def review_location(row):
    path = row.get("path")
    if not path:
        return {}
    file_only = row.get("subject_type") == "file"
    outdated = not file_only and not row.get("line") and row.get("original_line")
    prefix = "original_" if outdated else ""
    start, line = row.get(prefix + "start_line"), row.get(prefix + "line")
    side = "file" if file_only else row.get("side")
    if start and row.get("start_side") and row["start_side"] != side:
        line = f"{row['start_side']} {start}-{side} {line}"
        side = None
    elif start:
        line = f"{start}-{line}"
    revision = row.get(prefix + "commit_id") or row.get("commit_id")
    parts = (path, side, line, "(deleted)" if side == "LEFT" else "", "outdated" if outdated else "", revision)
    location = " ".join(str(part) for part in parts if part)
    hunk = row.get("diff_hunk") or ""
    room = 1200 - len(location) - 1
    if hunk and room > 2:
        # GitHub's review hunk ends at the commented line.
        location += "\n" + (hunk if len(hunk) <= room else "…\n" + hunk[2-room:])
    return dict(review_location=location[:1200])


def app_path(directory, repo):
    check_repo(repo)
    if not directory or not Path(directory).is_absolute():
        raise ValueError("Set NIWA_GITHUB_APP_DIR to an absolute directory")
    return Path(directory) / (repo.lower() + ".json")


def app_identity(data, repo):
    repo_id, account, login = data["repository_id"], data["account_id"], data["login"]
    token, permissions = data["token"], data["permissions"]
    now, expiry = time.time(), data["expires_at"]
    if (data["repository"] != repo.lower() or type(repo_id) is not int or repo_id <= 0
            or type(account) is not int or account <= 0 or not isinstance(permissions, dict)
            or not LOGIN.fullmatch(login) or not login.endswith("[bot]")
            or not isinstance(token, str) or not token or not token.isascii() or not token.isprintable()
            or " " in token or type(expiry) not in (int, float) or not 0 < expiry <= now + 3900):
        raise ValueError("Invalid GitHub App credential")
    if expiry <= now + 15:
        raise TimeoutError("GitHub App token expired")
    return repo_id, login, account, permissions


class Installation:
    """Read an atomically renewed host credential, never the App signing key."""

    def __init__(self, directory, repo, *, probe):
        self.path = app_path(directory, repo)
        self.repo = repo.lower()
        self.probe = probe
        self.identity, _ = self.read()

    def read(self):
        try:
            data = json.loads(self.path.read_bytes())
            return app_identity(data, self.repo), data["token"]
        except (FileNotFoundError, TimeoutError):
            # A reboot can start a watcher before the first host renewal.
            if not self.probe:
                raise TimeoutError("Waiting for GitHub App renewal") from None
            raise ValueError("Missing or expired GitHub App token; check the host renewal job") from None
        except (OSError, KeyError, TypeError, ValueError):
            raise ValueError("Invalid or unreadable GitHub App token; check the host renewal job") from None

    def token(self):
        identity, token = self.read()
        if identity != self.identity:
            raise ValueError("GitHub App identity or permissions changed; pause and retest the connection")
        return token


class HTTP:
    def __init__(self, token, opener=None):
        self.token = token
        self.headers = {"Accept": "application/vnd.github+json",
                        "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "Niwa-GitHub-Connector"}
        self.opener = opener or build_opener(NoRedirect()).open
        self.etags = OrderedDict()
        self.retry_at = {"rest": 0, "graphql": 0}

    def call(self, path, *, payload=None, cache=False, write=False, accept=None):
        url = API + path if path.startswith("/") else path
        parsed = urlsplit(url)
        if parsed.scheme != "https" or parsed.netloc != "api.github.com":
            raise ValueError("Invalid GitHub pagination URL")
        scope = "graphql" if parsed.path == "/graphql" else "rest"
        if time.monotonic() < self.retry_at[scope]:
            raise FetchError(429, self.retry_at[scope])
        headers = self.headers.copy()
        token = self.token() if callable(self.token) else self.token
        headers["Authorization"] = f"Bearer {token}"
        if accept:
            headers["Accept"] = accept
        key = (url, headers["Accept"])
        if cache and key in self.etags:
            headers["If-None-Match"] = self.etags[key][0]
        body = None
        if payload is not None:
            body = json.dumps(payload).encode()
            headers["Content-Type"] = "application/json"
        try:
            with self.opener(Request(url, data=body, headers=headers), timeout=12) as response:
                data = json.load(response)
                links = response.headers.get("Link", "")
                etag = response.headers.get("ETag")
                if cache and etag:
                    self.etags[key] = etag, data, links
                    self.etags.move_to_end(key)
                    if len(self.etags) > 256:
                        self.etags.popitem(last=False)
                return data, links, response.headers
        except HTTPError as err:
            with err:
                if err.code == 304 and cache and key in self.etags:
                    _, data, links = self.etags[key]
                    return data, links, err.headers
                limited = err.code in (429, 503) or (err.code == 403 and (
                    err.headers.get("Retry-After") or err.headers.get("X-RateLimit-Remaining") == "0"
                    or b"rate limit" in err.read(4096).lower()))
                deadline = 0
                if limited:
                    deadline = self.retry_at[scope] = retry_deadline(err.headers, 5 if err.code == 503 else 60)
                rejected = thread_rejection(err.code) if write else None
                if rejected:
                    raise rejected from None
                if write and err.code in (400, 401, 403, 405, 422, 429):
                    raise Rejected() from None
                raise FetchError(err.code, deadline) from None

    def pages(self, path, *, cache=False, accept=None):
        seen = set()
        while path:
            if path in seen:
                raise ValueError("GitHub pagination loop")
            seen.add(path)
            data, links, _ = self.call(path, cache=cache, accept=accept)
            if not isinstance(data, list):
                raise ValueError("Expected a GitHub result list")
            yield from data
            link = NEXT.search(links)
            path = link[1] if link else None

    def graph(self, query, variables, *, write=False):
        result, _, headers = self.call("/graphql", payload=dict(query=query, variables=variables), write=write)
        if result.get("errors"):
            errors = result["errors"]
            data = result.get("data") or {}
            types = {error.get("type") or (error.get("extensions") or {}).get("code") for error in errors}
            if "RATE_LIMITED" in types:
                reset_at = (data.get("rateLimit") or {}).get("resetAt")
                deadline = self.retry_at["graphql"] = retry_deadline(
                    headers, 60, reset=int(timestamp(reset_at)) if reset_at else None)
                raise FetchError(429, deadline)
            if write and not data.get("addDiscussionComment") and types <= {"FORBIDDEN", "NOT_FOUND"}:
                if types == {"NOT_FOUND"}:
                    raise Rejected(error="The forge could not find or show this discussion")
                raise Rejected()
            if not write and types == {"NOT_FOUND"}:
                raise FetchError(404)
            raise ValueError("GitHub GraphQL request failed")
        return result["data"]


class GitHub:
    def __init__(self, values, http=None, *, probe=False):
        repo = values.get("repository", "")
        check_repo(repo)
        self.owner, self.repo = repo.split("/")
        self.path = f"/repos/{repo}"
        self.app = None
        if http is None and "NIWA_GITHUB_APP_DIR" in os.environ:
            self.app = Installation(os.environ["NIWA_GITHUB_APP_DIR"], repo, probe=probe)
            self.http = HTTP(self.app.token)
            repo_id, self.login, self.account_id, permissions = self.app.identity
        else:
            self.http = http or HTTP(load_token())
            user, _, headers = self.http.call("/user")
            self.login = user["login"]
            self.account_id = user["id"]
        repository, _, _ = self.http.call(self.path)
        if self.app and repository["id"] != repo_id:
            raise ValueError("GitHub App token belongs to a different repository")
        self.source = f"github.com/{repository['id']}"
        mention = values.get("mention") or self.login
        if not isinstance(mention, str) or not LOGIN.fullmatch(mention):
            raise ValueError("Agent mention must be a GitHub login without @")
        self.mention_login = mention.lower()
        self.surfaces = {"issue": values.get("issues", True), "pr": values.get("pull_requests", True),
                         "discussion": values.get("discussions", False)}
        self.allow_ids = set(values.get("allow_users", []))
        self.block_ids = set(values.get("block_users", []))
        self.collaborators = values.get("allow_collaborators", False) is True
        self.interval = max(5, int(values.get("poll_seconds", 60)))
        if self.app:
            grants = {"issue": "issues", "pr": "pull_requests", "discussion": "discussions"}
            levels = {name: permissions.get(grants[name]) for name, enabled in self.surfaces.items() if enabled}
            if any(level not in ("read", "write") for level in levels.values()):
                raise ValueError("GitHub App token lacks access to a selected feed")
            # An installation can write Issues with repository.permissions.pull false.
            self.writable = {name for name, level in levels.items() if level == "write"}
            allowed = bool(self.writable)
        else:
            scopes = {part.strip() for part in headers.get("X-OAuth-Scopes", "").split(",") if part.strip()}
            allowed = (repository.get("permissions", {}).get("pull") is not False
                       and (not scopes or "repo" in scopes or (not repository.get("private") and "public_repo" in scopes)))
        for surface, enabled in (("issue", repository.get("has_issues")),
                                 ("discussion", repository.get("has_discussions"))):
            if self.surfaces[surface] and enabled is False:
                raise ValueError(f"GitHub {surface} surface is disabled for this repository")
        if not probe and (self.surfaces["issue"] or self.surfaces["pr"]):
            self.http.call(self.path + "/issues?state=all&per_page=1")
            self.http.call(self.path + "/issues/comments?per_page=1")
        if not probe and self.surfaces["discussion"]:
            try:
                self.http.graph("query($owner:String!,$repo:String!){repository(owner:$owner,name:$repo)"
                                "{discussions(first:1){totalCount}}}", self.variables())
            except FetchError as err:
                if not err.retry_at or not (self.surfaces["issue"] or self.surfaces["pr"]):
                    raise
            except NETWORK_ERRORS:
                if not (self.surfaces["issue"] or self.surfaces["pr"]):
                    raise
        # Publishing and approved replies go to the publish helper; this process itself only holds a read token.
        command = os.environ.get("NIWA_GITHUB_PUBLISH_COMMAND")
        self.publisher = json.loads(command) if command and self.app and not probe else None
        if self.publisher is not None and not (isinstance(self.publisher, list) and self.publisher
                                               and all(isinstance(part, str) for part in self.publisher)):
            raise ValueError("NIWA_GITHUB_PUBLISH_COMMAND must be a JSON array of strings")
        self.can_post = (not repository.get("archived") and not repository.get("disabled")
                         and any(self.surfaces.values()) and (allowed or self.publisher is not None))
        self.publish_to = (repo, repository["default_branch"]) if self.publisher else None

    def publish(self, message):
        """Forward an approved publish message to the publish helper; its answer is the result."""
        try:
            done = subprocess.run(self.publisher, input=json.dumps(message), capture_output=True, text=True,
                                  timeout=900)
            result = json.loads(done.stdout)
            if isinstance(result, dict) and result.get("state") in ("sent", "not_sent", "gone", "unknown"):
                return result
        except (OSError, ValueError, subprocess.SubprocessError):
            pass
        return dict(state="unknown", error="Publisher did not answer; check the repository")

    def variables(self, **args):
        return dict(owner=self.owner, repo=self.repo, **args)

    def allowed(self, facts):
        author = facts.get("author_id")
        login = facts.get("author_login")
        if type(author) is not int or author in self.block_ids:
            return False
        if author in self.allow_ids:
            return True
        if not self.collaborators or not isinstance(login, str) or not LOGIN.fullmatch(login):
            return False
        data, _, _ = self.http.call(self.path + f"/collaborators/{quote(login, safe='')}/permission")
        if not isinstance(data, dict):
            raise ValueError("GitHub collaborator permission could not be verified")
        if data.get("permission") == "none":
            return False
        if (data.get("user") or {}).get("id") != author or data.get("permission") not in (
                "read", "triage", "write", "maintain", "admin"):
            raise ValueError("GitHub collaborator permission could not be verified")
        return True

    def event(self, row, thread, event_id, kind, when, *, graph=False, lifecycle=False):
        author = row.get("author" if graph else "user") or {}
        author_id = author.get("databaseId" if graph else "id")
        body = row.get("body") or ""
        if not when:
            return None
        if lifecycle:
            body = ("Pull request merged." if kind == "pr_merged" else "Thread closed.")
        updated = row.get("lastEditedAt" if graph else "updated_at")
        edited = not lifecycle and updated is not None and (graph or timestamp(updated) != timestamp(when))
        links = MentionLinks("https://github.com", "user-mention", LOGIN)
        html = row.get("bodyHTML" if graph else "body_html")
        if not lifecycle and not edited and isinstance(html, str):
            links.feed(html)
            links.close()
        return timestamp(when), dict(event_id=event_id, thread_id=thread, edited=edited,
                                     opening_edit_checked=True, mention_links=sorted(links.logins),
                                     remote_order=row.get("id") or row.get("number") or event_id,
                                     facts=dict(author_id=author_id, author_login=author.get("login"),
                                                body=body, kind=kind, surface=thread.split(":")[0],
                                                url=row.get("url" if graph else "html_url")))

    def mentions(self, event):
        # GitHub can leave @slug[bot] unlinked or link just @slug to an unrelated account.
        if self.app and self.mention_login == self.login.lower():
            body = event["facts"]["body"]
            return body.startswith("@") and body.split(None, 1)[0].lower() == "@" + self.mention_login
        return self.mention_login in event.get("mention_links", ())

    @staticmethod
    def surface(issue):
        return "pr" if "pull_request" in issue else "issue"

    def scans(self):
        scans = {}
        if self.surfaces["issue"] or self.surfaces["pr"]:
            scans["issues and PRs"] = (("issue", "pr"), self.rest_events)
        if self.surfaces["pr"]:
            scans["inline PR comments"] = (("pr",), self.review_comments)
        if self.surfaces["discussion"]:
            scans["discussions"] = (("discussion",), self.discussion_events)
        return scans

    def rest_events(self, since):
        since_text = since_arg(int(since) - 1)  # GitHub's since filter is exclusive.
        parents = {}
        params = urlencode(dict(state="all", since=since_text, sort="updated", direction="desc", per_page=100))
        for issue in self.http.pages(self.path + "/issues?" + params, cache=True, accept=FULL):
            number, surface = issue["number"], self.surface(issue)
            parents[number] = surface
            if not self.surfaces[surface]:
                continue
            thread = f"{surface}:{number}"
            merged = issue.get("pull_request", {}).get("merged_at")
            closed = issue.get("closed_at")
            for event_id, kind, when in ((f"{thread}:opened", "opened", issue.get("created_at")),
                                         (f"{thread}:merged", "pr_merged", merged),
                                         (f"{thread}:closed:{closed}", "thread_closed", closed)):
                event = self.event(issue, thread, event_id, kind, when, lifecycle=kind != "opened")
                if event:
                    yield event
        params = urlencode(dict(since=since_text, sort="updated", direction="desc", per_page=100))
        prefix = API + self.path + "/issues/"
        for comment in self.http.pages(self.path + "/issues/comments?" + params, cache=True, accept=FULL):
            issue_url = comment["issue_url"]
            if not issue_url.lower().startswith(prefix.lower()):
                raise ValueError("GitHub comment points outside the configured repository")
            number = int(issue_url[len(prefix):])
            if number not in parents:
                issue, _, _ = self.http.call(self.path + f"/issues/{number}", cache=True)
                parents[number] = self.surface(issue)
            surface = parents[number]
            if self.surfaces[surface]:
                event = self.event(comment, f"{surface}:{number}", f"comment:{comment['id']}",
                                   "comment", comment.get("created_at"))
                if event:
                    yield event

    def review_comments(self, since):
        params = urlencode(dict(since=since_arg(int(since) - 1), sort="updated", direction="desc", per_page=100))
        prefix = API + self.path + "/pulls/"
        for comment in self.http.pages(self.path + "/pulls/comments?" + params, cache=True, accept=REVIEW_FULL):
            url = comment["pull_request_url"]
            if not url.lower().startswith(prefix.lower()):
                raise ValueError("GitHub review comment points outside the configured repository")
            number = int(url[len(prefix):])
            event = self.event(comment, f"pr:{number}", f"review-comment:{comment['id']}",
                               "comment", comment.get("created_at"))
            if event:
                event[1]["reply_to"] = comment.get("in_reply_to_id")
                event[1]["facts"].update(review_location(comment))
                if (event[1]["reply_to"] and comment.get("subject_type") != "file"
                        and not (comment.get("line") or comment.get("original_line"))):
                    event[1]["needs_position"] = True
                yield event

    def reference(self, event):
        surface, number = self.parse_thread(event["thread_id"])
        if surface == "discussion":
            return {}
        path = "pull" if surface == "pr" else "issues"
        url = f"https://github.com/{self.owner}/{self.repo}/{path}/{number}"
        prefixes = ("issuecomment-", "discussion_r") if surface == "pr" else ("issuecomment-",)
        selected = reference_link(event["facts"]["body"], url, prefixes)
        parent = ("discussion_r", event["reply_to"]) if type(event.get("reply_to")) is int else None
        selected = selected or parent
        if selected is None:
            return {}
        facts = self.reference_comment(event, number, url, selected)
        if parent and selected != parent and event.get("needs_position"):
            try:
                location = self.reference_comment(event, number, url, parent).get("review_location")
                if location:
                    facts["review_location"] = location
            except POLL_ERRORS:
                pass  # Keep the explicit quote even if the parent is inaccessible.
        return facts

    def reference_comment(self, event, number, url, selected):
        prefix, remote_id = selected
        inline = prefix == "discussion_r"
        event_prefix = "review-comment" if inline else "comment"
        if event["event_id"] == f"{event_prefix}:{remote_id}":
            return {}
        collection = "pulls" if inline else "issues"
        try:
            row, _, _ = self.http.call(f"{self.path}/{collection}/comments/{remote_id}", cache=True)
        except FetchError as err:
            if thread_rejection(err.status):
                return {}
            raise
        if not isinstance(row, dict) or row.get("id") != remote_id or row.get("minimized"):
            return {}
        link = row.get("pull_request_url" if inline else "issue_url")
        if not isinstance(link, str) or link.lower() != f"{API}{self.path}/{collection}/{number}".lower():
            return {}
        facts = reference_facts(row.get("body"), f"{url}#{prefix}{remote_id}")
        if inline and remote_id == event.get("reply_to") and event.get("needs_position"):
            facts.update(review_location(row))
        return facts

    def graph_pages(self, query, variables, *path):
        cursor = None
        seen = set()
        while True:
            data = self.http.graph(query, dict(variables, after=cursor))
            for key in path:
                data = data[key]
            yield from data["nodes"]
            if not data["pageInfo"]["hasNextPage"]:
                return
            cursor = data["pageInfo"]["endCursor"]
            if not cursor or cursor in seen:
                raise ValueError("GitHub GraphQL pagination loop")
            seen.add(cursor)

    def discussion_events(self, since):
        query = ("query($owner:String!,$repo:String!,$after:String){repository(owner:$owner,name:$repo)"
                 "{discussions(first:50,after:$after,orderBy:{field:UPDATED_AT,direction:DESC}){nodes{"
                 + DISCUSSION + " updatedAt} " + PAGE + "}}}")
        for discussion in self.graph_pages(query, self.variables(), "repository", "discussions"):
            if timestamp(discussion["updatedAt"]) < since:
                break
            thread = f"discussion:{discussion['number']}"
            for kind, when in (("opened", discussion["createdAt"]), ("thread_closed", discussion["closedAt"])):
                event = self.event(discussion, thread, f"{thread}:{kind}:{when}", kind, when,
                                   graph=True, lifecycle=kind != "opened")
                if event:
                    yield event
            for comment in self.discussion_comments(discussion["id"]):
                event = self.event(comment, thread, f"discussion-comment:{comment['id']}",
                                   "comment", comment["createdAt"], graph=True)
                if event:
                    yield event

    def discussion_comments(self, node):
        query = ("query($id:ID!,$after:String){node(id:$id){... on Discussion"
                 "{comments(first:100,after:$after){nodes{" + COMMENT
                 + " replies(first:1){totalCount}} " + PAGE + "}}}}")
        replies = ("query($id:ID!,$after:String){node(id:$id){... on DiscussionComment"
                   "{replies(first:100,after:$after){nodes{" + COMMENT + "} " + PAGE + "}}}}")
        for comment in self.graph_pages(query, dict(id=node), "node", "comments"):
            yield comment
            if comment["replies"]["totalCount"]:
                yield from self.graph_pages(replies, dict(id=comment["id"]), "node", "replies")

    def parse_thread(self, thread):
        match = THREAD.fullmatch(thread) if isinstance(thread, str) else None
        if not match:
            raise Rejected(error="Invalid GitHub thread ID")
        return match[1], int(match[2])

    def discussion(self, number):
        query = ("query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo)"
                 "{discussion(number:$number){id locked closedAt}}}")
        data = self.http.graph(query, self.variables(number=number))["repository"]["discussion"]
        if not data:
            raise Rejected(error="The forge could not find or show this discussion")
        return data

    def target(self, thread):
        surface, number = self.parse_thread(thread)
        if not self.surfaces[surface]:
            raise Rejected(error="This GitHub surface is disabled")
        # Issues and PRs share a comment endpoint; enforce the narrower grant here.
        if self.app and surface not in self.writable and not (self.publisher and surface != "discussion"):
            raise Rejected(error="This GitHub surface is read-only for the App")
        if surface == "discussion":
            discussion = self.discussion(number)
            if discussion.get("locked"):
                raise Rejected(error="Discussion is locked")
            if discussion.get("closedAt"):
                raise Rejected(error="Discussion is closed")
            return surface, discussion["id"]
        path = self.path + f"/issues/{number}"
        try:
            issue, _, _ = self.http.call(path)
        except FetchError as err:
            if err.status == 410:
                raise Rejected("gone", "The forge reports that the thread is gone") from None
            raise
        if self.surface(issue) != surface:
            raise Rejected()
        if issue.get("locked"):
            raise Rejected(error="Thread is locked")
        if issue.get("state") == "closed":
            raise Rejected(error="Thread is closed")
        return surface, path + "/comments"

    def review(self, thread_id):
        match = THREAD.fullmatch(thread_id) if isinstance(thread_id, str) else None
        if not match or match[1] != "pr" or not self.surfaces["pr"]:
            return None
        number = match[2]
        pull, _, _ = self.http.call(f"{self.path}/pulls/{number}")
        name = f"{self.owner}/{self.repo}"
        try:
            repo = pull["base"]["repo"]
            base, head = pull["base"]["sha"], pull["head"]["sha"]
            if (type(pull["number"]) is not int or str(pull["number"]) != number
                    or type(repo["id"]) is not int or f"github.com/{repo['id']}" != self.source
                    or not isinstance(repo["full_name"], str) or repo["full_name"].lower() != name.lower()
                    or not all(re.fullmatch(r"[0-9a-fA-F]{40}", sha) for sha in (base, head))):
                return None
        except (KeyError, TypeError):
            return None
        text = f"{name} PR #{number}\nbase {base}\nhead {head}\n"
        try:
            comparison, _, _ = self.http.call(f"{self.path}/compare/{base}...{head}")
        except POLL_ERRORS:
            return text + "[diff unavailable; GitHub comparison requires Contents read access]"
        try:
            # Unpaginated compare returns the latest commit last even over the 250-commit limit.
            if comparison["base_commit"]["sha"] != base or comparison["commits"][-1]["sha"] != head:
                return None
        except (KeyError, TypeError, IndexError):
            return None
        files = comparison.get("files")
        if not isinstance(files, list) or not files:
            return text + "[diff unavailable: missing file list]"
        if len(files) >= 300 or len(files) != pull.get("changed_files"):
            text += "[partial diff: file list may be incomplete]\n"
        for file in files:
            if len(text) > REVIEW_LIMIT:
                break
            if not isinstance(file, dict) or not file.get("filename"):
                text += "[partial diff: missing file details]\n"
                continue
            old = file.get("previous_filename")
            path = f"{old} -> {file['filename']}" if old else file["filename"]
            text += f"\n{file.get('status', 'changed')} {path}\n"
            patch = file.get("patch")
            if not isinstance(patch, str) or not patch:
                text += "[partial diff: patch missing (binary or omitted)]\n"
                continue
            text += patch[:REVIEW_LIMIT] + "\n"
            for kind, sign in (("additions", "+"), ("deletions", "-")):
                if kind in file and patch.count("\n" + sign) + patch.startswith(sign) != file[kind]:
                    text += "[partial diff: patch may be truncated]\n"
                    break
        if len(text) > REVIEW_LIMIT:
            notice = "\n[partial diff: truncated at 32000 characters]"
            return text[:REVIEW_LIMIT - len(notice)] + notice
        return text

    def fetch(self, event_id):
        source = f"{self.owner}/{self.repo}".lower()
        if match := FETCH_COMMENT.fullmatch(event_id):
            return self.fetch_comment(match[1], int(match[2]))
        if match := FETCH_DISCUSSION_COMMENT.fullmatch(event_id):
            if not self.surfaces["discussion"]:
                return None
            data = self.http.graph("query($id:ID!){node(id:$id){... on DiscussionComment"
                                   "{id body deletedAt isMinimized discussion{repository{nameWithOwner}}}}}",
                                   dict(id=match[1]))
            row = data.get("node") or {}
            repo = ((row.get("discussion") or {}).get("repository") or {}).get("nameWithOwner")
            if (row.get("id") == match[1] and isinstance(repo, str) and repo.lower() == source
                    and not (row.get("deletedAt") or row.get("isMinimized"))):
                return row.get("body")
        elif match := FETCH_OPENED.fullmatch(event_id):
            if match[3] and self.surfaces["discussion"]:
                query = ("query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo)"
                         "{nameWithOwner discussion(number:$number){number body createdAt}}}")
                data = self.http.graph(query, self.variables(number=int(match[3])))
                repo = data.get("repository") or {}
                row = repo.get("discussion") or {}
                if ((repo.get("nameWithOwner") or "").lower() == source and row.get("number") == int(match[3])
                        and row.get("createdAt") == match[4]):
                    return row.get("body")
            elif match[1] and self.surfaces[match[1]]:
                row, _, _ = self.http.call(self.path + f"/issues/{match[2]}")
                repo = API + self.path
                if (isinstance(row, dict) and row.get("number") == int(match[2]) and self.surface(row) == match[1]
                        and row.get("repository_url", repo).lower() == repo.lower()):
                    return row.get("body")
        return None

    def fetch_comment(self, kind, remote_id):
        inline = kind == "review-comment"
        if not (self.surfaces["pr"] or (not inline and self.surfaces["issue"])):
            return None
        collection, key = ("pulls", "pull_request_url") if inline else ("issues", "issue_url")
        row, _, _ = self.http.call(f"{self.path}/{collection}/comments/{remote_id}")
        if not isinstance(row, dict) or row.get("id") != remote_id or row.get("minimized"):
            return None
        prefix = f"{API}{self.path}/{collection}/"
        link = row.get(key) or ""
        if not isinstance(link, str) or not link.lower().startswith(prefix.lower()):
            return None
        number = link[len(prefix):]
        if not re.fullmatch(r"[1-9][0-9]*", number):
            return None
        if not inline and not all((self.surfaces["issue"], self.surfaces["pr"])):
            # Issue comments on PR conversations use the same REST endpoint as issue comments.
            url = (row.get("html_url") or "").lower()
            web = f"https://github.com/{self.owner}/{self.repo}".lower()
            for surface, path in (("issue", "issues"), ("pr", "pull")):
                if url == f"{web}/{path}/{number}#issuecomment-{remote_id}":
                    return row.get("body") if self.surfaces[surface] else None
            return None
        return row.get("body")

    def find(self, thread, marker, account):
        surface, number = self.parse_thread(thread)
        if surface == "discussion":
            posts = self.discussion_comments(self.discussion(number)["id"])
        else:
            posts = self.http.pages(self.path + f"/issues/{number}/comments?per_page=100")
        for row in posts:
            author = row.get("author" if surface == "discussion" else "user") or {}
            if (author.get("databaseId" if surface == "discussion" else "id") == account
                    and (row.get("body") or "").endswith("\n\n" + marker)):
                return self.remote(row, surface)
        return None

    @staticmethod
    def remote(row, surface):
        return dict(remote_id=str(row["id"]), url=row["url" if surface == "discussion" else "html_url"])

    def post(self, target, body):
        surface, destination = target
        if surface == "discussion":
            data = self.http.graph("mutation($input:AddDiscussionCommentInput!){addDiscussionComment(input:$input)"
                                   "{comment{id url}}}", dict(input=dict(discussionId=destination, body=body)),
                                   write=True)
            row = data["addDiscussionComment"]["comment"]
        elif self.publisher:
            sent = self.publish(dict(type="reply", destination=API + destination, body=body))
            if sent["state"] != "sent":
                raise Rejected(sent["state"], sent.get("error", "The publish helper did not post this reply"))
            row = dict(id=sent["remote_id"], html_url=sent["url"])
        else:
            row, _, _ = self.http.call(destination, payload=dict(body=body), write=True)
        return self.remote(row, surface)


if __name__ == "__main__":
    run(GitHub)
