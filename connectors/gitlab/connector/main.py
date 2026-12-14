"""GitLab connector: issue and merge request notes within one project."""

from collections import OrderedDict
from datetime import datetime, timezone
import json
import os
import re
import time
from urllib.error import HTTPError
from urllib.parse import quote, parse_qsl, urlencode, urlsplit, urlunsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

from wire import (OFFER_LIMIT, POLL_ERRORS, REVIEW_LIMIT, FetchError, MentionLinks, Rejected, defer,
                  reference_facts, reference_link, retry_deadline, run, thread_rejection)


PROJECT = re.compile(r"(?:[1-9][0-9]*|[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+)\Z")
LOGIN = re.compile(r"[A-Za-z0-9_.-]+\Z")
THREAD = re.compile(r"(issue|mr):([1-9][0-9]*)\Z")
FETCH_EVENT = re.compile(r"(issue|mr):([1-9][0-9]*):(?:note:([1-9][0-9]*)|opened:(.+))\Z")
NEXT = re.compile(r'<([^>]+)>;\s*rel="next"')
QUICK_ACTION = re.compile(r"(?m)^\s*/[A-Za-z]")
COLLECTIONS = {"issue": "issues", "mr": "merge_requests"}
LIFECYCLE = {"mr_merged": "Merge request merged.", "thread_closed": "Thread closed."}
MEMBERSHIP_TTL = 300


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def load_token():
    token = os.environ.get("GITLAB_TOKEN", "").strip()
    if not token or any(char.isspace() for char in token):
        raise ValueError("Set GITLAB_TOKEN for this connector process")
    return token


def origin(value):
    if not isinstance(value, str):
        raise ValueError("GitLab origin must be an HTTPS URL without a path")
    uri = urlsplit(value)
    if (uri.scheme != "https" or not uri.hostname or uri.username is not None
            or uri.path not in ("", "/") or uri.query or uri.fragment):
        raise ValueError("GitLab origin must be an HTTPS URL without credentials or a path")
    return f"https://{uri.netloc.lower()}"


def timestamp(text):
    return datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()


def review_path(row):
    old, new = row.get("old_path"), row.get("new_path")
    if row.get("deleted_file"):
        return f"{old or new} (deleted)"
    if old and new and old != new:
        return f"{old} -> {new} (renamed)"
    return old or new or "?"


def review_location(note, current_head):
    position = note.get("position")
    if not isinstance(position, dict) or not position:
        return None
    parts = [review_path(position)]
    lines = position.get("line_range")
    if not isinstance(lines, dict) or not all(isinstance(lines.get(k), dict) for k in ("start", "end")):
        lines = dict(start=position, end=position)
    start, end = lines["start"], lines["end"]
    for side in (("new", "old") if start.get("type") == "new" else ("old", "new")):
        key = side + "_line"
        first, last = (point.get(key) if point.get("type") in (None, side) else None for point in (start, end))
        if first and last and first != last:
            parts.append(f"{side} {first}-{last}")
        elif first or last:
            parts.append(f"{side} {first or last}")
    head = position.get("head_sha")
    if position.get("base_sha"):
        parts.append(f"base {position['base_sha']}")
    if head:
        parts.append(f"head {head}")
    if note.get("outdated") or position.get("outdated") or (head and current_head and head != current_head):
        parts.append("outdated")
    text = "; ".join(parts)
    excerpt = note.get("diff_hunk") or position.get("diff_hunk") or position.get("diff") or note.get("diff")
    if isinstance(excerpt, str) and excerpt:
        text += "\n" + excerpt[:1201]
    return text if len(text) <= 1200 else text[:1197] + "..."


class HTTP:
    def __init__(self, host, token, opener=None):
        self.host = host
        self.headers = {"PRIVATE-TOKEN": token, "Accept": "application/json",
                        "User-Agent": "Niwa-GitLab-Connector"}
        self.opener = opener or build_opener(NoRedirect()).open
        self.etags = OrderedDict()
        self.retry_at = {}

    def call(self, path, *, payload=None, cache=False, write=False):
        url = self.host + "/api/v4" + path if path.startswith("/") else path
        uri = urlsplit(url)
        if f"{uri.scheme}://{uri.netloc}" != self.host or not uri.path.startswith("/api/v4/"):
            raise ValueError("Invalid GitLab pagination URL")
        endpoint = uri.path.split("/")[3:]
        scope = endpoint[0]
        if scope == "projects" and len(endpoint) > 2:
            scope = endpoint[2]  # Member and discussion/note reads have independent limits.
            if len(endpoint) > 4 and endpoint[4] in ("notes", "discussions"):
                scope = "notes"
        if time.monotonic() < self.retry_at.get(scope, 0):
            raise FetchError(429, self.retry_at[scope])
        headers = self.headers.copy()
        if cache and url in self.etags:
            headers["If-None-Match"] = self.etags[url][0]
        body = None
        if payload is not None:
            body = json.dumps(payload).encode()
            headers["Content-Type"] = "application/json"
        try:
            with self.opener(Request(url, data=body, headers=headers), timeout=12) as response:
                data = json.load(response)
                header = response.headers
                etag = header.get("ETag")
                if cache and etag:
                    self.etags[url] = etag, data, header
                    self.etags.move_to_end(url)
                    if len(self.etags) > 256:
                        self.etags.popitem(last=False)
                return data, header
        except HTTPError as err:
            with err:
                if err.code == 304 and cache and url in self.etags:
                    return self.etags[url][1:]
                deadline = 0
                if err.code in (429, 503):
                    deadline = self.retry_at[scope] = retry_deadline(err.headers, 5 if err.code == 503 else 60)
                rejected = thread_rejection(err.code) if write else None
                if rejected:
                    raise rejected from None
                if write and err.code in (400, 401, 403, 405, 422, 429):
                    raise Rejected() from None
                raise FetchError(err.code, deadline) from None

    def pages(self, path, *, cache=False):
        next_path = path
        seen = set()
        while next_path:
            if next_path in seen:
                raise ValueError("GitLab pagination loop")
            seen.add(next_path)
            rows, headers = self.call(next_path, cache=cache)
            if not isinstance(rows, list):
                raise ValueError("Expected a GitLab result list")
            yield from rows
            link = NEXT.search(headers.get("Link", ""))
            page = headers.get("X-Next-Page", "")
            if link:
                next_path = link[1]
            elif page.isdecimal():
                uri = urlsplit(path)
                query = dict(parse_qsl(uri.query), page=page)
                next_path = urlunsplit(uri._replace(query=urlencode(query)))
            else:
                next_path = None


class GitLab:
    def __init__(self, values, http=None, *, probe=False):
        host = origin(values.get("host", "https://gitlab.com"))
        project = values.get("project", "")
        if (not isinstance(project, str) or not PROJECT.fullmatch(project)
                or any(part in (".", "..") for part in project.split("/"))):
            raise ValueError("Project must be a GitLab project path or numeric ID")
        self.http = http or HTTP(host, load_token())
        user, _ = self.http.call("/user")
        account_id = user.get("id") if isinstance(user, dict) else None
        if type(account_id) is not int or account_id <= 0:
            raise ValueError("GitLab /user did not return a valid account ID")
        project, _ = self.http.call("/projects/" + quote(project, safe=""))
        project_id = project["id"]
        self.project_id = project_id
        self.source = f"{host}/{project_id}"
        self.path = f"/projects/{project_id}"
        self.web = project["web_url"].rstrip("/")
        self.project_path = project["path_with_namespace"]
        self.login = user["username"]
        self.account_id = account_id
        mention = values.get("mention") or self.login
        if not isinstance(mention, str) or not LOGIN.fullmatch(mention):
            raise ValueError("Agent mention must be a GitLab username without @")
        self.mention_login = mention.lower()
        self.custom_mention = bool(values.get("mention"))
        self.alias_identity = None
        self.surfaces = {"issue": values.get("issues", True), "mr": values.get("merge_requests", True)}
        self.allow_ids = set(values.get("allow_users", []))
        self.block_ids = set(values.get("block_users", []))
        self.members = values.get("allow_members", False) is True
        self.member_cache = {}
        self.member_failures = {}
        self.interval = max(5, int(values.get("poll_seconds", 60)))
        for surface, enabled in self.surfaces.items():
            if not probe and enabled:
                self.http.call(self.path + f"/{COLLECTIONS[surface]}?scope=all&per_page=1")
        self.can_post = (not project.get("archived") and user.get("state", "active") == "active"
                         and any(self.surfaces.values()))

    def local_admission(self, author):
        if type(author) is not int or author in self.block_ids:
            return False
        if author in self.allow_ids:
            return True
        if not self.members:
            return False
        return None

    def allowed(self, facts):
        author = facts.get("author_id")
        decision = self.local_admission(author)
        if decision is not None:
            return decision
        _, decision = self.member_cache.get(author, (0, None))
        return decision

    def prepare_authors(self, facts):
        now = time.monotonic()
        self.member_cache = {author: entry for author, entry in self.member_cache.items() if entry[0] > now}
        candidates = dict.fromkeys(row["author_id"] for row in facts if self.local_admission(row["author_id"]) is None)
        failures = self.member_failures = {author: failure for author, failure in self.member_failures.items()
                                           if author in candidates}
        if now < self.http.retry_at.get("members", 0):
            return
        fresh = [author for author in candidates if author not in self.member_cache and author not in failures]
        retries = sorted((author for author in failures if failures[author][1] <= now),
                         key=lambda author: failures[author][1])
        fresh_limit = OFFER_LIMIT - min(len(retries), max(1, OFFER_LIMIT // 10))
        for author in (fresh[:fresh_limit] + retries)[:OFFER_LIMIT]:
            try:
                allowed = self.check_member(author)
            except POLL_ERRORS as err:
                defer(failures, author, err)
                if isinstance(err, FetchError) and err.retry_at:
                    break
            else:
                failures.pop(author, None)
                self.member_cache[author] = (time.monotonic() + MEMBERSHIP_TTL, allowed)

    def check_member(self, author):
        try:
            member, _ = self.http.call(self.path + f"/members/all/{author}")
        except FetchError as err:
            if err.status == 404:
                return False
            raise
        if not isinstance(member, dict):
            raise ValueError("GitLab member access could not be verified")
        access = member.get("access_level")
        expires = member.get("expires_at")
        if member.get("id") != author or type(access) is not int or not member.get("state"):
            raise ValueError("GitLab member access could not be verified")
        return (access >= 10 and member["state"] == "active"
                and (not expires or expires > datetime.now(timezone.utc).date().isoformat()))

    def mentions(self, event):
        # None defers a possible mention to the poll's render budget.
        body = event["facts"]["body"]
        return None if f"@{self.mention_login}" in body.lower() else False

    @property
    def mention_identity(self):
        if not self.custom_mention:
            return self.account_id, 0
        if self.alias_identity is not None and time.monotonic() < self.alias_identity[1]:
            return self.alias_identity
        return None

    def resolve_mention(self):
        # A bare configured handle resolves organization aliases in project context.
        users = self.rendered_users(f"@{self.mention_login}")
        if users is None or len(users) != 1:
            raise ValueError("Could not resolve the configured GitLab mention")
        self.alias_identity = (next(iter(users)), time.monotonic() + MEMBERSHIP_TTL)
        return self.alias_identity

    def render_mention(self, event, user_id):
        users = self.rendered_users(event["facts"]["body"])
        return None if users is None else user_id in users

    def rendered_users(self, body):
        try:
            data, _ = self.http.call("/markdown", payload=dict(text=body, gfm=True, project=self.project_path))
        except FetchError as err:
            if 400 <= err.status < 500 and err.status not in (408, 425, 429):
                return None  # The refusal settles this offer but is not a successful render.
            raise
        if not isinstance(data, dict) or not isinstance(data.get("html"), str):
            raise ValueError("Invalid GitLab Markdown response")
        links = MentionLinks(self.http.host, "gfm-project_member", LOGIN, require_user=True)
        links.feed(data["html"])
        links.close()
        return links.user_ids

    def event(self, row, thread, event_id, kind, when, url):
        if not when:
            return None
        author = row.get("author") or {}
        author_id = author.get("id")
        body = LIFECYCLE.get(kind, row.get("body", row.get("description"))) or ""
        updated = row.get("updated_at")
        edited = kind not in LIFECYCLE and updated is not None and timestamp(updated) != timestamp(when)
        return timestamp(when), dict(event_id=event_id, thread_id=thread, edited=edited,
                                     opening_edit_checked=True,
                                     remote_order=row.get("id") or row.get("iid") or event_id,
                                     facts=dict(author_id=author_id, author_login=author.get("username"),
                                                kind=kind, surface=thread.split(":")[0], url=url, body=body))

    def scans(self):
        return {surface: ((surface,), lambda since, surface=surface: self.events(since, surface))
                for surface, enabled in self.surfaces.items() if enabled}

    def events(self, since, surface):
        updated = datetime.fromtimestamp(int(since) - 1, timezone.utc).isoformat()
        query = urlencode(dict(scope="all", updated_after=updated, order_by="updated_at", sort="desc", per_page=100))
        path = self.path + "/" + COLLECTIONS[surface]
        # Normal notes touch the parent, including issues without recent field changes.
        for parent in self.http.pages(path + "?" + query, cache=True):
            if surface == "issue" and parent.get("issue_type", "issue") != "issue":
                continue
            iid = parent["iid"]
            thread = f"{surface}:{iid}"
            url = parent["web_url"]
            opened = parent.get("created_at")
            merged = parent.get("merged_at") if surface == "mr" else None
            closed = merged or parent.get("closed_at")
            for event_id, kind, when in ((f"{thread}:opened:{opened}", "opened", opened),
                                         (f"{thread}:merged", "mr_merged", merged),
                                         (f"{thread}:thread_closed:{closed}", "thread_closed", closed)):
                event = self.event(parent, thread, event_id, kind, when, url)
                if event:
                    yield event
            target = f"{path}/{iid}"
            notes = (self.discussion_notes(target) if surface == "mr"
                     else ((note, None) for note in self.notes(target, cache=True)))
            for note, root in notes:
                created = note["created_at"]
                if timestamp(created) < since:
                    if surface == "issue":  # Only the /notes collection is ordered by creation time.
                        break
                    continue
                if not self.public_note(note):
                    continue
                event = self.event(note, thread, f"{thread}:note:{note['id']}", "comment",
                                   created, f"{url}#note_{note['id']}")
                if event:
                    anchor = note
                    if root and self.public_note(root):
                        event[1]["reply_context"] = reference_facts(root.get("body"), f"{url}#note_{root['id']}")
                        if not note.get("position"):
                            anchor = root
                    if surface == "mr" and (location := review_location(anchor, parent.get("sha"))):
                        event[1]["facts"]["review_location"] = location
                    yield event

    def parse_thread(self, thread):
        match = THREAD.fullmatch(thread) if isinstance(thread, str) else None
        if not match:
            raise Rejected(error="Invalid GitLab thread ID")
        return self.path + f"/{COLLECTIONS[match[1]]}/{match[2]}", match[1], match[2]

    def target(self, thread):
        path, surface, _ = self.parse_thread(thread)
        if not self.surfaces[surface]:
            raise Rejected(error="This GitLab surface is disabled")
        try:
            parent, _ = self.http.call(path)
        except FetchError as err:
            if err.status == 410:
                raise Rejected("gone", "The forge reports that the thread is gone") from None
            raise
        if parent.get("moved_to_id"):
            raise Rejected(error="Issue moved; the connector did not follow it")
        if parent.get("discussion_locked"):
            raise Rejected(error="Thread is locked")
        if parent.get("state") in ("closed", "merged"):
            raise Rejected(error="Thread is closed")
        return path, parent["web_url"]

    def notes(self, path, *, cache=False):
        return self.http.pages(path + "/notes?sort=desc&order_by=created_at&per_page=100", cache=cache)

    def fetch(self, event_id):
        match = FETCH_EVENT.fullmatch(event_id)
        if not match or not self.surfaces[match[1]]:
            return None
        surface, iid, note_id, opened = match.groups()
        path = f"{self.path}/{COLLECTIONS[surface]}/{iid}"
        if note_id:
            note, _ = self.http.call(f"{path}/notes/{note_id}")
            note_type = "Issue" if surface == "issue" else "MergeRequest"
            if (isinstance(note, dict) and note.get("id") == int(note_id) and self.public_note(note)
                    and note.get("project_id", self.project_id) == self.project_id
                    and note.get("noteable_type", note_type) == note_type
                    and note.get("noteable_iid", int(iid)) == int(iid)):
                return note.get("body")
        else:
            row, _ = self.http.call(path)
            if (isinstance(row, dict) and row.get("iid") == int(iid) and row.get("created_at") == opened
                    and not row.get("moved_to_id") and row.get("project_id", self.project_id) == self.project_id
                    and (surface != "issue" or row.get("issue_type", "issue") == "issue")):
                return row.get("description")
        return None

    def review(self, thread_id):
        match = THREAD.fullmatch(thread_id) if isinstance(thread_id, str) else None
        if not match or match[1] != "mr" or self.surfaces["mr"] is not True:
            return None
        iid = match[2]
        path = f"{self.path}/merge_requests/{iid}"
        mr, _ = self.http.call(path)
        if (not isinstance(mr, dict) or type(mr.get("project_id")) is not int
                or mr["project_id"] != self.project_id or mr.get("target_project_id", self.project_id) != self.project_id
                or type(mr.get("iid")) is not int or str(mr["iid"]) != iid
                or type(mr.get("id")) is not int or mr["id"] <= 0 or not isinstance(mr.get("diff_refs"), dict)):
            return None
        refs = mr["diff_refs"]
        base, head = refs.get("base_sha"), refs.get("head_sha")
        if (not all(isinstance(sha, str) and re.fullmatch(r"[0-9a-f]{40}(?:[0-9a-f]{24})?", sha)
                    for sha in (base, head)) or len(base) != len(head) or mr.get("sha") != head):
            return None
        text = f"GitLab {self.project_path[:1024]} !{iid} (source {self.source})\nbase {base}\nhead {head}\n"

        def matches(row):
            return (isinstance(row, dict) and type(row.get("merge_request_id")) is int
                    and row["merge_request_id"] == mr["id"] and type(row.get("id")) is int
                    and row.get("base_commit_sha") == base and row.get("head_commit_sha") == head)

        unavailable = text + "[diff unavailable]"
        try:
            versions, _ = self.http.call(path + "/versions?per_page=1")
            if not isinstance(versions, list) or not versions:
                return unavailable
            if not matches(versions[0]):
                return None
            version_id = versions[0].get("id")
            if version_id <= 0:
                return None
            version, _ = self.http.call(f"{path}/versions/{version_id}")
        except POLL_ERRORS:
            return unavailable
        if not matches(version) or version.get("id") != version_id:
            return None
        diffs = version.get("diffs")
        if not isinstance(diffs, list) or not diffs:
            return unavailable
        state = version.get("state")
        if state != "collected" or str(version.get("real_size")) != str(len(diffs)):
            text += f"[partial diff: GitLab state {state}, {len(diffs)} files returned]\n"
        for row in diffs:
            if not isinstance(row, dict):
                row = {}
            patch = row.get("diff")
            flags = [key for key in ("binary", "too_large", "collapsed", "truncated") if row.get(key)]
            if not isinstance(patch, str) or not patch.strip():
                patch = ""
                flags.append("binary or missing diff")
            text += f"\n{review_path(row)}\n"
            if flags:
                text += f"[partial diff: {', '.join(flags)}]\n"
            text += patch[:REVIEW_LIMIT] + "\n"
            if len(text) > REVIEW_LIMIT:
                notice = "\n[partial diff: truncated]"
                return text[:REVIEW_LIMIT - len(notice)] + notice
        return text

    def discussion_notes(self, path):
        for discussion in self.http.pages(path + "/discussions?per_page=100", cache=True):
            notes = discussion["notes"]
            if notes:
                yield notes[0], None
                for note in notes[1:]:
                    yield note, notes[0]

    @staticmethod
    def public_note(note):
        return not any(note.get(key) for key in ("system", "internal", "confidential"))

    def reference(self, event):
        path, surface, iid = self.parse_thread(event["thread_id"])
        url = f"{self.web}/-/{COLLECTIONS[surface]}/{iid}"
        selected = reference_link(event["facts"]["body"], url, ("note_",))
        if selected:
            _, remote_id = selected
            if event["event_id"] == f"{event['thread_id']}:note:{remote_id}":
                return {}
            try:
                note, _ = self.http.call(f"{path}/notes/{remote_id}", cache=True)
            except FetchError as err:
                if not thread_rejection(err.status):
                    raise
                note = None
            if note is None and surface == "mr":
                note = next((row for row, _ in self.discussion_notes(path) if row["id"] == remote_id), None)
        elif surface == "mr" and event["facts"]["kind"] == "comment":
            # A reply in a GitLab discussion targets the root note, not another reply.
            return event.get("reply_context", {})
        else:
            return {}
        if note and note.get("id") == remote_id and self.public_note(note):
            return reference_facts(note.get("body"), f"{url}#note_{remote_id}")
        return {}

    def find(self, thread, marker, account):
        path, surface, iid = self.parse_thread(thread)
        for note in self.notes(path):
            if ((note.get("author") or {}).get("id") == account and not note.get("system")
                    and (note.get("body") or "").endswith("\n\n" + marker)):
                return self.remote(note, f"{self.web}/-/{COLLECTIONS[surface]}/{iid}")
        return None

    @staticmethod
    def remote(note, web):
        return dict(remote_id=str(note["id"]), url=f"{web}#note_{note['id']}")

    def post(self, target, body):
        # GitLab interprets slash command lines as mutations, not literal note text.
        if "\r" in body or QUICK_ACTION.search(body):
            raise Rejected(error="GitLab may interpret or rewrite this reply")
        path, web = target
        note, _ = self.http.call(path + "/notes", payload=dict(body=body), write=True)
        return self.remote(note, web)


if __name__ == "__main__":
    run(GitLab)
