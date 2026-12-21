"""Exercise the request and response boundary without sockets or credentials."""

from base64 import urlsafe_b64decode
from email.message import Message
from io import BytesIO
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "connector"))
from main import API, GitHub, HTTP, timestamp
from issue_token import renew
from wire import Connector, State, fetch_result, marker


REPO = "/repos/acme/widget"
FIXTURE = json.loads(Path(__file__).with_name("fixtures").joinpath("repository.json").read_text())
NOW = timestamp("2026-12-10T12:00:00Z")


def mention_link(login="niwa-bot"):
    return f'<a class="user-mention" href="/{login}">@{login}</a>'


class Response(BytesIO):
    def __init__(self, value, headers):
        super().__init__(json.dumps(value).encode())
        self.headers = headers


class Forge:
    def __init__(self):
        self.calls = []
        self.posts = []
        self.reject = None
        self.lose_reply = False
        self.discussion_replies = []
        self.issues = [dict(row) for row in FIXTURE["issues"]]
        self.comments = list(FIXTURE["comments"])
        self.inline = []
        self.pull = dict(number=20, base=dict(sha="a" * 40, repo=dict(id=400, full_name="Acme/Widget", private=True)),
                         head=dict(sha="b" * 40), changed_files=1)
        self.compare_path = REPO + "/compare/" + "a" * 40 + "..." + "b" * 40
        self.comparison = dict(base_commit=dict(sha="a" * 40), commits=[dict(sha="b" * 40)],
                               files=[dict(status="modified", filename="app.py", patch="+new code")])
        self.permission_error = None
        self.graph_rate_limit = False
        self.references = {}
        self.reference_error = None
        self.comments_error = None
        self.page_error = False
        self.discussion_edited = None
        self.discussion_comment_edited = None
        self.discussion_repo = "acme/widget"
        self.user = FIXTURE["user"]

    def __call__(self, request, timeout):
        uri = urlsplit(request.full_url)
        path, query = uri.path, uri.query
        headers = Message()
        payload = json.loads(request.data) if request.data else None
        self.calls.append((path, query, payload, dict(request.headers)))
        if path == "/user":
            value = self.user
        elif path == REPO:
            value = FIXTURE["repo"]
        elif path.startswith(REPO + "/collaborators/") and path.endswith("/permission"):
            if self.permission_error == "timeout":
                raise TimeoutError
            if self.permission_error:
                status, extra, body = self.permission_error
                for key, header in extra.items():
                    headers[key] = header
                raise HTTPError(request.full_url, status, "", headers, BytesIO(body))
            value = {"permission": "triage", "user": {"id": 33}}
        elif path == REPO + "/issues":
            value = self.issues
        elif path == REPO + "/issues/comments":
            value = self.comments
            if self.page_error and "since=" in query:
                if "page=2" in query:
                    raise HTTPError(request.full_url, 500, "", headers, BytesIO())
                headers["Link"] = f'<{request.full_url}&page=2>; rel="next"'
                return Response(value[:1], headers)
            if "since=" in query:
                etag = '"' + str(hash(json.dumps(self.comments))) + '"'
                headers["ETag"] = etag
                if request.headers.get("If-none-match") == etag:
                    raise HTTPError(request.full_url, 304, "", headers, BytesIO())
        elif path == REPO + "/pulls/comments":
            value = self.inline
        elif path == REPO + "/pulls/20":
            value = self.pull
        elif path == self.compare_path:
            if self.comparison is None:
                raise HTTPError(request.full_url, 403, "secret", headers, BytesIO(b"secret"))
            value = self.comparison
        elif path.startswith((REPO + "/issues/comments/", REPO + "/pulls/comments/")):
            value = self.references.get(path)
            status = value if isinstance(value, int) else self.reference_error
            if status or value is None:
                raise HTTPError(request.full_url, status or 404, "", headers, BytesIO())
        elif path == REPO + "/issues/19":
            value = self.issues[0]
        elif path == REPO + "/issues/20":
            value = self.issues[1]
        elif path == REPO + "/issues/21":
            raise HTTPError(request.full_url, 404, "", headers, BytesIO())
        elif path == REPO + "/issues/22":
            headers["Location"] = API + "/repos/acme/other/issues/5"
            raise HTTPError(request.full_url, 301, "", headers, BytesIO())
        elif path == REPO + "/issues/23":
            raise HTTPError(request.full_url, 410, "", headers, BytesIO())
        elif path == REPO + "/issues/19/comments":
            if not payload and self.comments_error:
                raise HTTPError(request.full_url, self.comments_error, "", headers, BytesIO())
            if payload:
                if self.reject:
                    raise HTTPError(request.full_url, self.reject, "", headers, BytesIO())
                value = dict(id=600 + len(self.posts), user=self.user,
                             html_url="https://github.com/acme/widget/issues/19#issuecomment-600",
                             body=payload["body"])
                self.posts.append(value)
                if self.lose_reply:
                    raise URLError("lost HTTP response")
            else:
                value = self.posts
        elif path == "/graphql":
            if self.graph_rate_limit:
                headers["X-RateLimit-Reset"] = str(int(NOW + 30))
                value = {"errors": [{"type": "RATE_LIMITED"}]}
            else:
                value = {"data": self.graph(payload["query"], payload["variables"])}
        else:
            self.fail(path)
        return Response(value, headers)

    @staticmethod
    def fail(value):
        raise AssertionError(f"Unexpected fixture request: {value}")

    def graph(self, query, variables):
        author = {"databaseId": 11, "login": "alice"}
        discussion = dict(id="D_1", number=39, body="@niwa-bot help", url="https://github.com/demo",
                          author=author, closedAt=None, createdAt="2026-12-10T12:00:02Z",
                          updatedAt="2026-12-10T12:00:03Z", lastEditedAt=self.discussion_edited,
                          bodyHTML=mention_link() + " help")
        reply = dict(id="DC_1", body="Reply", url="https://github.com/demo#reply", author=author,
                     createdAt="2026-12-10T12:00:03Z", replies={"totalCount": 1})
        if self.discussion_comment_edited is not None:
            reply.update(body="@niwa-bot edited", bodyHTML='<a class="user-mention" href="/niwa-bot">@niwa-bot</a>',
                         lastEditedAt=self.discussion_comment_edited)

        def page(rows):
            return dict(nodes=rows, pageInfo={"hasNextPage": False, "endCursor": None})

        if "discussions(first:1)" in query:
            return {"repository": {"discussions": {"totalCount": 1}}}
        if "discussions(first:50" in query:
            if "lastEditedAt" not in query:
                discussion.pop("lastEditedAt")
            if "bodyHTML" not in query:
                discussion.pop("bodyHTML")
            return {"repository": {"discussions": page([discussion])}}
        if "discussion(number:" in query:
            self.assert_values(variables, "number", 39)
            return {"repository": {"discussion": discussion, "nameWithOwner": self.discussion_repo}}
        if "deletedAt isMinimized" in query:
            self.assert_values(variables, "id", "DC_1")
            return {"node": dict(reply, discussion={"repository": {"nameWithOwner": self.discussion_repo}})}
        if "comments(first:100" in query:
            self.assert_values(variables, "id", "D_1")
            return {"node": {"comments": page([reply] + self.discussion_replies)}}
        if "replies(first:100" in query:
            self.assert_values(variables, "id", "DC_1")
            return {"node": {"replies": page([dict(reply, id="DC_2")])}}
        if "addDiscussionComment" in query:
            data = variables["input"]
            self.assert_values(data, "discussionId", "D_1")
            post = dict(reply, id="DC_3", body=data["body"], author={"databaseId": 80}, replies={"totalCount": 0})
            self.discussion_replies.append(post)
            return {"addDiscussionComment": {"comment": post}}
        self.fail(query)

    def assert_values(self, data, key, expected):
        if data.get(key) != expected:
            self.fail(data)


def app_file(directory, **changes):
    data = dict(repository="acme/widget", repository_id=400, login="garden[bot]", account_id=91,
                token="temporary", expires_at=time.time() + 3500, permissions=dict(issues="read", pull_requests="read"))
    path = directory / "acme/widget.json"
    path.parent.mkdir(exist_ok=True)
    path.write_text(json.dumps(dict(data, **changes)))
    return path


class AppTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name)
        environment = patch.dict(os.environ, NIWA_GITHUB_APP_DIR=temp.name, GITHUB_TOKEN="never-use")
        environment.start()
        self.addCleanup(environment.stop)
        self.api = Forge()
        self.api.user = dict(id=91, login="garden[bot]", type="Bot")
        opener = patch("main.build_opener")
        self.opener = opener.start().return_value
        self.addCleanup(opener.stop)
        self.opener.open = self.api
        self.values = dict(repository="acme/widget", allow_users=[11])

    def test_signed_renewal_and_scope(self):
        key, public = self.directory / "key", self.directory / "public"
        subprocess.run(["openssl", "genrsa", "-out", key, "2048"], check=True, capture_output=True)
        subprocess.run(["openssl", "pkey", "-in", key, "-pubout", "-out", public], check=True, capture_output=True)
        grant = dict(token="scoped", expires_at="2026-12-10T13:00:00Z",
                     repositories=[dict(id=400, full_name="Acme/Widget")],
                     permissions=dict(issues="read", pull_requests="read", metadata="read"))
        calls = []

        def request(req, timeout):
            calls.append(req)
            return Response({REPO + "/installation": dict(id=42, app_slug="garden"),
                             "/app/installations/42/access_tokens": grant,
                             "/users/garden%5Bbot%5D": self.api.user}[urlsplit(req.full_url).path], {})

        self.opener.open = request
        with patch("time.time", return_value=NOW):
            renew("client", key, "acme/widget", self.directory)
            lookup, mint, user = calls
            header, claims, signature = lookup.headers["Authorization"].split()[1].split(".")
            self.assertEqual(json.loads(urlsafe_b64decode(header + "=="))["alg"], "RS256")
            self.assertEqual(json.loads(urlsafe_b64decode(claims + "==")),
                             dict(iss="client", iat=NOW - 60, exp=NOW + 480))
            sig = self.directory / "signature"
            sig.write_bytes(urlsafe_b64decode(signature + "=="))
            subprocess.run(["openssl", "dgst", "-sha256", "-verify", public, "-signature", sig],
                           input=f"{header}.{claims}".encode(), check=True, capture_output=True)
            self.assertEqual(mint.headers["Authorization"], lookup.headers["Authorization"])
            self.assertEqual(json.loads(mint.data), dict(repositories=["widget"],
                                                       permissions=dict(issues="read", pull_requests="read")))
            self.assertEqual(user.headers["Authorization"], "Bearer scoped")
            path = self.directory / "acme/widget.json"
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            original = path.read_bytes()
            self.opener.open = self.api
            provider = GitHub(self.values, probe=True)
            self.assertEqual((provider.login, provider.account_id, provider.can_post), ("garden[bot]", 91, False))
            self.assertEqual(self.api.calls[0][3]["Authorization"], "Bearer scoped")
            self.opener.open = request
            for bad in (dict(repositories=[]), dict(repositories=grant["repositories"] * 2),
                        dict(repositories=[dict(id=401, full_name="other/widget")]),
                        dict(permissions=dict(grant["permissions"], contents="write")), dict(token="")):
                with self.subTest(bad=bad), patch.dict(grant, bad), self.assertRaises(ValueError):
                    renew("client", key, "acme/widget", self.directory)
                self.assertEqual(path.read_bytes(), original)
            with patch.dict(grant, expires_at="2026-12-10T11:00:00Z"), self.assertRaises(TimeoutError):
                renew("client", key, "acme/widget", self.directory)
            self.assertEqual(path.read_bytes(), original)
            grant["permissions"]["issues"] = "write"
            renew("client", key, "acme/widget", self.directory, issue_replies=True)
            self.assertEqual(json.loads(calls[-2].data)["permissions"], dict(issues="write", pull_requests="read"))
            with patch.dict(grant["permissions"], pull_requests="write"), self.assertRaises(ValueError):
                renew("client", key, "acme/widget", self.directory, issue_replies=True)
            self.assertEqual(json.loads(path.read_bytes())["permissions"]["pull_requests"], "read")
            grant.update(token="replacement", permissions=dict(issues="write", pull_requests="write", discussions="write"))
            renew("client", key, "acme/widget", self.directory, replies=True, discussions=True)
            self.assertEqual(json.loads(calls[-2].data)["permissions"], grant["permissions"])
            self.assertEqual(json.loads(path.read_bytes())["token"], "replacement")

    def test_rotation_and_failed_renewal_never_switch_principals(self):
        app_file(self.directory)
        provider = GitHub(self.values)
        self.assertFalse(provider.can_post)
        app_file(self.directory, token="new")
        provider.http.call(REPO)
        self.assertEqual(self.api.calls[-1][3]["Authorization"], "Bearer new")
        self.assertNotIn("/user", [row[0] for row in self.api.calls])
        before = len(self.api.calls)
        for bad in (dict(repository="other/widget"), dict(repository_id=401), dict(account_id=92),
                    dict(login="other[bot]"), dict(permissions={}), dict(token=""), dict(expires_at=False),
                    dict(expires_at=time.time() + 7200), dict(repository="other/widget", expires_at=time.time())):
            app_file(self.directory, **bad)
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                provider.http.call(REPO)
        app_file(self.directory, expires_at=time.time())
        with self.assertRaises(TimeoutError):
            provider.http.call(REPO)
        with self.assertRaisesRegex(ValueError, "expired"):
            GitHub(self.values, probe=True)
        self.assertEqual(len(self.api.calls), before)
        app_file(self.directory, repository_id=401)
        with self.assertRaisesRegex(ValueError, "different repository"):
            GitHub(self.values, probe=True)
        app_file(self.directory)
        with self.assertRaisesRegex(ValueError, "selected feed"):
            GitHub(dict(self.values, discussions=True), probe=True)
        with self.assertRaises(ValueError):
            GitHub(dict(repository="acme/.."))

    def test_issue_replies_keep_prs_read_only(self):
        app_file(self.directory, permissions=dict(issues="write", pull_requests="read"))
        with patch.dict(FIXTURE["repo"], permissions=dict(pull=False)):
            self.assertFalse(GitHub(dict(self.values, issues=False), probe=True).can_post)
            connector = Connector(GitHub(self.values), str(self.directory), lambda: NOW)
        self.addCleanup(connector.state.lock.close)
        for thread in ("pr:20", "issue:20"):
            result = connector.result(dict(type="send", thread_id=thread, send_id=thread, text="No"))
            self.assertEqual(result["state"], "not_sent")
            if thread == "pr:20":
                self.assertIn("read-only", result["error"])
        self.assertFalse(self.api.posts)
        send = dict(type="send", thread_id="issue:19", send_id="issue", text="Reply")
        self.assertEqual(connector.result(send)["state"], "sent")
        self.assertEqual(len(self.api.posts), 1)

    def test_app_intake_and_send_recovery(self):
        grants = dict(issues="write", pull_requests="write")
        app_file(self.directory, permissions=grants)
        provider = GitHub(self.values)
        connector = Connector(provider, str(self.directory), lambda: NOW + 0.5)
        self.addCleanup(connector.state.lock.close)
        connector.clock = lambda: NOW + 60
        bodies = ["@Garden[bot] implement", "@garden help", "> @garden[bot] quote", "`@garden[bot]`",
                  "@garden[bot]extra", "    @garden[bot] code", "@garden[bot] edited"]
        self.api.comments = [dict(FIXTURE["comments"][0], id=i, body=body, user=dict(id=11, login="alice"),
                                  body_html="<p>" + body + "</p>") for i, body in enumerate(bodies)]
        self.api.comments[-1]["updated_at"] = "2026-12-10T12:00:06Z"
        events = []
        connector.poll(events.append)
        self.assertEqual([e["event_id"] for e in events if e["facts"]["mentions_agent"]], ["comment:0"])
        self.api.lose_reply = True
        send = dict(type="send", thread_id="issue:19", send_id="app", text="Reply")
        self.assertEqual(connector.result(send)["state"], "unknown")
        app_file(self.directory, token="renewed", permissions=grants)
        self.assertEqual(connector.result(send)["state"], "sent")
        self.assertEqual(self.api.calls[-1][3]["Authorization"], "Bearer renewed")
        self.assertEqual(len(self.api.posts), 1)


class GitHubTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.api = Forge()
        self.now = NOW

    def connect(self, **values):
        options = dict(repository="acme/widget", allow_users=[11, 22], block_users=[22],
                       allow_collaborators=True)
        options.update(values)
        provider = GitHub(options, HTTP("fixture", self.api))
        connector = Connector(provider, self.directory.name, lambda: self.now)
        self.addCleanup(connector.state.lock.close)
        return connector

    def test_user_token_still_requires_repository_access(self):
        with patch.dict(FIXTURE["repo"], permissions=dict(pull=False)):
            self.assertFalse(self.connect().provider.can_post)

    def test_watch_and_ack(self):
        connector = self.connect()
        events = []
        self.now += 60
        connector.poll(events.append)
        self.assertEqual([row["event_id"] for row in events],
                         ["issue:19:opened", "comment:102", "comment:103", "pr:20:merged",
                          "pr:20:closed:2026-12-10T12:00:04Z"])
        self.assertTrue(events[0]["facts"]["mentions_agent"])
        self.assertTrue(events[0]["facts"]["author_allowed"])
        self.assertFalse(events[1]["facts"]["author_allowed"])
        self.assertFalse(events[2]["facts"]["mentions_agent"])
        self.assertTrue(events[2]["facts"]["author_allowed"])
        self.assertFalse(any("/bob/permission" in path for path, *_ in self.api.calls))
        self.assertFalse(any(path == "/graphql" for path, *_ in self.api.calls))
        connector.ack("issue:19:opened")
        original = events[:]
        self.now += 60
        connector.poll(events.append)
        self.assertEqual(events[len(original):], original[1:])
        self.assertTrue(any("If-none-match" in headers for _, _, _, headers in self.api.calls))
        connector.state.lock.close()

        reconnected = self.connect(block_users=[22, 33])
        recovered = []
        reconnected.offer(recovered.append)
        self.assertEqual([row["event_id"] for row in recovered], [row["event_id"] for row in original[1:]])
        self.assertFalse(recovered[1]["facts"]["author_allowed"])

    def test_lost_response_and_restart(self):
        connector = self.connect()
        outgoing = dict(type="send", thread_id="issue:19", send_id="abc", text="Exact reply.")
        self.api.lose_reply = True
        self.assertEqual(connector.result(outgoing)["state"], "unknown")
        self.assertEqual(self.api.posts[0]["body"], "Exact reply.\n\n" + marker("abc"))
        connector.state.lock.close()
        reconnected = self.connect()
        result = reconnected.result(dict(type="status", send_id="abc"))
        self.assertEqual(result["state"], "sent")
        self.assertEqual(result["remote_id"], "600")
        self.assertEqual(reconnected.result(outgoing), result)
        self.assertEqual(len(self.api.posts), 1)

    def test_uncertain_intent_is_not_posted_again(self):
        connector = self.connect()
        outgoing = dict(type="send", thread_id="issue:19", send_id="abc", text="Exact reply.")
        self.api.reject = 502
        self.assertEqual(connector.result(outgoing)["state"], "unknown")
        self.api.reject = None
        self.assertEqual(connector.result(outgoing)["state"], "unknown")
        self.assertEqual(len(self.api.posts), 0)
        self.api.reject = 403
        self.assertEqual(connector.result(dict(outgoing, send_id="different"))["state"], "not_sent")

    def test_closed_locked_missing_and_transferred_preflight(self):
        connector = self.connect()
        self.api.issues[0]["locked"] = True
        for thread, expected, reason in (("issue:19", "not_sent", "locked"), ("pr:20", "not_sent", "closed"),
                                         ("issue:21", "not_sent", "find or show"),
                                         ("issue:22", "not_sent", "redirect"), ("issue:23", "gone", "gone")):
            send = dict(type="send", thread_id=thread, send_id=thread, text="Reply")
            result = connector.result(send)
            self.assertEqual(result["state"], expected)
            self.assertIn(reason, result["error"])
        self.assertFalse(any(payload for _, _, payload, _ in self.api.calls))

    def test_preflight_refusal_survives_restart(self):
        connector = self.connect()
        send = dict(type="send", thread_id="issue:19", send_id="empty", text="")
        result = connector.result(send)
        self.assertEqual(result["state"], "not_sent")
        connector.state.lock.close()
        self.assertEqual(self.connect().result(dict(type="status", send_id="empty")), result)

    def test_discussions_opt_in_and_post(self):
        connector = self.connect(discussions=True, issues=False, pull_requests=False)
        events = []
        self.now += 60
        connector.poll(events.append)
        self.assertEqual([row["event_id"] for row in events],
                         ["discussion:39:opened:2026-12-10T12:00:02Z", "discussion-comment:DC_1",
                          "discussion-comment:DC_2"])
        send = dict(type="send", thread_id="discussion:39", send_id="reply", text="Answer")
        self.assertEqual(connector.result(send)["remote_id"], "DC_3")
        self.assertEqual(self.api.discussion_replies[0]["body"], "Answer\n\n" + marker("reply"))

    def test_refuses_foreign_pagination(self):
        http = HTTP("fixture", self.api)
        with self.assertRaises(ValueError):
            http.call("https://other.invalid/repos/acme/widget/issues")
        self.assertEqual(self.api.calls, [])
        self.assertEqual(API, "https://api.github.com")

    def comment(self, number, body, *, when="2026-12-10T12:00:00Z", user=None, updated=None):
        links = (mention_link(word[1:].rstrip(".,!")) for word in body.split() if word.startswith("@"))
        return dict(id=number, issue_url=API + REPO + "/issues/19", created_at=when,
                    updated_at=updated or when, user=user or {"id": 11, "login": "alice"}, body=body,
                    body_html=" ".join(links), html_url=f"https://github.com/acme/widget/issues/19#issuecomment-{number}")

    def poll(self, connector):
        self.now += 10
        rows = []
        connector.poll(rows.append)
        return {row["event_id"]: row for row in rows}

    def test_mentions_ignore_code_quotes_and_email_and_edits(self):
        connector = self.connect()
        bodies = ["Use `@niwa-bot` or ``example ` @niwa-bot``.",
                  "````text\n```\n@niwa-bot\n````\n~~~\n@niwa-bot\n~~~",
                  "> quoted\n@niwa-bot still in quote", "x!@niwa-bot.example and a@niwa-bot",
                  "> quoted\n\n(@NIWA-bot), please help", "@niwa-bot (added in an edit)"]
        html = ["<p>Use <code>@niwa-bot</code> or <code>example ` @niwa-bot</code>.</p>",
                "<pre><code>@niwa-bot</code></pre>", f"<blockquote>{mention_link()}</blockquote>",
                "<p>x!@niwa-bot.example and a@niwa-bot</p>", f"<p>({mention_link('NIWA-bot')}), please help</p>",
                f"<p>{mention_link()} (added in an edit)</p>"]
        self.api.comments = [dict(self.comment(i, body, updated="2026-12-10T12:00:01Z" if i == 6 else None),
                                  body_html=rendered) for i, (body, rendered) in enumerate(zip(bodies, html), 1)]
        rows = self.poll(connector)
        for number in range(1, 7):
            with self.subTest(number=number):
                facts = rows[f"comment:{number}"]["facts"]
                self.assertEqual(facts["mentions_agent"], number == 5)
                self.assertTrue(facts["author_allowed"])

    def test_replay_uses_current_handle_and_surface(self):
        self.api.comments += [self.comment(1, "@other-bot")]
        connector = self.connect()
        rows = self.poll(connector)
        self.assertTrue(rows["issue:19:opened"]["facts"]["mentions_agent"])
        self.assertFalse(rows["comment:1"]["facts"]["mentions_agent"])
        self.assertTrue(any(row["thread_id"] == "pr:20" for row in rows.values()))
        connector.state.lock.close()
        reconnected = self.connect(mention="other-bot", pull_requests=False)
        replay = self.poll(reconnected)
        self.assertFalse(replay["issue:19:opened"]["facts"]["mentions_agent"])
        self.assertTrue(replay["comment:1"]["facts"]["mentions_agent"])
        self.assertFalse(any(row["thread_id"] == "pr:20" for row in replay.values()))
        for event_id in ("pr:20:merged", "pr:20:closed:2026-12-10T12:00:04Z"):
            self.assertNotIn(event_id, reconnected.state.data["pending"])

    def test_permission_lookup_waits_for_definitive_result(self):
        for error, delay in (("timeout", 1), ((429, {"Retry-After": "12"}, b""), 12),
                             ((503, {"Retry-After": "19"}, b""), 19),
                             ((403, {"X-RateLimit-Reset": str(int(NOW) + 35)}, b"secondary rate limit"), 35),
                             ((403, {}, b"forbidden"), 1), ((404, {}, b"hidden or missing"), 1)):
            with self.subTest(error=error), tempfile.TemporaryDirectory() as state:
                api = Forge()
                provider = GitHub(dict(repository="acme/widget", allow_collaborators=True, allow_users=[11, 22]),
                                  HTTP("fixture", api))
                connector = Connector(provider, state, lambda: NOW + 0.5)
                self.addCleanup(connector.state.lock.close)
                connector.clock = lambda: NOW + 60
                api.permission_error = error
                with patch("time.monotonic", return_value=100) as monotonic, patch("time.time", return_value=NOW):
                    rows = []
                    connector.poll(rows.append)
                    self.assertNotIn("comment:103", [row["event_id"] for row in rows])
                    self.assertIn("comment:103", connector.state.data["pending"])
                    self.assertEqual(connector.state.data["cursor"], NOW + 60)
                    api.permission_error = None
                    monotonic.return_value += delay - 0.1
                    connector.offer(rows.append)
                    self.assertNotIn("comment:103", [row["event_id"] for row in rows])
                    monotonic.return_value += 0.1
                    connector.offer(rows.append)
                    [recovered] = [row for row in rows if row["event_id"] == "comment:103"]
                    self.assertTrue(recovered["facts"]["author_allowed"])

    def test_graphql_rate_limit_does_not_block_rest_or_advance_discussion_cursor(self):
        self.now += 0.5
        self.api.graph_rate_limit = True
        with patch("time.monotonic", return_value=100) as monotonic, patch("time.time", return_value=NOW):
            connector = self.connect(discussions=True)
            self.assertIn("issue:19:opened", self.poll(connector))
            self.assertEqual(connector.state.data["cursors"]["discussions"], NOW + 0.5)
            self.assertEqual(connector.state.data["cursors"]["issues and PRs"], self.now)
            connector.ack("issue:19:opened")
            self.now += 125
            self.assertNotIn("issue:19:opened", self.poll(connector))
            self.assertNotIn("issue:19:opened", connector.state.data["seen"])
            self.api.graph_rate_limit = False
            monotonic.return_value = 129
            self.assertNotIn("discussion-comment:DC_1", self.poll(connector))
            self.assertEqual(sum(path == "/graphql" for path, *_ in self.api.calls), 1)
            monotonic.return_value = 130
            self.assertIn("discussion-comment:DC_1", self.poll(connector))

    def test_only_authored_marker_is_an_echo(self):
        connector = self.connect(allow_users=[80, 11])
        owned = FIXTURE["user"]
        trailer = "\n\n" + marker("sample")
        send = dict(type="send", thread_id="issue:19", send_id="sample", text="outgoing")
        self.assertEqual(connector.result(send)["state"], "sent")
        self.assertEqual(connector.result(dict(send, send_id="refused", text=""))["state"], "not_sent")
        self.api.comments = [self.comment(1, "ordinary @niwa-bot", user=owned),
                             self.comment(2, "outgoing" + trailer, user=owned),
                             self.comment(3, "quoting @niwa-bot" + trailer),
                             self.comment(4, "unrecorded\n\n" + marker("not-in-ledger"), user=owned),
                             self.comment(5, "not posted\n\n" + marker("refused"), user=owned)]
        rows = self.poll(connector)
        self.assertIn("comment:1", rows)
        self.assertNotIn("comment:2", rows)
        self.assertIn("comment:3", rows)
        self.assertIn("comment:4", rows)
        self.assertIn("comment:5", rows)
        self.assertTrue(rows["comment:1"]["facts"]["author_allowed"])

    def test_order_and_overlap_at_whole_seconds(self):
        connector = self.connect()
        # All have the same timestamp as configure.
        self.api.comments = [self.comment(20, "follow-up"), self.comment(10, "follow-up"),
                             self.comment(30, "@niwa-bot")]
        self.api.issues = [dict(FIXTURE["issues"][0], created_at="2026-12-09T12:00:00Z")]
        rows = self.poll(connector)
        self.assertEqual(list(rows), ["comment:30", "comment:10", "comment:20"])
        for event_id in rows:
            connector.ack(event_id)
        self.api.comments.append(self.comment(40, "late arrival"))
        self.assertEqual(list(self.poll(connector)), ["comment:40"])

    def test_first_poll_excludes_events_from_before_fractional_setup(self):
        self.now += 0.5
        connector = self.connect(pull_requests=False)
        self.api.issues = [dict(FIXTURE["issues"][0], created_at="2026-12-09T12:00:00Z")]
        self.api.comments = [dict(self.comment(31, "before setup"), created_at="2026-12-10T12:00:00Z"),
                             dict(self.comment(32, "after setup"), created_at="2026-12-10T12:00:01Z")]
        self.now += 3
        self.assertEqual(list(self.poll(connector)), ["comment:32"])

    def test_unacked_replay_is_bounded_and_does_not_stall_cursor(self):
        connector = self.connect()
        self.api.issues = [dict(FIXTURE["issues"][0], created_at="2026-12-09T12:00:00Z")]
        self.api.comments = [self.comment(i, "text") for i in range(1, 102)]
        first = self.poll(connector)
        self.assertEqual(len(first), 100)
        connector.ack("comment:1")
        self.now += 120
        second = self.poll(connector)
        self.assertEqual(len(second), 100)
        self.assertIn("comment:101", second)
        self.assertNotIn("comment:1", second)
        self.assertIn("comment:2", second)
        self.assertEqual(connector.state.data["cursor"], self.now)

    def test_replay_progress_with_sustained_fresh_traffic(self):
        connector = self.connect()
        self.api.issues = [dict(FIXTURE["issues"][0], created_at="2026-12-09T12:00:00Z")]
        self.api.comments = [self.comment(1, "unacknowledged")]
        self.assertEqual(list(self.poll(connector)), ["comment:1"])
        for start in (200, 400, 600):
            self.api.comments.extend(self.comment(i, "fresh") for i in range(start, start + 100))
            self.now += 1
            batch = self.poll(connector)
            self.assertEqual(len(batch), 100)
            self.assertTrue("comment:1" in batch, f"replay starved in round {start}")
            self.assertIn(f"comment:{start}", batch)
            for event_id in batch.keys() - {"comment:1"}:
                connector.ack(event_id)

    def test_restart_after_pause_resumes_from_the_stored_cursor_once(self):
        other = tempfile.TemporaryDirectory()
        self.addCleanup(other.cleanup)
        first = self.connect(pull_requests=False)
        second = Connector(GitHub(dict(repository="acme/widget", allow_users=[11]),
                                  HTTP("fixture", self.api)), other.name, lambda: self.now)
        self.addCleanup(second.state.lock.close)
        self.api.issues = [dict(FIXTURE["issues"][0], created_at="2026-12-09T12:00:00Z")]
        self.api.comments = [self.comment(1, "before pause")]
        for connector in (first, second):
            self.assertEqual(list(self.poll(connector)), ["comment:1"])
            connector.ack("comment:1")
        first.state.lock.close()
        self.api.comments.append(self.comment(2, "while paused"))
        restarted = self.connect(pull_requests=False)
        self.assertEqual(list(self.poll(restarted)), ["comment:2"])
        restarted.ack("comment:2")
        self.assertEqual(list(self.poll(restarted)), [])
        self.assertEqual(list(self.poll(second)), ["comment:2"])

    def test_inline_review_comments(self):
        connector = self.connect()
        self.api.inline = [dict(self.comment(333, "@niwa-bot from a code line"),
                                pull_request_url=API + REPO + "/pulls/20", path="src/main.py", side="RIGHT",
                                start_line=10, line=12, commit_id="c" * 40,
                                diff_hunk="@@ -1 +1 @@\n" + " long context\n" * 200 + "+return result")]
        event = self.poll(connector)["review-comment:333"]
        self.assertEqual(event["thread_id"], "pr:20")
        self.assertEqual(event["facts"]["review_thread"], "pr:20")
        self.assertTrue(event["facts"]["mentions_agent"])
        self.assertEqual(event["facts"]["body"], "@niwa-bot from a code line")
        location = event["facts"]["review_location"]
        self.assertLessEqual(len(location), 1200)
        for text in ("src/main.py", "RIGHT", "10-12", "c" * 40, "+return result", "…"):
            self.assertIn(text, location)

    def test_inline_file_and_cross_side_positions(self):
        row = dict(self.comment(333, "check this"), pull_request_url=API + REPO + "/pulls/20",
                   path="new.py", commit_id="c" * 40)
        self.api.inline = [dict(row, subject_type="file", position=None),
                           dict(row, id=334, start_side="LEFT", start_line=10, side="RIGHT", line=15)]
        events = self.poll(self.connect())
        location = events["review-comment:333"]["facts"]["review_location"]
        self.assertIn("new.py file", location)
        self.assertNotIn("outdated", location)
        self.assertIn("LEFT 10-RIGHT 15", events["review-comment:334"]["facts"]["review_location"])

    def test_edited_opening_posts_cannot_start(self):
        edited = "2026-12-10T12:00:05Z"
        self.api.issues[0].update(updated_at=edited)
        self.api.issues[1].update(created_at="2026-12-10T12:00:02Z", updated_at=edited,
                                  body="@niwa-bot edited", body_html=mention_link())
        self.api.discussion_edited = edited
        rows = self.poll(self.connect(discussions=True))
        for event_id in ("issue:19:opened", "pr:20:opened", "discussion:39:opened:2026-12-10T12:00:02Z"):
            self.assertFalse(rows[event_id]["facts"]["mentions_agent"])

    def test_pending_permission_and_failed_page_keep_thread_order(self):
        connector = self.connect()
        other = dict(self.comment(3, "unrelated"), issue_url=API + REPO + "/issues/20")
        author = {"id": 33, "login": "casey"}
        self.api.comments = [self.comment(2, "follow-up"), self.comment(1, "@niwa-bot start", user=author), other]
        with patch("time.monotonic", return_value=100) as monotonic:
            self.api.page_error = True
            self.assertNotIn("comment:2", self.poll(connector))
            connector.state.lock.close()
            connector = self.connect()
            replay = []
            connector.offer(replay.append)
            self.assertEqual(replay, [])
            self.api.page_error = False
            self.api.permission_error = (503, {"Retry-After": "3"}, b"")
            monotonic.return_value = 101
            blocked = self.poll(connector)
            self.assertNotIn("comment:1", blocked)
            self.assertNotIn("comment:2", blocked)
            self.assertIn("comment:3", blocked)
            self.api.permission_error = None
            monotonic.return_value = 104
            emitted = list(self.poll(connector))
            self.assertLess(emitted.index("comment:1"), emitted.index("comment:2"))

    def test_same_second_close_follows_thread_comments(self):
        self.api.issues[0].update(closed_at="2026-12-10T12:00:02Z")
        self.api.comments = [self.comment(999, "follow-up", when="2026-12-10T12:00:02Z")]
        events = list(self.poll(self.connect()))
        self.assertLess(events.index("comment:999"), events.index("issue:19:closed:2026-12-10T12:00:02Z"))

    def test_fill_batch_past_one_blocked_thread(self):
        author = {"id": 33, "login": "casey"}
        self.api.comments = [self.comment(i, "@niwa-bot blocked", user=author) for i in range(1, 101)]
        self.api.comments.append(dict(self.comment(101, "@niwa-bot unrelated", when="2026-12-10T12:00:01Z"),
                                      issue_url=API + REPO + "/issues/20"))
        self.api.permission_error = (403, {}, b"forbidden")
        rows = self.poll(self.connect())
        self.assertIn("comment:101", rows)
        self.assertTrue(rows["comment:101"]["facts"]["mentions_agent"])
        self.assertEqual(sum(row["event_id"].startswith("comment:") for row in rows.values()), 1)

    def test_same_second_graphql_edit_is_still_an_edit(self):
        self.api.discussion_edited = "2026-12-10T12:00:02Z"
        self.api.discussion_comment_edited = "2026-12-10T12:00:03Z"
        rows = self.poll(self.connect(discussions=True))
        self.assertFalse(rows["discussion:39:opened:2026-12-10T12:00:02Z"]["facts"]["mentions_agent"])
        self.assertFalse(rows["discussion-comment:DC_1"]["facts"]["mentions_agent"])

    def test_fill_batch_past_many_blocked_threads_and_check_each_author_once(self):
        self.api.issues.extend(dict(number=i, created_at="2026-12-01T12:00:00Z") for i in range(200, 400))
        authors = ([dict(id=33, login="casey")] * 100
                   + [dict(id=i, login=f"author-{i}") for i in range(300, 400)])
        self.api.comments = [dict(self.comment(i, "@niwa-bot blocked", user=author),
                                  issue_url=f"{API}{REPO}/issues/{i}") for i, author in enumerate(authors, 200)]
        self.api.comments.append(self.comment(400, "@niwa-bot unrelated", when="2026-12-10T12:00:01Z"))
        self.api.permission_error = (403, {}, b"forbidden")
        rows = self.poll(self.connect())
        self.assertEqual([key for key in rows if key.startswith("comment:")], ["comment:400"])
        self.assertTrue(rows["comment:400"]["facts"]["mentions_agent"])
        permissions = [path for path, *_ in self.api.calls if path.endswith("/permission")]
        self.assertEqual(len(permissions), 101)
        self.assertEqual(permissions.count(REPO + "/collaborators/casey/permission"), 1)

    def test_mentions_come_from_rendered_user_links(self):
        agent = '<a class="user-mention notranslate" href="https://github.com/niwa-bot">@niwa-bot</a>'
        rendered = ["<ul><li><pre><code>@niwa-bot example</code></pre></li></ul>",
                    f"<p>Earlier text\n{agent}</p>", f"<blockquote><p>{agent}</p></blockquote>",
                    '<a href="https://github.com/niwa-bot">@niwa-bot</a>',
                    '<a class="user-mention" href="https://other.invalid/niwa-bot">@niwa-bot</a>',
                    f"<code>{agent}</code>"]
        bodies = ["-     @niwa-bot example", "Earlier text\n    @niwa-bot", "> @niwa-bot", "@niwa-bot",
                  "@niwa-bot", "@niwa-bot"]
        self.api.comments = [dict(self.comment(i, body), body_html=html)
                             for i, (body, html) in enumerate(zip(bodies, rendered), 1)]
        rows = self.poll(self.connect())
        self.assertEqual([i for i in range(1, 7) if rows[f"comment:{i}"]["facts"]["mentions_agent"]], [2])
        self.assertTrue(any("since=" in query and headers["Accept"] == "application/vnd.github.full+json"
                            for path, query, _, headers in self.api.calls if path == REPO + "/issues/comments"))

    def test_comment_endpoint_410_is_not_thread_removal(self):
        connector = self.connect()
        send = dict(type="send", thread_id="issue:19", send_id="list", text="Reply")
        self.api.comments_error = 410
        self.assertEqual(connector.result(send)["state"], "not_sent")
        self.api.comments_error = None
        self.api.reject = 410
        self.assertIn(connector.result(dict(send, send_id="post"))["state"], ("not_sent", "unknown"))

    def test_echo_uses_original_sender_after_credentials_change(self):
        connector = self.connect(allow_users=[11, 80, 81])
        send = dict(type="send", thread_id="issue:19", send_id="old", text="old credential")
        self.assertEqual(connector.result(send)["state"], "sent")
        connector.state.lock.close()
        self.api.user = {"id": 81, "login": "new-bot"}
        body = self.api.posts[0]["body"]
        elsewhere = dict(self.comment(3, body, user=FIXTURE["user"]), issue_url=API + REPO + "/issues/20")
        self.api.comments = [self.comment(1, body, user=FIXTURE["user"]), self.comment(2, body, user=self.api.user),
                             elsewhere]
        rows = self.poll(self.connect(allow_users=[11, 80, 81]))
        self.assertNotIn("comment:1", rows)
        self.assertIn("comment:2", rows)
        self.assertIn("comment:3", rows)

    def test_markdown_indentation_and_emphasis(self):
        self.api.comments = [dict(self.comment(i, body), body_html=html) for i, (body, html) in enumerate(
            [("    @niwa-bot", "<pre><code>@niwa-bot</code></pre>"), ("**@niwa-bot**", f"<strong>{mention_link()}</strong>"),
             ("x*@niwa-bot", "<p>x*@niwa-bot</p>"), ("\t@niwa-bot", "<pre><code>@niwa-bot</code></pre>")], 1)]
        rows = self.poll(self.connect())
        self.assertEqual([num for num in range(1, 5) if rows[f"comment:{num}"]["facts"]["mentions_agent"]], [2])

    def test_forbidden_optional_reference_does_not_hold_starter(self):
        self.api.comments = [self.comment(6, "@niwa-bot fix #issuecomment-3")]
        self.api.reference_error = 403
        facts = self.poll(self.connect())["comment:6"]["facts"]
        self.assertTrue(facts["mentions_agent"])
        self.assertNotIn("referenced_comment_body", facts)

    def test_explicit_references_are_scoped_to_the_current_thread(self):
        path = REPO + "/issues/comments/"
        self.api.references[path + "3"] = self.comment(3, "The build fails on ARM.")
        self.api.references[path + "4"] = dict(self.comment(4, "Private thread"), issue_url=API + REPO + "/issues/20")
        self.api.references[path + "5"] = dict(self.comment(5, "Other repository"),
                                               issue_url=API + "/repos/acme/other/issues/19")
        explicit = "https://github.com/acme/widget/issues/19#issuecomment-3"
        self.api.comments = [self.comment(number, f"@niwa-bot fix this, see {ref}") for number, ref in (
            (6, "#issuecomment-3"), (7, explicit), (8, "#issuecomment-4"), (9, "#issuecomment-5"),
            (10, "#issuecomment-999"), (11, explicit.replace("/19#", "/20#")),
            (12, explicit.replace("github.com", "other.invalid")))]
        events = self.poll(self.connect())
        for number in (6, 7):
            facts = events[f"comment:{number}"]["facts"]
            self.assertEqual(facts["referenced_comment_body"], "The build fails on ARM.")
            self.assertEqual(facts["referenced_comment_url"], explicit)
        for number in range(8, 13):
            self.assertNotIn("referenced_comment_body", events[f"comment:{number}"]["facts"])
        self.assertEqual(sum(call[0] == path + "3" for call in self.api.calls), 2)

    def test_temporary_reference_error_does_not_hold_event(self):
        self.api.comments = [self.comment(6, "@niwa-bot fix #issuecomment-3")]
        self.api.references[REPO + "/issues/comments/3"] = self.comment(3, "The build fails on ARM.")
        connector = self.connect()
        with patch("time.monotonic", return_value=100) as monotonic:
            self.api.reference_error = 500
            self.assertNotIn("referenced_comment_body", self.poll(connector)["comment:6"]["facts"])
            self.assertIn("comment:6", connector.state.data["pending"])
            self.api.reference_error = None
            monotonic.return_value = 101
            self.assertEqual(self.poll(connector)["comment:6"]["facts"]["referenced_comment_body"],
                             "The build fails on ARM.")

    def test_inline_reply_resolves_its_parent_comment(self):
        parent = dict(self.comment(333, "Please test the error branch"), pull_request_url=API + REPO + "/pulls/20")
        self.api.references[REPO + "/pulls/comments/333"] = parent
        self.api.inline = [dict(parent, id=334, body="@niwa-bot fix this", in_reply_to_id=333)]
        facts = self.poll(self.connect())["review-comment:334"]["facts"]
        self.assertEqual(facts["referenced_comment_body"], parent["body"])
        self.assertEqual(facts["referenced_comment_url"], "https://github.com/acme/widget/pull/20#discussion_r333")

    def test_inline_followup_inherits_only_visible_same_pr_position(self):
        url = API + REPO + "/pulls/20"
        parent = dict(id=333, body="@niwa-bot check", pull_request_url=url, path="src/old.py", side="LEFT",
                      line=None, original_start_line=4, original_line=7, original_commit_id="a" * 40,
                      commit_id="b" * 40, diff_hunk="@@ -4,4 +4 @@\n-@niwa-bot")
        invalid = (dict(minimized=True), dict(pull_request_url=url + "1"), dict(pull_request_url=12))
        for i, change in enumerate(({}, *invalid), 333):
            self.api.references[REPO + f"/pulls/comments/{i}"] = dict(parent, id=i, **change)
            self.api.inline.append(dict(self.comment(i + 10, "still broken"), pull_request_url=url, in_reply_to_id=i))
        self.api.references[REPO + "/issues/comments/88"] = dict(id=88, body="earlier note",
                                                               issue_url=API + REPO + "/issues/20")
        self.api.inline.append(dict(self.comment(347, "see #issuecomment-88"), pull_request_url=url,
                                    path="src/old.py", in_reply_to_id=333))
        self.api.references[REPO + "/issues/comments/89"] = 403
        self.api.inline.append(dict(self.comment(348, "see #issuecomment-89"), pull_request_url=url,
                                    in_reply_to_id=333))
        events = self.poll(self.connect())
        facts = events["review-comment:343"]["facts"]
        self.assertFalse(facts["mentions_agent"])
        self.assertEqual(facts["body"], "still broken")
        for text in ("src/old.py", "LEFT", "4-7", "deleted", "outdated", "a" * 40, "-@niwa-bot"):
            self.assertIn(text, facts["review_location"])
        for key in ("review-comment:344", "review-comment:345", "review-comment:346"):
            self.assertNotIn("review_location", events[key]["facts"])
            self.assertNotIn("referenced_comment_body", events[key]["facts"])
        explicit = events["review-comment:347"]["facts"]
        self.assertIn("4-7", explicit["review_location"])
        self.assertEqual(explicit["referenced_comment_body"], "earlier note")
        denied = events["review-comment:348"]["facts"]
        self.assertIn("4-7", denied["review_location"])
        self.assertNotIn("referenced_comment_body", denied)

    def test_review_pins_private_comparison_to_each_current_head(self):
        with patch.dict(FIXTURE["repo"], private=True):
            connector = self.connect()
            self.poll(connector)
        self.assertNotIn(REPO + "/pulls/20", [path for path, *_ in self.api.calls])
        for head, change in (("b" * 40, "+original"), ("c" * 40, "+updated")):
            self.api.pull["head"]["sha"] = head
            self.api.compare_path = REPO + "/compare/" + "a" * 40 + "..." + head
            renamed = dict(status="renamed", previous_filename="old.py", filename="src/new.py", patch=change)
            self.api.comparison.update(commits=[dict(sha=head)], files=[renamed])
            review = connector.provider.review("pr:20")
            for text in ("acme/widget", "PR #20", "a" * 40, head, "old.py", "src/new.py", "renamed", change):
                self.assertIn(text, review)
            for _, _, payload, headers in self.api.calls[-2:]:
                self.assertIsNone(payload)
                self.assertEqual(headers["Authorization"], "Bearer fixture")

    def test_review_rejects_unverified_targets_before_comparison(self):
        provider = self.connect().provider
        disabled = GitHub(dict(repository="acme/widget", pull_requests=False), HTTP("fixture", self.api))
        before = len(self.api.calls)
        self.assertIsNone(disabled.review("pr:20"))
        for thread in ("issue:20", "discussion:20", "pr:20/files", None):
            self.assertIsNone(provider.review(thread))
        self.assertEqual(len(self.api.calls), before)
        pull = self.api.pull
        base = pull["base"]
        for change in (dict(number=21), dict(base=dict(base, repo=dict(id=401, full_name="acme/widget"))),
                       dict(base=dict(base, repo=dict(id=400, full_name="acme/other"))),
                       dict(base=dict(base, sha="a" * 39)), dict(head=dict(sha="x" * 40)), dict(head=None)):
            self.api.pull = dict(pull, **change)
            self.assertIsNone(provider.review("pr:20"))
        self.assertNotIn(self.api.compare_path, [path for path, *_ in self.api.calls])

    def test_review_rejects_mismatched_comparison(self):
        provider = self.connect().provider
        comparison = self.api.comparison
        for change in (dict(base_commit=dict(sha="f" * 40)), dict(commits=[dict(sha="f" * 40)]), dict(commits=[])):
            self.api.comparison = dict(comparison, **change)
            self.assertIsNone(provider.review("pr:20"))

    def test_review_without_contents_access_still_identifies_verified_revision(self):
        self.api.comparison = None
        review = self.connect().provider.review("pr:20")
        for text in ("acme/widget", "PR #20", "a" * 40, "b" * 40, "diff unavailable", "Contents"):
            self.assertIn(text, review)
        self.assertNotIn("secret", review)

    def test_review_marks_partial_file_lists_and_missing_or_cut_patches(self):
        provider = self.connect().provider
        self.api.pull["changed_files"] = 3
        files = self.api.comparison["files"]
        self.assertIn("partial", provider.review("pr:20"))
        files.extend([dict(status="removed", filename="logo.png"),
                      dict(status="modified", filename="big.txt", patch="+start", additions=3, deletions=0)])
        review = provider.review("pr:20")
        for text in ("removed logo.png", "binary", "missing", "big.txt", "+start", "truncated"):
            self.assertIn(text, review)
        self.api.comparison.pop("files")
        self.assertIn("diff unavailable", provider.review("pr:20"))

    def test_review_budget_includes_truncation_notice(self):
        self.api.comparison["files"][0]["patch"] = "+first\n" + "+added\n" * 6000 + "+last"
        review = self.connect().provider.review("pr:20")
        self.assertLessEqual(len(review), 32000)
        self.assertIn("+first", review)
        self.assertNotIn("+last", review)
        self.assertIn("truncated", review[-100:])

    def test_fetch_result_returns_pinned_review_for_thread(self):
        provider = self.connect().provider
        result = fetch_result(provider, dict(request_id="r", thread_id="pr:20"))
        expected = f"acme/widget PR #20\nbase {'a' * 40}\nhead {'b' * 40}\n\nmodified app.py\n+new code\n"
        self.assertEqual(result, dict(type="fetch_result", request_id="r", thread_id="pr:20", body=expected))

    def test_fetch_scopes_each_stable_id_and_reads_current_body_after_ack(self):
        connector = self.connect(discussions=True, issues=True, pull_requests=True)
        self.poll(connector)
        connector.ack("issue:19:opened")
        connector.state.lock.close()
        connector = self.connect(discussions=True)
        before = connector.state.file.read_bytes()
        self.api.issues[0]["body"] = "Current issue body"
        self.api.issues[1]["body"] = "Current PR body"
        self.api.references[REPO + "/issues/comments/91"] = self.comment(91, "Current comment")
        self.api.references[REPO + "/pulls/comments/92"] = dict(self.comment(92, "Inline comment"),
                                                               pull_request_url=API + REPO + "/pulls/20")
        foreign = dict(self.comment(93, "Private text"), issue_url=API + "/repos/acme/private/issues/19")
        self.api.references[REPO + "/issues/comments/93"] = foreign
        with patch.object(connector.state, "save", side_effect=AssertionError("Fetch wrote state")):
            for event_id, expected in (("issue:19:opened", "Current issue body"), ("pr:20:opened", "Current PR body"),
                                       ("comment:91", "Current comment"), ("review-comment:92", "Inline comment"),
                                       ("discussion:39:opened:2026-12-10T12:00:02Z", "@niwa-bot help"),
                                       ("discussion-comment:DC_1", "Reply")):
                self.assertEqual(fetch_result(connector.provider, dict(request_id="1", event_id=event_id))["body"],
                                 expected)
            self.api.discussion_repo = "acme/private"
            for event_id in ("comment:93", "discussion-comment:DC_1", "discussion:39:opened:2026-12-10T12:00:02Z",
                             "https://other.invalid/private", "pr:20:merged"):
                response = fetch_result(connector.provider, dict(request_id="2", event_id=event_id))
                self.assertNotIn("body", response)
                self.assertEqual(response["reason"], "Event body unavailable")
        self.assertEqual(connector.state.file.read_bytes(), before)

    def test_fetch_respects_disabled_comment_surfaces(self):
        connector = self.connect(issues=False)
        path = REPO + "/issues/comments/91"
        self.api.references[path] = self.comment(91, "Issue text")
        self.assertIsNone(connector.provider.fetch("comment:91"))
        self.api.references[path] = dict(self.comment(91, "PR text"), issue_url=API + REPO + "/issues/20",
                                         html_url="https://github.com/acme/widget/pull/20#issuecomment-91")
        self.assertEqual(connector.provider.fetch("comment:91"), "PR text")


startup_attempts = 0  # Scoped to one connector process, across new HTTP instances.


def offline_opener(*_handlers):
    """Install the fake before the connector's actual entry point imports urllib."""
    directory = Path(os.environ["FIXTURE_DIR"])
    remote = directory / "remote.json"
    phase = os.environ.get("FIXTURE_PHASE")
    forge = Forge()
    if phase == "fetch":
        forge.references[REPO + "/issues/comments/91"] = dict(
            id=91, issue_url=API + REPO + "/issues/19", body="🦊" * 8000)
    def open_request(request, timeout):
        global startup_attempts
        uri = urlsplit(request.full_url)
        path = uri.path
        if phase == "poll" and "since=" in uri.query and not (directory / "renewed").exists():
            raise HTTPError(request.full_url, 401, "Expired", Message(), BytesIO())
        if phase == "probe":
            with (directory / "requests").open("a") as log:
                print(uri.path + "?" + uri.query, file=log)
        if path == "/user" and phase == "startup":
            startup_attempts += 1
            if startup_attempts == 1:
                raise TimeoutError
            if startup_attempts == 2:
                headers = Message()
                headers["Retry-After"] = "1"
                raise HTTPError(request.full_url, 429, "", headers, BytesIO())
        if path == REPO + "/issues/19/comments":
            forge.posts = json.loads(remote.read_text()) if remote.exists() else []
            if request.data:
                with (directory / "post-attempts").open("a") as log:
                    print(phase or "unexpected retry", file=log)
                if phase == "after":
                    result = forge(request, timeout)
                    result.close()
                    remote.write_text(json.dumps(forge.posts))
                elif phase != "before":
                    raise AssertionError("Unexpected repeat POST")
                (directory / "crash-point").touch()
                threading.Event().wait()
        return forge(request, timeout)

    return type("OfflineOpener", (), {"open": staticmethod(open_request)})()


class ProcessTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name)
        self.state = self.directory / "state"
        self.state.mkdir()
        (self.directory / "sitecustomize.py").write_text(
            "import urllib.request\nfrom test_github import offline_opener\n"
            "urllib.request.build_opener = offline_opener\n"
        )

    def launch(self, phase="", **configure):
        package = Path(__file__).resolve().parents[1]
        env = dict(os.environ, GITHUB_TOKEN="fixture", FIXTURE_DIR=str(self.directory), FIXTURE_PHASE=phase,
                   PYTHONPATH=os.pathsep.join(map(str, [self.directory, package / "tests"])))
        if phase == "app":
            env["NIWA_GITHUB_APP_DIR"] = str(self.directory)
        else:
            env.pop("NIWA_GITHUB_APP_DIR", None)
        process = subprocess.Popen([sys.executable, "-B", "connector/main.py"], cwd=package, env=env,
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   bufsize=0)
        self.addCleanup(self.stop, process)
        self.assertEqual(self.read(process), {"type": "ready"})
        config = dict(type="configure", values={"repository": "acme/widget"}, state_dir=str(self.state))
        self.send(process, **dict(config, **configure))
        return process

    @staticmethod
    def stop(process):
        if process.poll() is None:
            process.kill()
        if not process.stdout.closed:
            process.communicate(timeout=5)

    @staticmethod
    def send(process, **message):
        process.stdin.write(json.dumps(message).encode() + b"\n")

    def read(self, process):
        self.assertTrue(select.select([process.stdout], [], [], 12)[0], "No connector frame arrived")
        line = process.stdout.readline()
        self.assertTrue(line, process.stderr.read().decode() if not line else "")
        return json.loads(line)

    def test_kill_before_and_after_post(self):
        for phase, state in (("before", "unknown"), ("after", "sent")):
            with self.subTest(phase=phase):
                point = self.directory / "crash-point"
                process = self.launch(phase)
                self.assertTrue(self.read(process)["ok"])
                send = dict(type="send", thread_id="issue:19", send_id=phase, text="Reply")
                self.send(process, **send)
                deadline = time.monotonic() + 10
                while not point.exists() and time.monotonic() < deadline and process.poll() is None:
                    time.sleep(0.01)
                self.assertTrue(point.exists(), "Connector never reached the fake POST boundary")
                self.stop(process)
                point.unlink()
                ledger = json.loads((self.state / "forge-v1.json").read_text())
                self.assertNotIn("result", ledger["sends"][phase])
                remote = self.directory / "remote.json"
                self.assertEqual(remote.exists(), phase == "after")
                restarted = self.launch()
                self.assertTrue(self.read(restarted)["ok"])
                self.assertEqual(self.read(restarted), dict(type="poll_health", ok=True))
                self.send(restarted, type="status", send_id=phase)
                result = self.read(restarted)
                self.assertEqual((result["type"], result["send_id"], result["state"]), ("send_result", phase, state))
                self.send(restarted, **send)
                self.assertEqual(self.read(restarted), result)
                self.stop(restarted)
        posts = json.loads(remote.read_text())
        self.assertEqual([post["body"] for post in posts], ["Reply\n\n" + marker("after")])
        self.assertEqual((self.directory / "post-attempts").read_text().splitlines(), ["before", "after"])

    def test_configure_retries_timeout_rate_limit_and_live_state_lock(self):
        held = State(self.state, "github.com/400", time.time())
        self.addCleanup(held.lock.close)
        process = self.launch("startup")
        for _ in range(3):
            response = self.read(process)
            self.assertEqual((response["type"], response["ok"], response["retryable"]),
                             ("configured", False, True))
            self.assertGreaterEqual(response["retry_in"], 1)
        held.lock.close()
        self.assertTrue(self.read(process)["ok"])

    def test_probe_does_not_open_state(self):
        process = self.launch("probe", probe=True, state_dir=str(self.state / "missing"))
        response = self.read(process)
        self.assertTrue(response["ok"])
        self.assertIsNone(response["can_read"])
        self.assertNotIn("can_fetch", response)
        self.assertIn("not verified", response["error"])
        self.assertEqual(process.wait(timeout=5), 0)
        self.assertEqual(process.stdout.read(), b"")
        self.assertEqual(list(self.state.iterdir()), [])
        self.assertEqual((self.directory / "requests").read_text().splitlines(),
                         ["/user?", REPO + "?"])

    def test_app_watcher_recovers_when_host_renews_after_startup(self):
        process = self.launch("app")
        waiting = self.read(process)
        self.assertFalse(waiting["ok"])
        self.assertTrue(waiting["retryable"])
        app_file(self.directory)
        configured = self.read(process)
        self.assertTrue(configured["ok"])
        self.assertEqual(configured["account"], "garden[bot]")
        self.assertNotIn("temporary", (self.state / "forge-v1.json").read_text())

    def test_app_probe_never_falls_back_or_exposes_token(self):
        for value in (None, b'{"token":"private-material"', b'\xffprivate-material'):
            if value is not None:
                app_file(self.directory).write_bytes(value)
            process = self.launch("app", probe=True)
            response = self.read(process)
            self.assertFalse(response["ok"])
            self.assertIn("renewal", response["error"])
            self.assertNotIn("private-material", str(response))
            self.assertEqual(process.communicate(timeout=5), (b"", b""))
        app_file(self.directory)
        process = self.launch("app", probe=True)
        response = self.read(process)
        self.assertTrue(response["ok"])
        self.assertEqual(response["account"], "garden[bot]")
        self.assertFalse(response["can_post"])
        self.assertNotIn("temporary", str(response))
        self.assertEqual(process.communicate(timeout=5), (b"", b""))
        self.assertEqual(list(self.state.iterdir()), [])

    def test_no_feeds_reports_idle_instead_of_waiting_for_a_poll(self):
        process = self.launch(values=dict(repository="acme/widget", issues=False, pull_requests=False, discussions=False))
        self.assertTrue(self.read(process)["ok"])
        self.assertEqual(self.read(process), dict(type="poll_health", ok=None))

    def test_feed_failures_report_unhealthy_until_successful_poll(self):
        process = self.launch("poll", values=dict(repository="acme/widget", poll_seconds=5))
        self.assertTrue(self.read(process)["can_read"])
        self.assertEqual(self.read(process), dict(type="poll_health", ok=False))
        (self.directory / "renewed").touch()
        self.assertEqual(self.read(process), dict(type="poll_health", ok=True))

    def test_fetch_stdio_returns_bounded_body_or_reason(self):
        process = self.launch("fetch")
        configured = self.read(process)
        self.assertTrue(configured["can_fetch"])
        self.assertTrue(configured["can_review"])
        self.assertEqual(configured["inbox_views"], [
            dict(name="body", target="event_id", kinds=["opened", "comment"], surfaces=["issue", "pr"]),
            dict(name="review", target="thread_id", thread_prefix="pr:")])
        self.assertEqual(self.read(process), dict(type="poll_health", ok=True))
        for request_id, event_id in (("1", "comment:91"), ("2", "comment:92")):
            self.send(process, type="fetch", request_id=request_id, event_id=event_id)
            frame = self.read(process)
            self.assertEqual((frame["type"], frame["request_id"], frame["event_id"]),
                             ("fetch_result", request_id, event_id))
            if request_id == "1":
                self.assertEqual(frame["body"], "🦊" * 4000)
            else:
                self.assertNotIn("body", frame)
                self.assertEqual(frame["reason"], "Event not found or accessible")
