"""Exercise GitLab REST requests against offline response snapshots."""

from datetime import datetime, timezone
from email.message import Message
from io import BytesIO
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "connector"))
from main import GitLab, HTTP, origin, timestamp
from wire import Connector, fetch_result, marker


HOST = "https://gitlab.example"
PROJECT = "/projects/40"
FIXTURE = json.loads(Path(__file__).with_name("fixtures").joinpath("project.json").read_text())
NOW = timestamp("2026-12-10T12:00:00Z")


class Response(BytesIO):
    def __init__(self, value, headers):
        super().__init__(json.dumps(value).encode())
        self.headers = headers


def mention_link(login, user_id=80, *, host=HOST):
    return f'<a href="{host}/{login}" class="gfm gfm-project_member js-user-link" data-user="{user_id}">@{login}</a>'


class Forge:
    def __init__(self, host=HOST):
        def on_host(row):
            return dict(row, web_url=host + row["web_url"].removeprefix(HOST))

        self.host = host
        self.project = on_host(FIXTURE["project"])
        self.calls = []
        self.user = FIXTURE["user"]
        self.posts = {}
        self.reject = None
        self.lose_reply = False
        self.member = FIXTURE["member"]
        self.member_error = False
        self.member_errors = {}
        self.issues = [on_host(row) for row in FIXTURE["issues"]]
        self.merge_requests = [on_host(row) for row in FIXTURE["merge_requests"]]
        self.notes = {key: list(rows) for key, rows in FIXTURE["notes"].items()}
        self.discussions = []
        self.versions = {}
        self.page_error = False
        self.reference_error = None
        self.notes_error = None
        self.markdown = {}
        self.markdown_errors = {}
        self.markdown_quota = None

    def __call__(self, request, timeout):
        uri = urlsplit(request.full_url)
        assert f"{uri.scheme}://{uri.netloc}" == self.host, request.full_url
        path, query = uri.path.removeprefix("/api/v4"), parse_qs(uri.query)
        headers = Message()
        payload = json.loads(request.data) if request.data else None
        self.calls.append((path, query, payload, dict(request.headers)))
        if path == "/user":
            value = self.user
        elif path == "/projects/acme%2Fwidget":
            value = self.project
        elif path == "/markdown":
            assert payload["gfm"] is True and payload["project"] == "acme/widget"
            text = payload["text"]
            code = 429 if self.markdown_quota == 0 else self.markdown_errors.get(text)
            if isinstance(code, Exception):
                raise code
            if code:
                headers["Retry-After"] = "12"
                raise HTTPError(request.full_url, code, "", headers, BytesIO())
            if self.markdown_quota is not None:
                self.markdown_quota -= 1
            fallback = " ".join(mention_link(login, 81 if login.endswith(".extra") else 80, host=self.host)
                                for login in re.findall(r"(?:^|\s)@([\w.]+)", text))
            value = {"html": self.markdown.get(text, fallback)}
        elif path.startswith(PROJECT + "/members/all/"):
            code = 503 if self.member_error else self.member_errors.get(int(path.rsplit("/", 1)[1]))
            if isinstance(code, Exception):
                raise code
            if code:
                headers["Retry-After"] = "12"
                raise HTTPError(request.full_url, code, "", headers, BytesIO())
            if path != PROJECT + "/members/all/33":
                raise HTTPError(request.full_url, 404, "", headers, BytesIO())
            value = self.member
        elif path == PROJECT + "/issues":
            if query.get("page") == ["2"]:
                if self.page_error:
                    raise HTTPError(request.full_url, 500, "", headers, BytesIO())
                value = self.issues[1:]
            else:
                value = self.issues[:1]
                headers["X-Next-Page"] = "2"
            etag = '"issues-' + query.get("page", ["1"])[0] + '"'
            headers["ETag"] = etag
            if request.headers.get("If-none-match") == etag:
                raise HTTPError(request.full_url, 304, "", headers, BytesIO())
        elif path == PROJECT + "/merge_requests":
            value = self.merge_requests
        elif path == PROJECT + "/merge_requests/9/discussions":
            value = [{"notes": [note]} for note in self.notes["9"]] + self.discussions
        elif path.startswith(PROJECT + "/merge_requests/9/versions"):
            assert request.get_method() == "GET" and request.headers["Private-token"] == "fixture"
            value = self.versions.get(path.rsplit("/", 1)[1])
            if value is None:
                raise HTTPError(request.full_url, 404, "", headers, BytesIO())
        elif "/notes/" in path:
            iid, remote_id = path.split("/")[-3::2]
            value = next((note for note in self.notes.get(iid, []) if note["id"] == int(remote_id)), None)
            if self.reference_error or value is None:
                raise HTTPError(request.full_url, self.reference_error or 404, "", headers, BytesIO())
        elif path.endswith("/notes"):
            iid = path.split("/")[-2]
            if payload:
                if self.reject:
                    raise HTTPError(request.full_url, self.reject, "", headers, BytesIO())
                value = dict(id=600, author=FIXTURE["user"], body=payload["body"],
                             created_at="2026-12-10T12:00:07Z")
                self.posts.setdefault(path, []).append(value)
                if self.lose_reply:
                    raise URLError("lost HTTP response")
            else:
                if self.notes_error:
                    raise HTTPError(request.full_url, self.notes_error, "", headers, BytesIO())
                value = self.notes.get(iid, []) + self.posts.get(path, [])
        elif path == PROJECT + "/issues/19":
            value = self.issues[0]
        elif path == PROJECT + "/merge_requests/9":
            value = self.merge_requests[0]
        elif path == PROJECT + "/issues/21":
            raise HTTPError(request.full_url, 404, "", headers, BytesIO())
        elif path == PROJECT + "/issues/22":
            raise HTTPError(request.full_url, 410, "", headers, BytesIO())
        else:
            raise AssertionError(f"Unexpected fixture request: {path}")
        return Response(value, headers)


class GitLabTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.api = Forge()
        self.now = NOW + 0.5

    def connect(self, *, login=None, **values):
        if login is not None:
            self.api.user = dict(FIXTURE["user"], username=login)
        options = dict(host=HOST, project="acme/widget", allow_users=[11, 22], block_users=[22],
                       allow_members=True)
        options.update(values)
        connector = Connector(GitLab(options, HTTP(HOST, "fixture", self.api)), self.directory.name,
                              lambda: self.now)
        self.addCleanup(connector.state.lock.close)
        return connector

    def test_watch_project_and_dormant_issue(self):
        connector = self.connect()
        self.now += 60
        events = []
        connector.poll(events.append)
        self.assertEqual([row["event_id"] for row in events],
                         ["issue:19:opened:2026-12-10T12:00:02.000Z", "issue:2:note:13",
                          "mr:9:opened:2026-12-10T12:00:04.000Z", "mr:9:note:44"])
        self.assertEqual([row["facts"]["author_allowed"] for row in events], [True, False, True, True])
        self.assertEqual([row["facts"].get("review_thread") for row in events], [None, None, "mr:9", "mr:9"])
        self.assertEqual([row["facts"]["mentions_agent"] for row in events], [True, False, True, False])
        self.assertNotIn("Hey @niwa.bot", [payload["text"] for path, _, payload, _ in self.api.calls if path == "/markdown"])
        self.assertFalse(any(path.endswith("/members/all/22") for path, *_ in self.api.calls))
        connector.ack("issue:2:note:13")
        original = events[:]
        self.now += 30
        connector.poll(events.append)
        self.assertEqual(events[4:], [original[0], *original[2:]])
        self.assertTrue(any("If-none-match" in headers for _, _, _, headers in self.api.calls))
        connector.state.lock.close()
        self.api.member = dict(FIXTURE["member"], state="blocked")
        reopened = self.connect()
        recovered = []
        reopened.offer(recovered.append)
        self.assertEqual([row["facts"]["author_allowed"] for row in recovered], [True, False, False])

    def test_lost_merge_request_post_and_reconciliation(self):
        connector = self.connect()
        self.api.lose_reply = True
        outgoing = dict(type="send", thread_id="mr:9", send_id="abc", text="Exact reply.")
        self.assertEqual(connector.result(outgoing)["state"], "unknown")
        path = PROJECT + "/merge_requests/9/notes"
        self.assertEqual(list(self.api.posts), [path])
        self.assertEqual(self.api.posts[path][0]["body"], "Exact reply.\n\n" + marker("abc"))
        connector.state.lock.close()
        reopened = self.connect()
        result = reopened.result(dict(type="status", send_id="abc"))
        self.assertEqual(result, dict(state="sent", remote_id="600",
                                      url=HOST + "/acme/widget/-/merge_requests/9#note_600"))
        self.assertEqual(reopened.result(outgoing), result)
        self.assertEqual(len(self.api.posts[path]), 1)

    def test_same_ids_are_isolated_between_origins(self):
        other = Forge("https://other.gitlab.example")
        first_dir = Path(self.directory.name) / "first"
        second_dir = Path(self.directory.name) / "second"
        first_dir.mkdir()
        second_dir.mkdir()

        def connect(api, directory):
            options = dict(host=api.host, project="acme/widget", issues=False, allow_users=[33])
            with (patch.dict(os.environ, GITLAB_TOKEN="fixture"),
                  patch("main.build_opener", return_value=SimpleNamespace(open=api))):
                connector = Connector(GitLab(options), directory, lambda: self.now)
            self.addCleanup(connector.state.lock.close)
            return connector

        first, second = connect(self.api, first_dir), connect(other, second_dir)
        event_id, thread_id = "mr:9:note:44", "mr:9"
        first_cutoff = self.now + 30
        self.now = first_cutoff
        first_events, second_events = [], []
        first.poll(first_events.append)
        self.now += 30
        second.poll(second_events.append)
        for api, events in ((self.api, first_events), (other, second_events)):
            [note] = [row for row in events if row["event_id"] == event_id]
            self.assertEqual(note["thread_id"], thread_id)
            self.assertEqual(note["facts"]["url"], api.host + "/acme/widget/-/merge_requests/9#note_44")
        first.ack(event_id)

        outgoing = dict(type="send", thread_id=thread_id, send_id="same-id", text="Reply")
        path = PROJECT + "/merge_requests/9/notes"
        status = dict(type="status", send_id=outgoing["send_id"])
        for api, directory, connector, cutoff, pending in (
                (self.api, first_dir, first, first_cutoff, False),
                (other, second_dir, second, self.now, True)):
            with self.subTest(origin=api.host):
                result = dict(state="sent", remote_id="600",
                              url=api.host + "/acme/widget/-/merge_requests/9#note_600")
                self.assertEqual(connector.result(outgoing), result)
                connector.state.lock.close()
                reopened = connect(api, directory)
                self.assertEqual(reopened.state.data["cursor"], cutoff)
                replayed = []
                reopened.offer(replayed.append)
                self.assertEqual(event_id in {row["event_id"] for row in replayed}, pending)
                self.assertEqual(reopened.result(status), result)
                self.assertEqual(reopened.result(outgoing), result)
                self.assertEqual([note["body"] for note in api.posts[path]],
                                 ["Reply\n\n" + marker(outgoing["send_id"])])
                reopened.state.lock.close()

        with self.assertRaisesRegex(ValueError, "Connector data belongs to a different source"):
            connect(other, first_dir)

    def test_no_quick_action_or_write_retry(self):
        connector = self.connect()
        outgoing = dict(type="send", thread_id="issue:19", send_id="command", text="Code\n  /close")
        self.assertEqual(connector.result(outgoing)["state"], "not_sent")
        self.assertFalse(any(payload for _, _, payload, _ in self.api.calls))
        outgoing.update(send_id="unknown", text="Text")
        self.api.reject = 502
        self.assertEqual(connector.result(outgoing)["state"], "unknown")
        self.api.reject = None
        self.assertEqual(connector.result(outgoing)["state"], "unknown")
        self.assertEqual(self.api.posts, {})

    def test_refuses_foreign_pagination_and_credentials_in_origins(self):
        http = HTTP(HOST, "fixture", self.api)
        with self.assertRaises(ValueError):
            http.call("https://someone.invalid/api/v4/projects/40/issues")
        with self.assertRaises(ValueError):
            origin("https://user:token@gitlab.example")
        self.assertEqual(self.api.calls, [])

    def test_replay_uses_current_handle_and_surface(self):
        self.api.notes["19"] = [dict(id=10, author=FIXTURE["issues"][0]["author"],
                                     created_at="2026-12-10T12:00:03Z", body="@new.bot")]
        connector = self.connect()
        self.now += 30
        rows = []
        connector.poll(rows.append)
        self.assertTrue(rows[0]["facts"]["mentions_agent"])
        self.assertFalse(next(row for row in rows if row["event_id"] == "issue:19:note:10")["facts"]["mentions_agent"])
        connector.state.lock.close()
        restarted = self.connect(mention="new.bot", merge_requests=False)
        rows = []
        restarted.offer(rows.append)
        self.assertTrue(all(row["thread_id"].startswith("issue:") for row in rows))
        self.assertFalse(rows[0]["facts"]["mentions_agent"])
        self.assertTrue(next(row for row in rows if row["event_id"] == "issue:19:note:10")["facts"]["mentions_agent"])

    def test_replay_progress_with_sustained_fresh_traffic(self):
        self.api.issues = self.api.issues[:1]
        self.api.issues[0]["created_at"] = "2026-12-09T12:00:00Z"
        connector = self.connect(merge_requests=False)
        notes = self.api.notes["19"] = []

        def append_notes(numbers):
            notes.extend(dict(id=i, author=FIXTURE["issues"][0]["author"],
                              created_at="2026-12-10T12:00:03Z", body="text") for i in numbers)

        def poll():
            rows = []
            connector.poll(rows.append)
            return {row["event_id"] for row in rows}

        append_notes([1])
        self.now += 4
        replay = "issue:19:note:1"
        self.assertEqual(poll(), {replay})
        for start in (200, 400, 600):
            append_notes(range(start, start + 100))
            self.now += 1
            batch = poll()
            self.assertEqual(len(batch), 100)
            self.assertTrue(replay in batch, f"replay starved in round {start}")
            self.assertIn(f"issue:19:note:{start}", batch)
            for event_id in batch - {replay}:
                connector.ack(event_id)

    def test_expired_alias_replay_renders_under_sustained_fresh_traffic(self):
        issue = dict(self.api.issues[0], created_at="2026-12-09T12:00:00Z")
        self.api.issues = [issue]
        replay = "issue:19:note:1"
        old_body = "@alias original account"
        old_link = mention_link("old-user", 80)
        self.api.markdown.update({"@alias": old_link, old_body: old_link})
        self.api.notes = {"19": [dict(id=1, author=issue["author"], body=old_body,
                                      created_at="2026-12-10T12:00:03Z")]}
        connector = self.connect(mention="alias", merge_requests=False)
        self.now += 130

        def poll():
            rows = []
            self.api.calls.clear()
            connector.poll(rows.append)
            renders = [payload["text"] for path, _, payload, _ in self.api.calls if path == "/markdown"]
            return {row["event_id"]: row["facts"]["mentions_agent"] for row in rows}, renders

        with patch("time.monotonic", return_value=100) as monotonic:
            self.assertEqual(poll(), ({replay: True}, ["@alias", old_body]))
            self.api.markdown["@alias"] = mention_link("new-user", 43)
            replayed = []
            for start in (200, 400, 600):
                self.now += 301
                monotonic.return_value += 301
                created = datetime.fromtimestamp(self.now - 1, timezone.utc).isoformat()
                for iid in range(start, start + 100):
                    self.api.issues.append(dict(issue, iid=iid))
                    self.api.notes[str(iid)] = [dict(id=iid, author=issue["author"],
                                                     created_at=created, body=f"@alias fresh {iid}")]
                batch, renders = poll()
                self.assertEqual(len(renders), 100)
                self.assertEqual(renders[0], "@alias")
                self.assertTrue(batch.keys() - {replay}, "fresh offers must still progress")
                replayed.append((old_body in renders, batch.get(replay)))
                for event_id in batch.keys() - {replay}:
                    connector.ack(event_id)
            self.assertEqual(replayed, [(True, False)] * 3)

    def test_note_mentions_edits_authored_echo_and_same_second_order(self):
        owner = FIXTURE["user"]
        alice = FIXTURE["issues"][0]["author"]
        when = "2026-12-10T12:00:00.500Z"
        trailer = "\n\n" + marker("abc")
        connector = self.connect(allow_users=[11, 80])
        send = dict(type="send", thread_id="issue:19", send_id="abc", text="own post")
        self.assertEqual(connector.result(send)["state"], "sent")
        self.api.notes["19"] = [
            dict(id=19, author=alice, body="quotes @niwa.bot" + trailer),
            dict(id=12, author=alice, updated_at="2026-12-10T12:00:01Z", body="@niwa.bot edit"),
            dict(id=11, author=alice, body="`@niwa.bot`\n\n> @niwa.bot\n\nx!@niwa.bot.example"),
            dict(id=10, author=owner, body="own post" + trailer),
            dict(id=20, author=owner, body="ordinary @niwa.bot"),
        ]
        self.api.markdown[self.api.notes["19"][2]["body"]] = (
            f"<p><code>@niwa.bot</code></p><blockquote>{mention_link('niwa.bot')}</blockquote>"
            "<p>x!@niwa.bot.example</p>")
        for note in self.api.notes["19"]:
            note["created_at"] = when
        self.now += 30
        rows = []
        connector.poll(rows.append)
        notes = [row for row in rows if row["event_id"].startswith("issue:19:note:")]
        self.assertEqual([row["event_id"] for row in notes],
                         [f"issue:19:note:{number}" for number in (19, 20, 11, 12)])
        self.assertEqual([row["facts"]["mentions_agent"] for row in notes], [True, True, False, False])
        self.assertTrue(all(row["facts"]["author_allowed"] for row in notes))

    def test_member_unavailability_does_not_decide_denial(self):
        connector = self.connect()
        self.api.member_error = True
        self.now += 30
        with patch("time.monotonic", return_value=100) as monotonic:
            rows = []
            connector.poll(rows.append)
            self.assertFalse(any(row["thread_id"] == "mr:9" for row in rows))
            self.assertEqual(connector.state.data["cursor"], self.now)
            self.api.member_error = False
            monotonic.return_value = 111
            connector.offer(rows.append)
            self.assertFalse(any(row["thread_id"] == "mr:9" for row in rows))
            monotonic.return_value = 112
            connector.offer(rows.append)
            decisions = [row["facts"]["author_allowed"] for row in rows if row["thread_id"] == "mr:9"]
            self.assertEqual(decisions, [True, True])

    def test_non_posting_reasons_are_durable(self):
        connector = self.connect()
        self.api.issues[0]["discussion_locked"] = True
        self.api.merge_requests[0]["state"] = "closed"
        for thread, state, reason in (("issue:19", "not_sent", "locked"), ("mr:9", "not_sent", "closed"),
                                      ("issue:21", "not_sent", "find or show")):
            send = dict(type="send", thread_id=thread, send_id=thread, text="Reply")
            result = connector.result(send)
            self.assertEqual(result["state"], state)
            self.assertIn(reason, result["error"])
            self.assertEqual(connector.result(dict(type="status", send_id=thread)), result)
        self.api.issues[0]["moved_to_id"] = 1
        self.assertEqual(connector.result(dict(type="send", thread_id="issue:19", send_id="moved", text="Reply"))[
            "state"], "not_sent")
        self.assertFalse(any(payload for _, _, payload, _ in self.api.calls))

    def test_references_are_same_thread_and_exclude_internal_notes(self):
        author = FIXTURE["issues"][0]["author"]
        created = "2026-12-10T12:00:07Z"
        note = dict(author=author, created_at=created)
        root = dict(note, id=80, body="Wrong argument order")
        self.api.notes["19"] = [dict(note, id=81, body="@niwa.bot fix #note_80"), root,
                                dict(note, id=82, body="@niwa.bot fix #note_14"),
                                dict(note, id=14, body="Private data", internal=True)]
        self.api.notes["2"].insert(0, dict(note, id=83, body="@niwa.bot fix #note_80"))
        self.api.discussions = [{"notes": [dict(note, id=90, body="This needs a test"),
                                           dict(note, id=91, body="@niwa.bot fix this")]},
                                {"notes": [dict(note, id=92, body="@niwa.bot fix #note_90")]}]
        events = []
        connector = self.connect()
        self.now += 30
        connector.poll(events.append)
        facts = {event["event_id"]: event["facts"] for event in events}
        self.assertEqual(facts["issue:19:note:81"]["referenced_comment_body"], root["body"])
        self.assertEqual(facts["issue:19:note:81"]["referenced_comment_url"], HOST + "/acme/widget/-/issues/19#note_80")
        self.assertNotIn("referenced_comment_body", facts["issue:2:note:83"])
        self.assertNotIn("referenced_comment_body", facts["issue:19:note:82"])
        for remote_id in (91, 92):
            self.assertEqual(facts[f"mr:9:note:{remote_id}"]["referenced_comment_body"], "This needs a test")
            self.assertEqual(facts[f"mr:9:note:{remote_id}"]["referenced_comment_url"],
                             HOST + "/acme/widget/-/merge_requests/9#note_90")

    def test_inline_review_location_follows_public_discussion_without_a_mention(self):
        self.api.merge_requests[0].update(sha="c" * 40)
        note = self.api.notes["9"][0]
        position = dict(old_path="old.py", new_path="new.py", base_sha="a" * 40, head_sha="b" * 40,
                        line_range=dict(start=dict(type="new", new_line=8), end=dict(type="new", new_line=11)))
        root = dict(note, id=90, body="Check this", position=position, diff_hunk="+@niwa.bot" + "x" * 2000)
        reply = dict(note, id=91, body="Try again")
        self.api.discussions = [dict(notes=[root, reply]),
                                dict(notes=[dict(root, id=92, internal=True), dict(reply, id=93)])]
        connector = self.connect()
        self.now += 30
        events = []
        connector.poll(events.append)
        facts = {row["event_id"]: row["facts"] for row in events}
        location = facts["mr:9:note:90"]["review_location"]
        for text in ("old.py", "new.py", "renamed", "new 8-11", "a" * 40, "b" * 40, "outdated", "+@niwa.bot"):
            self.assertIn(text, location)
        self.assertLessEqual(len(location), 1200)
        followup = facts["mr:9:note:91"]
        self.assertEqual(followup["review_location"], location)
        self.assertEqual(followup["body"], "Try again")
        self.assertFalse(followup["mentions_agent"])
        self.assertNotIn("review_location", facts["mr:9:note:93"])
        self.assertNotIn("review_location", facts["mr:9:note:44"])

    def test_inline_review_preserves_old_side_and_both_context_coordinates(self):
        note = self.api.notes["9"][0]
        position = dict(old_path="lost.py", new_path="lost.py", old_line=7, deleted_file=True)
        self.api.discussions = [dict(notes=[dict(note, id=90, position=position),
                                            dict(note, id=91, position=dict(old_line=9, new_line=12,
                                                                           new_path="kept.py"))])]
        connector = self.connect()
        self.now += 30
        events = []
        connector.poll(events.append)
        facts = {row["event_id"]: row["facts"] for row in events}
        self.assertIn("lost.py (deleted); old 7", facts["mr:9:note:90"]["review_location"])
        self.assertIn("kept.py; old 9; new 12", facts["mr:9:note:91"]["review_location"])

    def test_inline_review_preserves_mixed_range_sides_and_explicit_outdated_flag(self):
        lines = dict(start=dict(type="new", new_line=10), end=dict(type="old", old_line=11, new_line=11))
        position = dict(new_path="foo", line_range=lines, diff="-gone")
        self.api.notes["9"] = [dict(self.api.notes["9"][0], position=position, outdated=True)]
        connector = self.connect(issues=False)
        self.now += 30
        events = []
        connector.poll(events.append)
        location = events[-1]["facts"]["review_location"]
        for text in ("new 10", "old 11", "outdated", "-gone"):
            self.assertIn(text, location)
        self.assertNotIn("new 10-11", location)

    def review_version(self, version=110, head="b" * 40, patch="+original"):
        refs = dict(base_sha="a" * 40, head_sha=head)
        self.api.merge_requests[0].update(id=105, project_id=40, sha=head, diff_refs=refs)
        row = dict(id=version, merge_request_id=105, base_commit_sha=refs["base_sha"], head_commit_sha=head,
                   state="collected", real_size="1")
        self.api.versions["versions"] = [row]
        self.api.versions[str(version)] = dict(row, diffs=[dict(new_path="main.py", diff=patch)])
        return self.api.versions[str(version)]

    def test_private_review_reads_the_current_version_each_time(self):
        self.review_version()
        provider = self.connect().provider
        original = provider.review("mr:9")
        for text in (HOST, "acme/widget", "!9", "a" * 40, "b" * 40, "main.py", "+original"):
            self.assertIn(text, original)
        self.review_version(111, "c" * 40, "+updated")
        updated = provider.review("mr:9")
        self.assertIn("c" * 40, updated)
        self.assertIn("+updated", updated)
        self.assertNotIn("+original", updated)

    def test_fetch_result_returns_review_for_thread(self):
        self.review_version()
        connector = self.connect()
        result = fetch_result(connector.provider, dict(request_id="r", thread_id="mr:9"))
        self.assertEqual(result, dict(type="fetch_result", request_id="r", thread_id="mr:9",
                                      body=connector.provider.review("mr:9")))

    def test_review_refuses_unverified_project_thread_or_revision(self):
        version = self.review_version()
        provider = self.connect().provider
        mr = self.api.merge_requests[0]
        latest = self.api.versions["versions"][0]
        for row, changes in ((mr, dict(project_id=41)), (mr, dict(target_project_id=41)),
                             (mr, dict(iid=8)), (mr, dict(diff_refs=None)),
                             (mr, dict(sha="c" * 40)), (mr["diff_refs"], dict(base_sha="main")),
                             (latest, dict(id="../42")), (latest, dict(head_commit_sha="c" * 40)),
                             (version, dict(merge_request_id=106)), (version, dict(id=111)),
                             (version, dict(base_commit_sha="c" * 40)), (version, dict(head_commit_sha="c" * 40))):
            with self.subTest(changes=changes), patch.dict(row, changes):
                self.assertIsNone(provider.review("mr:9"))
        self.review_version(head="abc123")
        self.assertIsNone(provider.review("mr:9"))

    def test_review_only_reads_enabled_merge_requests(self):
        provider = self.connect(merge_requests=False).provider
        self.api.calls.clear()
        for thread in ("issue:19", "mr:9", "mr:9/versions"):
            self.assertIsNone(provider.review(thread))
        self.assertEqual(self.api.calls, [])

    def test_review_keeps_verified_revision_when_diff_unavailable(self):
        version = self.review_version()
        provider = self.connect().provider
        for missing in ({"versions": []}, {"110": None}, {"110": dict(version, diffs=[])}):
            with self.subTest(missing=missing), patch.dict(self.api.versions, missing):
                result = provider.review("mr:9")
                for text in ("acme/widget", "!9", "b" * 40, "diff unavailable"):
                    self.assertIn(text, result)

    def test_review_marks_partial_binary_missing_and_truncated_diffs(self):
        version = self.review_version()
        provider = self.connect().provider
        version.update(state="overflow", real_size="1000+", diffs=[
            dict(new_path="logo.png", diff=""), dict(new_path="big", too_large=True),
            dict(new_path="auto", collapsed=True), dict(new_path="last", diff="+" + "x" * 32000)])
        result = provider.review("mr:9")
        self.assertLessEqual(len(result), 32000)
        for text in ("partial", "overflow", "logo.png", "binary", "too_large", "collapsed", "+xxx", "truncated"):
            self.assertIn(text, result)

    def test_review_notices_fit_even_when_last_file_is_missing(self):
        version = self.review_version(patch="+" + "x" * 31859)
        version.update(real_size="2")
        version["diffs"].append(None)
        result = self.connect().provider.review("mr:9")
        self.assertLessEqual(len(result), 32000)
        self.assertTrue(result.endswith("[partial diff: truncated]"))

    def test_subsecond_boundary_and_edited_opening_posts(self):
        updated = "2026-12-10T12:00:06Z"
        self.api.issues[0].update(updated_at=updated)
        self.api.merge_requests[0].update(updated_at=updated)
        self.api.notes["19"] = [dict(id=i, author=self.api.issues[0]["author"],
                                     created_at=f"2026-12-10T12:00:00.{ms}Z", body="@niwa.bot")
                                for i, ms in ((1, "750"), (2, "250"))]
        connector = self.connect()
        self.now += 30
        rows = []
        connector.poll(rows.append)
        facts = {row["event_id"]: row["facts"] for row in rows}
        self.assertIn("issue:19:note:1", facts)
        self.assertNotIn("issue:19:note:2", facts)
        self.assertFalse(facts["issue:19:opened:2026-12-10T12:00:02.000Z"]["mentions_agent"])
        self.assertFalse(facts["mr:9:opened:2026-12-10T12:00:04.000Z"]["mentions_agent"])

    def test_merge_precedes_close_after_tied_note_and_replays_in_order(self):
        when = self.api.notes["9"][0]["created_at"]
        self.api.merge_requests[0].update(state="merged", merged_at=when, closed_at=None)
        connector = self.connect(issues=False)
        self.now += 30
        rows = []
        connector.poll(rows.append)
        self.assertEqual([row["facts"]["kind"] for row in rows],
                         ["opened", "comment", "mr_merged", "thread_closed"])
        self.assertEqual(rows[2]["event_id"], "mr:9:merged")
        self.assertEqual(rows[2]["facts"]["body"], "Merge request merged.")
        self.assertEqual(rows[3]["event_id"], f"mr:9:thread_closed:{when}")
        self.assertFalse(any(row["facts"]["mentions_agent"] for row in rows[2:]))
        connector.state.lock.close()
        replay = []
        self.connect(issues=False).offer(replay.append)
        self.assertEqual(replay, rows)

    def test_plain_mr_close_replays_without_a_merge(self):
        when = "2026-12-10T12:00:06Z"
        self.api.merge_requests[0].update(state="closed", closed_at=when, merged_at=None)
        self.now += 5  # Only the close is newer than the connection.
        connector = self.connect(issues=False)
        self.now += 30
        rows = []
        connector.poll(rows.append)
        connector.offer(rows.append)
        self.assertEqual([(row["event_id"], row["facts"]["kind"]) for row in rows],
                         [(f"mr:9:thread_closed:{when}", "thread_closed")] * 2)

    def test_pending_permission_failed_page_and_close_keep_thread_order(self):
        self.api.issues[0].update(closed_at="2026-12-10T12:00:03Z")
        author = self.api.issues[0]["author"]
        self.api.issues[0]["author"] = self.api.merge_requests[0]["author"]
        self.api.notes["19"] = [dict(id=700, author=author, created_at="2026-12-10T12:00:03Z", body="Follow-up")]
        connector = self.connect()
        self.now += 30
        gave = []
        with patch("time.monotonic", return_value=100) as monotonic:
            self.api.page_error = True
            connector.poll(gave.append)
            self.assertFalse(any(row["thread_id"] == "issue:19" for row in gave))
            connector.state.lock.close()
            connector = self.connect()
            connector.offer(gave.append)
            self.assertFalse(any(row["thread_id"] == "issue:19" for row in gave))
            self.api.page_error = False
            self.api.member_error = True
            monotonic.return_value = 401  # Expire the membership cached by the unrelated MR offer.
            connector.poll(gave.append)
            self.assertFalse(any(row["thread_id"] == "issue:19" for row in gave))
            self.api.member_error = False
            monotonic.return_value = 413
            connector.poll(gave.append)
            self.assertEqual([row["facts"]["kind"] for row in gave if row["thread_id"] == "issue:19"],
                             ["opened", "comment", "thread_closed"])

    def test_forbidden_optional_note_does_not_hold_starter(self):
        self.api.notes["19"] = [dict(id=77, author=self.api.issues[0]["author"],
                                     created_at="2026-12-10T12:00:05Z", body="@niwa.bot fix #note_11")]
        self.api.reference_error = 403
        connector = self.connect()
        self.now += 30
        rows = []
        connector.poll(rows.append)
        [facts] = [row["facts"] for row in rows if row["event_id"] == "issue:19:note:77"]
        self.assertTrue(facts["mentions_agent"])
        self.assertNotIn("referenced_comment_body", facts)

    def test_only_thread_resource_410_means_gone(self):
        connector = self.connect()
        send = dict(type="send", thread_id="issue:19", send_id="list", text="Reply")
        self.api.notes_error = 410
        self.assertEqual(connector.result(send)["state"], "not_sent")
        self.api.notes_error = None
        self.api.reject = 410
        self.assertIn(connector.result(dict(send, send_id="post"))["state"], ("not_sent", "unknown"))
        self.assertEqual(connector.result(dict(send, send_id="thread", thread_id="issue:22"))["state"], "gone")

    def test_fill_batch_past_one_blocked_thread(self):
        author = self.api.merge_requests[0]["author"]
        self.api.notes["19"] = [dict(id=i, author=author, created_at="2026-12-10T12:00:01Z", body="@niwa.bot")
                                for i in range(1, 101)]
        self.api.notes["2"] = [dict(id=101, author=self.api.issues[0]["author"],
                                   created_at="2026-12-10T12:00:02Z", body="@niwa.bot unrelated")]
        self.api.member_error = True
        connector = self.connect()
        self.now += 30
        rows = []
        connector.poll(rows.append)
        self.assertIn("issue:2:note:101", [row["event_id"] for row in rows if row["facts"]["mentions_agent"]])
        self.assertFalse(any(row["event_id"].startswith("issue:19:note:") for row in rows))

    def test_mentions_come_from_rendered_user_links(self):
        author = self.api.issues[0]["author"]
        agent = mention_link("worker")
        self.api.markdown = {
            "## Example\n    @worker": "<h2>Example</h2><pre><code>@worker</code></pre>",
            "-     @worker example": "<ul><li><pre><code>@worker example</code></pre></li></ul>",
            "Earlier text\n    @worker": f"<p>Earlier text\n{agent}</p>",
            "- @worker example": f"<ul><li>{agent} example</li></ul>",
            "> @worker": f"<blockquote><p>{agent}</p></blockquote>",
            "`@worker`": "<code>@worker</code>",
            "```\n@worker\n```": "<pre><code>@worker</code></pre>",
            "x!@worker.example a@worker": "<p>x!@worker.example a@worker</p>",
            "@worker plain link": f'<a href="{HOST}/worker">@worker</a>',
            "@worker group link": f'<a href="{HOST}/worker" class="gfm-project_member" data-group="1">@worker</a>',
        }
        bodies = [*self.api.markdown, "A follow-up without a mention"]
        self.api.notes["19"] = [dict(id=i, author=author, created_at="2026-12-10T12:00:03Z", body=body)
                                for i, body in enumerate(bodies, 1)]
        connector = self.connect(login="worker")
        self.now += 30
        rows = []
        connector.poll(rows.append)
        self.assertEqual([row["event_id"] for row in rows if row["thread_id"] == "issue:19"
                          and row["facts"]["mentions_agent"]], ["issue:19:note:3", "issue:19:note:4"])
        self.assertEqual([payload["text"] for path, _, payload, _ in self.api.calls if path == "/markdown"],
                         list(self.api.markdown))

    def test_transient_renderer_failure_holds_event_permanent_failure_does_not(self):
        author = self.api.issues[0]["author"]
        self.api.notes["19"] = [dict(id=i, author=author, created_at="2026-12-10T12:00:03Z", body=body)
                                for i, body in enumerate(("@worker verify", "same-second follow-up"), 1)]
        self.api.markdown_errors["@worker verify"] = 429
        connector = self.connect(login="worker")
        self.now += 30
        rows = []
        with patch("time.monotonic", return_value=100) as monotonic:
            connector.poll(rows.append)
            self.assertFalse(any(row["event_id"].startswith("issue:19:note:") for row in rows))
            self.assertEqual(connector.state.data["cursor"], self.now)
            self.api.markdown_errors["@worker verify"] = 403
            monotonic.return_value = 111
            connector.offer(rows.append)
            self.assertFalse(any(row["event_id"].startswith("issue:19:note:") for row in rows))
            monotonic.return_value = 112
            connector.offer(rows.append)
            notes = [(row["event_id"], row["facts"]["mentions_agent"]) for row in rows
                     if row["event_id"].startswith("issue:19:note:")]
            self.assertEqual(notes, [("issue:19:note:1", False), ("issue:19:note:2", False)])

    def test_fetch_current_issue_and_merge_request_bodies_after_ack_and_restart(self):
        connector = self.connect()
        self.now += 30
        rows = []
        connector.poll(rows.append)
        for row in rows:
            connector.ack(row["event_id"])
        self.assertEqual(connector.state.data["pending"], {})
        connector.state.lock.close()
        connector = self.connect()
        before = connector.state.file.read_bytes()
        self.api.issues[0]["description"] = "Current issue body"
        self.api.merge_requests[0]["description"] = ""
        self.api.notes["2"][0] = dict(self.api.notes["2"][0], body="Current issue note",
                                     project_id=40, noteable_iid=2, noteable_type="Issue")
        self.api.notes["9"][0] = dict(self.api.notes["9"][0], body="Current MR note",
                                     project_id=40, noteable_iid=9, noteable_type="MergeRequest")
        expected = ["Current issue body", "Current issue note", "", "Current MR note"]
        with patch.object(connector.state, "save", side_effect=AssertionError("Fetch wrote state")):
            for row, body in zip(rows, expected):
                result = fetch_result(connector.provider, dict(request_id="lookup", event_id=row["event_id"]))
                self.assertEqual(result, dict(type="fetch_result", request_id="lookup", event_id=row["event_id"],
                                              body=body))
        self.assertEqual(connector.state.file.read_bytes(), before)

    def test_renderer_quota_drains_backlog_without_blocking_other_threads_or_endpoints(self):
        author = self.api.issues[0]["author"]
        member = self.api.merge_requests[0]["author"]
        self.api.notes["19"] = [dict(id=i, author=author, body=f"@worker candidate {i}",
                                     created_at="2026-12-10T12:00:01Z") for i in range(301, 0, -1)]
        self.api.notes["9"] = [dict(id=401, author=member, body="@worker unrelated",
                                    created_at="2026-12-10T12:00:05Z")]
        self.api.notes["2"] = []
        connector = self.connect(login="worker")
        delivered = []

        def poll():
            rows = []
            self.now += 30
            connector.poll(rows.append)
            for row in rows:
                delivered.append(row)
                connector.ack(row["event_id"])

        with patch("time.monotonic", return_value=100) as monotonic:
            self.api.markdown_quota = 99  # One request was already used in this window of 100.
            poll()
            unrelated = [row for row in delivered if row["event_id"] == "mr:9:note:401"]
            self.assertEqual(len(unrelated), 1)
            self.assertTrue(unrelated[0]["facts"]["mentions_agent"])
            self.assertTrue(unrelated[0]["facts"]["author_allowed"])
            self.assertEqual(connector.provider.http.retry_at["markdown"], 112)

            # A new note without a mention still needs a notes read and a member check during backoff.
            self.api.notes["2"] = [dict(id=402, author=member, body="A plain follow-up",
                                        created_at="2026-12-10T12:00:06Z")]
            monotonic.return_value = 101
            renders = sum(path == "/markdown" for path, *_ in self.api.calls)
            poll()
            self.assertEqual(sum(path == "/markdown" for path, *_ in self.api.calls), renders)
            [ordinary] = [row["facts"] for row in delivered if row["event_id"] == "issue:2:note:402"]
            self.assertTrue(ordinary["author_allowed"])
            self.assertFalse(ordinary["mentions_agent"])

            for window in range(1, 4):
                monotonic.return_value = 100 + 12 * window
                self.api.markdown_quota = 100
                poll()
            busy = [row["event_id"] for row in delivered if row["thread_id"] == "issue:19" and
                    row["facts"]["kind"] == "comment"]
            self.assertEqual(busy, [f"issue:19:note:{i}" for i in range(1, 302)])
            self.assertEqual(connector.state.data["pending"], {})

    def test_renderer_budget_does_not_rerender_unacknowledged_notes(self):
        author = self.api.issues[0]["author"]
        self.api.notes["19"] = [dict(id=i, author=author, body=f"@worker candidate {i}",
                                     created_at="2026-12-10T12:00:03Z") for i in range(1, 302)]
        connector = self.connect(login="worker")
        self.now += 30
        rows = []
        for expected in (100, 200, 300, 301):
            connector.poll(rows.append)
            self.assertEqual(sum(path == "/markdown" for path, *_ in self.api.calls), expected)
        offered = {row["event_id"] for row in rows if row["thread_id"] == "issue:19"}
        self.assertTrue({f"issue:19:note:{i}" for i in range(1, 302)} <= offered)

    def test_membership_budget_rotates_distinct_authors_and_caches_nonmembers_until_ttl(self):
        issue = dict(self.api.issues[0], created_at="2024-12-10T12:00:02Z")
        self.api.issues = [dict(issue, iid=i) for i in (19, 20, 21)]
        self.api.notes = {str(i): [dict(id=author, author=dict(id=author, username=f"nonmember-{author}"),
                                       body="@niwa.bot candidate", created_at="2026-12-10T12:00:03Z")
                                   for author in range(start, start + 100)]
                          for i, start in ((19, 1000), (20, 1100), (21, 1200))}
        self.api.notes["19"].insert(0, dict(id=999, author=issue["author"], body="@niwa.bot allowed",
                                           created_at="2026-12-10T12:00:02Z"))
        self.api.notes["19"].sort(key=lambda row: row["created_at"], reverse=True)
        connector = self.connect(merge_requests=False)
        self.now += 60
        rows = []

        def poll():
            self.api.calls.clear()
            connector.poll(rows.append)
            return [int(path.rsplit("/", 1)[1]) for path, *_ in self.api.calls if "/members/all/" in path]

        with patch("time.monotonic", return_value=100) as monotonic:
            for start in range(1000, 1300, 100):
                self.assertEqual(poll(), list(range(start, start + 100)))
                monotonic.return_value += 60
            self.assertEqual(poll(), [])
            self.assertEqual({row["event_id"] for row in rows if row["facts"]["author_allowed"]},
                             {"issue:19:note:999"})
            self.assertEqual(len({row["event_id"] for row in rows}), 301)
            monotonic.return_value = 400
            self.assertEqual(poll(), list(range(1000, 1100)))

    def test_inconclusive_membership_checks_cannot_starve_an_untried_author(self):
        issue = dict(self.api.issues[0], created_at="2024-12-10T12:00:02Z")
        authors = (30, 31, 33)
        self.api.issues = [dict(issue, iid=i) for i in authors]
        self.api.notes = {str(i): [dict(id=i, author=dict(id=i, username=f"author-{i}"),
                                       body="@niwa.bot candidate", created_at="2026-12-10T12:00:03Z")]
                          for i in authors}
        self.api.member_errors = {30: 403, 31: 403}
        connector = self.connect(merge_requests=False)
        self.now += 60
        rows = []
        with patch("main.OFFER_LIMIT", 2), patch("time.monotonic", return_value=100) as monotonic:
            connector.poll(rows.append)
            self.assertFalse(rows)
            monotonic.return_value = 160
            connector.poll(rows.append)
        [healthy] = rows
        self.assertEqual(healthy["event_id"], "issue:33:note:33")
        self.assertTrue(healthy["facts"]["author_allowed"] and healthy["facts"]["mentions_agent"])
        self.assertEqual([int(path.rsplit("/", 1)[1]) for path, *_ in self.api.calls if "/members/all/" in path],
                         [30, 31, 33, 30])

    def test_never_attempted_render_gets_budget_before_due_retries(self):
        issue = dict(self.api.issues[0], created_at="2024-12-10T12:00:02Z")
        self.api.issues = [dict(issue, iid=i, web_url=f"{HOST}/acme/widget/-/issues/{i}")
                           for i in range(1, 102)]
        texts = [f"@worker candidate {i}" for i in range(1, 102)]
        self.api.notes = {str(i): [dict(id=i, author=issue["author"], body=text,
                                       created_at="2026-12-10T12:00:03Z")]
                          for i, text in enumerate(texts, 1)}
        follow_up = "@worker later on the first issue"
        self.api.notes["1"].insert(0, dict(id=102, author=issue["author"], body=follow_up,
                                          created_at="2026-12-10T12:00:04Z"))
        self.api.markdown_errors = dict.fromkeys(texts[:-1], 502)
        connector = self.connect(login="worker", merge_requests=False, poll_seconds=60)
        self.now += 60
        rows = []

        def poll():
            self.api.calls.clear()
            connector.poll(rows.append)
            return [payload["text"] for path, _, payload, _ in self.api.calls if path == "/markdown"]

        with patch("time.monotonic", return_value=100) as monotonic:
            self.assertEqual(poll(), texts[:100])
            self.assertFalse(rows)
            monotonic.return_value = 220  # All previous failures are due again.
            self.assertEqual(poll(), texts[-1:] + texts[:99])
            [healthy] = rows
            self.assertEqual(healthy["event_id"], "issue:101:note:101")
            self.assertTrue(healthy["facts"]["mentions_agent"])
            connector.ack(healthy["event_id"])
            monotonic.return_value = 280
            self.assertEqual(poll(), texts[99:100])
            monotonic.return_value = 400
            self.assertEqual(poll(), [])
            monotonic.return_value = 460
            self.assertEqual(poll(), texts[:99])

    def test_render_and_membership_retries_get_slots_under_fresh_load(self):
        self.check_retry_slots(502, 403, 220)

    def test_rate_limited_render_and_membership_retries_get_slots(self):
        self.check_retry_slots(429, 429, 112)

    def test_unavailable_render_and_membership_retries_get_slots(self):
        self.check_retry_slots(503, 503, 112)

    def test_timed_out_render_and_membership_retries_get_slots(self):
        self.check_retry_slots(TimeoutError(), TimeoutError(), 220)

    def check_retry_slots(self, render_error, member_error, deadline):
        issue = dict(self.api.issues[0], created_at="2024-12-10T12:00:02Z")
        self.api.issues = [dict(issue, iid=i) for i in range(19, 25)]

        def note(i, author, body):
            self.api.notes[str(i)] = [dict(id=i, author=dict(id=author, username=f"author-{author}"), body=body,
                                          created_at="2026-12-10T12:00:03Z")]

        note(19, 11, "@worker retry")
        note(20, 33, "Retry membership")
        self.api.notes["20"][0]["created_at"] = "2026-12-10T12:00:02Z"
        self.api.markdown_errors["@worker retry"] = render_error
        self.api.member_errors[33] = member_error
        connector = self.connect(login="worker", merge_requests=False, poll_seconds=60)
        self.now += 60
        with (patch("wire.OFFER_LIMIT", 2), patch("main.OFFER_LIMIT", 2),
              patch("time.monotonic", return_value=100) as monotonic):
            rows = []
            connector.poll(rows.append)
            self.assertFalse(rows)
            self.api.markdown_errors.clear()
            self.api.member_errors.clear()
            note(21, 11, "@worker fresh 1")
            note(22, 11, "@worker fresh 2")
            note(23, 40, "Fresh membership 1")
            note(24, 41, "Fresh membership 2")
            self.api.calls.clear()
            monotonic.return_value = deadline
            connector.poll(rows.append)
        renders = [payload["text"] for path, _, payload, _ in self.api.calls if path == "/markdown"]
        members = [int(path.rsplit("/", 1)[1]) for path, *_ in self.api.calls if "/members/all/" in path]
        with self.subTest(budget="render"):
            self.assertCountEqual(renders, ["@worker fresh 1", "@worker retry"])
        with self.subTest(budget="membership"):
            self.assertCountEqual(members, [40, 33])
        self.assertEqual([row["event_id"] for row in rows], ["issue:20:note:20", "issue:19:note:19"])

    def test_denied_author_does_not_render_or_hold_later_starter(self):
        author = self.api.issues[0]["author"]
        blocked = dict(id=22, username="bob")
        self.api.notes["19"] = [
            dict(id=1, author=blocked, body="@worker denied", created_at="2026-12-10T12:00:03Z"),
            dict(id=2, author=author, body="@worker allowed", created_at="2026-12-10T12:00:04Z"),
        ]
        self.api.markdown_errors["@worker denied"] = 502
        connector = self.connect(login="worker")
        self.now += 30
        rows = []
        connector.poll(rows.append)
        notes = [row["facts"] for row in rows if row["event_id"].startswith("issue:19:note:")]
        self.assertEqual([(row["author_allowed"], row["mentions_agent"]) for row in notes],
                         [(False, False), (True, True)])
        self.assertEqual([payload["text"] for path, _, payload, _ in self.api.calls if path == "/markdown"],
                         ["@worker allowed"])

    def test_mentions_match_verified_identity_not_the_author_written_label(self):
        author = self.api.issues[0]["author"]
        texts = ("@alias", "[@alias](@casey)", f"[@alias]({HOST}/global-user)")
        self.api.notes["19"] = [dict(id=i, author=author, body=body, created_at="2026-12-10T12:00:03Z")
                                for i, body in enumerate(texts, 1)]
        self.api.markdown.update({texts[0]: mention_link("global-user", 111).replace("@global-user", "@alias"),
                                  texts[1]: mention_link("casey", 33).replace("@casey", "@alias"),
                                  texts[2]: f'<a href="{HOST}/global-user">@alias</a>'})
        connector = self.connect(mention="alias")
        self.now += 30
        rows = []
        connector.poll(rows.append)
        decisions = {row["event_id"]: row["facts"]["mentions_agent"] for row in rows}
        self.assertEqual([decisions[f"issue:19:note:{i}"] for i in range(1, 4)], [True, False, False])

    def test_requires_positive_integer_authenticated_account_id(self):
        for invalid in (None, 0, -1, True, "80"):
            with self.subTest(invalid=invalid):
                self.api.user = dict(FIXTURE["user"], username="worker", id=invalid)
                with self.assertRaisesRegex(ValueError, "GitLab /user did not return a valid account ID"):
                    self.connect()

    def test_reassigned_alias_invalidates_cached_mention_decisions(self):
        author = self.api.issues[0]["author"]
        before, after = "@alias original account", "@alias new account"
        self.api.notes["19"] = [dict(id=700, author=author, body=before, created_at="2026-12-10T12:00:02Z")]
        old_link = mention_link("old-user", 80)
        new_link = mention_link("new-user", 43)
        self.api.markdown.update({"@alias": old_link, before: old_link, after: new_link})
        connector = self.connect(mention="alias")
        self.now += 60

        def poll():
            rows = []
            self.api.calls.clear()
            connector.poll(rows.append)
            decisions = {row["event_id"]: row["facts"]["mentions_agent"] for row in rows
                         if row["facts"]["kind"] == "comment" and row["thread_id"] == "issue:19"}
            renders = [payload["text"] for path, _, payload, _ in self.api.calls if path == "/markdown"]
            return decisions, renders

        with patch("time.monotonic", return_value=100) as monotonic:
            self.assertEqual(poll(), ({"issue:19:note:700": True}, ["@alias", before]))
            self.api.markdown["@alias"] = new_link
            monotonic.return_value = 399
            self.assertEqual(poll(), ({"issue:19:note:700": True}, []))
            self.api.notes["19"].insert(0, dict(id=701, author=author, body=after, created_at="2026-12-10T12:00:03Z"))
            monotonic.return_value = 400
            self.assertEqual(poll(), ({"issue:19:note:700": False, "issue:19:note:701": True}, ["@alias", after, before]))

    def test_default_mention_uses_only_authenticated_account_id(self):
        author = self.api.issues[0]["author"]
        body = "@worker candidate"
        self.api.notes["19"] = [dict(id=700, author=author, body=body, created_at="2026-12-10T12:00:03Z")]
        self.api.markdown.update({"@worker": mention_link("other-user", 43), body: mention_link("other-user", 43)})
        connector = self.connect(login="worker")
        self.now += 60
        rows = []
        connector.poll(rows.append)
        self.assertFalse(next(row["facts"]["mentions_agent"] for row in rows if row["event_id"] == "issue:19:note:700"))
        self.assertEqual([payload["text"] for path, _, payload, _ in self.api.calls if path == "/markdown"], [body])

    def test_alias_decisions_expiring_before_delivery_are_retried(self):
        issue = dict(self.api.issues[0], created_at="2024-12-10T12:00:02Z")
        self.api.issues = [dict(issue, iid=i) for i in (19, 20)]

        def note(i, body):
            return dict(id=i, author=issue["author"], body=body, created_at=f"2026-12-10T12:00:0{i}Z")

        old, fresh = "@alias already rendered", "@alias render this poll"
        old_link = mention_link("old-user", 80)
        self.api.markdown.update({"@alias": old_link, old: old_link, fresh: old_link})
        self.api.notes = {"19": [note(1, old)], "20": []}
        connector = self.connect(mention="alias", merge_requests=False)
        self.now += 60
        with patch("time.monotonic", return_value=100) as monotonic:
            rows = []
            connector.poll(rows.append)
            self.assertTrue(rows[0]["facts"]["mentions_agent"])
            self.api.notes["19"][:0] = [note(3, "Same-thread follow-up"), note(2, fresh)]
            self.api.notes["20"] = [note(4, "Independent note")]

            def reference(event):
                if event["event_id"] == "issue:19:note:2":
                    monotonic.return_value = 400
                    self.api.markdown["@alias"] = mention_link("new-user", 43)
                return {}

            monotonic.return_value = 399
            rows.clear()
            self.api.calls.clear()
            with patch.object(connector.provider, "reference", side_effect=reference):
                connector.poll(rows.append)
            self.assertEqual([payload["text"] for path, _, payload, _ in self.api.calls if path == "/markdown"], [fresh])
            self.assertEqual([row["event_id"] for row in rows], ["issue:20:note:4"])

            rows.clear()
            self.api.calls.clear()
            connector.poll(rows.append)
            notes = {row["event_id"]: row["facts"]["mentions_agent"] for row in rows}
            self.assertEqual(notes, {"issue:19:note:1": False, "issue:19:note:2": False,
                                     "issue:19:note:3": False, "issue:20:note:4": False})
            renders = [payload["text"] for path, _, payload, _ in self.api.calls if path == "/markdown"]
            self.assertEqual(renders[0], "@alias")
            self.assertCountEqual(renders[1:], [old, fresh])

    def test_alias_resolution_backs_off_and_counts_against_render_budget(self):
        author = self.api.issues[0]["author"]
        body = "@alias candidate"
        self.api.notes["19"] = [dict(id=700, author=author, body=body, created_at="2026-12-10T12:00:03Z")]
        self.api.markdown_errors["@alias"] = 502
        connector = self.connect(mention="alias", poll_seconds=60)
        self.now += 60
        rows = []

        def poll():
            self.api.calls.clear()
            connector.poll(rows.append)
            return [payload["text"] for path, _, payload, _ in self.api.calls if path == "/markdown"]

        with patch("time.monotonic", return_value=100) as monotonic, patch("wire.OFFER_LIMIT", 1):
            self.assertEqual(poll(), ["@alias"])
            del self.api.markdown_errors["@alias"]
            monotonic.return_value = 160
            self.assertEqual(poll(), [])
            monotonic.return_value = 220
            self.assertEqual(poll(), ["@alias"])
            self.assertFalse(any(row["event_id"] == "issue:19:note:700" for row in rows))
            monotonic.return_value = 280
            self.assertEqual(poll(), [body])
            self.assertTrue(next(row["facts"]["mentions_agent"] for row in rows if row["event_id"] == "issue:19:note:700"))

    def test_alias_failure_and_backoff_do_not_hold_locally_decidable_threads(self):
        issue = dict(self.api.issues[0], created_at="2024-12-10T12:00:02Z")
        self.api.issues = [dict(issue, iid=i) for i in (19, 20, 21)]
        author = issue["author"]
        blocked = dict(id=22, username="bob")
        self.api.notes = {
            "19": [dict(id=2, author=author, body="Follow-up on A", created_at="2026-12-10T12:00:05Z"),
                   dict(id=1, author=author, body="@alias candidate", created_at="2026-12-10T12:00:01Z")],
            "20": [dict(id=4, author=author, body="Follow-up on B", created_at="2026-12-10T12:00:04Z"),
                   dict(id=3, author=blocked, body="@alias denied", created_at="2026-12-10T12:00:02Z")],
            "21": [dict(id=5, author=author, body="Ordinary note on C", created_at="2026-12-10T12:00:03Z")],
        }
        self.api.markdown_errors["@alias"] = 403
        connector = self.connect(mention="alias", merge_requests=False, poll_seconds=60)
        self.now += 60
        with patch("time.monotonic", return_value=100) as monotonic:
            for now, expected_renders in ((100, ["@alias"]), (160, []), (220, ["@alias"]), (280, [])):
                with self.subTest(now=now):
                    if now == 220:
                        del self.api.markdown_errors["@alias"]
                        self.api.markdown["@alias"] = "<p>@alias</p>"
                    monotonic.return_value = now
                    self.api.calls.clear()
                    rows = []
                    connector.poll(rows.append)
                    self.assertEqual([(row["event_id"], row["facts"]["author_allowed"], row["facts"]["mentions_agent"])
                                      for row in rows], [("issue:20:note:3", False, False),
                                                        ("issue:21:note:5", True, False),
                                                        ("issue:20:note:4", True, False)])
                    self.assertEqual([payload["text"] for path, _, payload, _ in self.api.calls if path == "/markdown"],
                                     expected_renders)
                    self.assertFalse(any("/members/all/" in path for path, *_ in self.api.calls))

    def test_renderer_403_is_not_cached_and_only_user_links_count(self):
        author = self.api.issues[0]["author"]
        texts = ("@alias via text", "@alias via data attribute", "@alias spoofed group")
        self.api.notes["19"] = [dict(id=i, author=author, body=body, created_at="2026-12-10T12:00:03Z")
                                for i, body in enumerate(texts, 1)]
        link = mention_link("global-user")
        self.api.markdown.update({texts[0]: link.replace("@global-user", "@alias"),
                                  texts[1]: link.replace('data-user="80"', 'data-user="80" data-username="alias"'),
                                  texts[2]: link.replace('data-user="80"', 'data-group="80" data-username="alias"')})
        self.api.markdown_errors[texts[0]] = 403
        connector = self.connect(mention="alias")
        self.now += 30
        rows = []
        connector.poll(rows.append)
        first = {row["event_id"]: row["facts"]["mentions_agent"] for row in rows}
        self.assertFalse(first["issue:19:note:1"])
        self.assertTrue(first["issue:19:note:2"])
        self.assertFalse(first["issue:19:note:3"])
        del self.api.markdown_errors[texts[0]]
        rows.clear()
        connector.poll(rows.append)
        self.assertTrue(next(row["facts"]["mentions_agent"] for row in rows if row["event_id"] == "issue:19:note:1"))
        self.assertEqual([payload["text"] for path, _, payload, _ in self.api.calls if path == "/markdown"],
                         ["@alias", *texts, texts[0]])

    def test_uncached_reoffer_does_not_spend_first_delivery_render_budget(self):
        author = self.api.issues[0]["author"]
        self.api.issues[0]["created_at"] = "2024-12-10T12:00:02Z"
        self.api.notes["2"] = []
        self.api.notes["19"] = [dict(id=i, author=author, body=f"@worker candidate {i}",
                                     created_at=f"2026-12-10T12:00:0{i + 2}Z") for i in (1, 2)]
        self.api.markdown_errors["@worker candidate 1"] = 403
        connector = self.connect(login="worker", merge_requests=False)
        self.now += 30
        rows = []
        with patch("wire.OFFER_LIMIT", 1):
            for _ in range(5):
                connector.poll(rows.append)
        renders = [payload["text"] for path, _, payload, _ in self.api.calls if path == "/markdown"]
        self.assertEqual(renders[:3], ["@worker candidate 1", "@worker candidate 2", "@worker candidate 1"])
        self.assertEqual([row["event_id"] for row in rows[:2]], ["issue:19:note:1", "issue:19:note:2"])

    def test_fetch_refuses_private_system_foreign_and_disabled_sources(self):
        connector = self.connect(merge_requests=False)
        self.api.notes["19"] = [dict(id=number, body="Do not disclose", **attributes)
                                for number, attributes in enumerate((dict(system=True), dict(internal=True),
                                    dict(project_id=41), dict(noteable_iid=2), dict(noteable_type="MergeRequest")), 1)]
        for event_id in ([f"issue:19:note:{number}" for number in range(1, 6)]
                         + ["mr:9:note:44", "issue:19:opened:wrong-timestamp", "issue:19:../../other-project"]):
            result = fetch_result(connector.provider, dict(request_id="lookup", event_id=event_id))
            self.assertNotIn("body", result)
            self.assertEqual(result["reason"], "Event body unavailable")
        self.api.reference_error = 403
        result = fetch_result(connector.provider, dict(request_id="lookup", event_id="issue:2:note:13"))
        self.assertNotIn("body", result)
        self.assertEqual(result["reason"], "Event not found or accessible")


def offline_opener(*_handlers):
    forge = Forge()
    forge.notes["19"] = [dict(id=600, body="🦊" * 8000, created_at="2026-12-10T12:00:00Z")]

    def open_request(request, timeout):
        uri = urlsplit(request.full_url)
        with Path(os.environ["FIXTURE_REQUESTS"]).open("a") as log:
            print(uri.path.removeprefix("/api/v4") + "?" + uri.query, file=log)
        return forge(request, timeout)

    return type("OfflineOpener", (), {"open": staticmethod(open_request)})()


class ProcessTest(unittest.TestCase):
    def setUp(self):
        package = Path(__file__).resolve().parents[1]
        state = tempfile.TemporaryDirectory()
        self.addCleanup(state.cleanup)
        self.directory = Path(state.name)
        self.requests = self.directory / "requests"
        (self.directory / "sitecustomize.py").write_text(
            "import urllib.request\nfrom test_gitlab import offline_opener\n"
            "urllib.request.build_opener = offline_opener\n")
        self.env = dict(os.environ, GITLAB_TOKEN="fixture", FIXTURE_REQUESTS=str(self.requests),
                        PYTHONPATH=os.pathsep.join(map(str, [self.directory, package / "tests"])))
        self.package = package

    def exchange(self, probe, *messages):
        state = self.directory / "state"
        if not probe:
            state.mkdir()
        config = dict(type="configure", probe=probe, values=dict(host=HOST, project="acme/widget"),
                      state_dir=str(state))
        process = subprocess.run([sys.executable, "-B", "connector/main.py"], cwd=self.package, env=self.env,
                                 input="".join(json.dumps(msg) + "\n" for msg in (config, *messages)),
                                 text=True, capture_output=True, timeout=5)
        self.assertEqual(process.returncode, 0, process.stderr)
        if probe:
            self.assertFalse(state.exists())
        return list(map(json.loads, process.stdout.splitlines()))

    def test_probe_does_not_open_state_or_read_events(self):
        ready, configured = self.exchange(True, dict(type="fetch", request_id="1", event_id="issue:19:note:600"))
        self.assertEqual(ready, {"type": "ready"})
        self.assertTrue(configured["ok"])
        self.assertIsNone(configured["can_read"])
        self.assertNotIn("can_fetch", configured)
        self.assertIn("not verified", configured["error"])
        self.assertEqual(self.requests.read_text().splitlines(), ["/user?", "/projects/acme%2Fwidget?"])

    def test_fetch_stdio_returns_bounded_body_or_reason(self):
        messages = [dict(type="fetch", request_id=str(number), event_id=f"issue:19:note:{number}")
                    for number in (600, 601)]
        _, configured, *frames = self.exchange(False, *messages)
        self.assertTrue(configured["can_fetch"])
        self.assertTrue(configured["can_review"])
        self.assertEqual(configured["inbox_views"], [
            dict(name="body", target="event_id", kinds=["opened", "comment"], surfaces=["issue", "mr"]),
            dict(name="review", target="thread_id", thread_prefix="mr:")])
        actual = [row for row in frames if row["type"] == "fetch_result"]
        self.assertEqual(actual, [dict(messages[0], type="fetch_result", body="🦊" * 4000),
                                  dict(messages[1], type="fetch_result", reason="Event not found or accessible")])
