from email.message import Message
from io import BytesIO
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from urllib.error import HTTPError
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "connector"))
from types import SimpleNamespace

from main import API, GitHub
from onboarding import Onboarding
from publish import publish, reply, revoke
from wire import Rejected

BINDING = dict(installation_id=42, repository_id=400, full_name="acme/widget")


def git(*args, cwd=None):
    return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", *args],
                          cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class Response(BytesIO):
    def __init__(self, value):
        super().__init__(json.dumps(value).encode())
        self.headers = Message()


class Forge:
    """Fake api.github.com over a real local bare repository."""

    def __init__(self, remote, first_number=1):
        self.remote, self.pulls, self.posts, self.revoked, self.draft = remote, [], [], [], True
        self.repo = f"{Path(remote).parent.name}/{Path(remote).stem}"
        self.first_number = first_number
        self.granted = dict(contents="write", pull_requests="write", metadata="read")
        self.minted, self.comments = [], []

    def tip(self, branch):
        done = subprocess.run(["git", "--git-dir", self.remote, "rev-parse", "--verify", "-q", "refs/heads/" + branch],
                              capture_output=True, text=True)
        return done.stdout.strip() or None

    def __call__(self, request, timeout):
        uri, method = urlsplit(request.full_url), request.get_method()
        path = uri.path
        if path == "/installation/token":
            self.revoked.append(request.headers["Authorization"])
            return Response({})
        if path == "/app/installations/42/access_tokens":
            self.minted.append(json.loads(request.data))
            return Response(dict(token="writetoken", permissions=self.granted,
                                 repositories=[dict(id=400, full_name=self.repo, private=True)]))
        prefix = f"/repos/{self.repo}"
        if path.startswith(prefix + "/git/ref/heads/"):
            tip = self.tip(path[len(prefix + "/git/ref/heads/"):])
            if tip is None:
                raise HTTPError(request.full_url, 404, "", Message(), BytesIO())
            return Response(dict(object=dict(sha=tip)))
        if path == prefix + "/pulls" and method == "GET":
            assert parse_qs(uri.query)["head"][0].startswith(self.repo.split('/')[0] + ":niwa/")
            return Response([dict(pull, head=dict(pull["head"], sha=self.tip(pull["head"]["ref"])))
                             for pull in self.pulls])
        if path == prefix + "/pulls" and method == "POST":
            payload = json.loads(request.data)
            self.posts.append(payload)
            number = len(self.pulls) + self.first_number
            pull = dict(number=number, state="open", draft=payload["draft"] and self.draft,
                        html_url=f"https://github.com/{self.repo}/pull/{number}",
                        body=payload["body"], head=dict(ref=payload["head"]), base=dict(ref=payload["base"]))
            self.pulls.append(pull)
            return Response(dict(pull, head=dict(pull["head"], sha=self.tip(payload["head"]))))
        if method == "POST" and path.startswith(prefix + "/issues/") and path.endswith("/comments"):
            self.comments.append((path, json.loads(request.data)["body"], request.headers["Authorization"]))
            return Response(dict(id=500 + len(self.comments), html_url=f"https://github.com{path[6:-9]}#c"))
        raise AssertionError((method, path))


class PublishTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.directory = Path(tempfile.mkdtemp())
        cls.key = cls.directory / "key.pem"
        subprocess.run(["openssl", "genrsa", "-out", cls.key, "2048"], check=True, capture_output=True)

    def setUp(self):
        root = Path(tempfile.mkdtemp())
        self.remote = root / "remote" / "acme" / "widget.git"
        self.work = root / "work"
        self.remote.parent.mkdir(parents=True)
        git("init", "-q", "-b", "main", str(self.work))
        (self.work / "VERSION").write_text("1\n")
        git("add", "VERSION", cwd=self.work)
        git("commit", "-q", "-m", "base", cwd=self.work)
        git("clone", "-q", "--bare", str(self.work), str(self.remote))
        self.base = git("rev-parse", "HEAD", cwd=self.work)
        git("checkout", "-q", "-b", "niwa/feature", cwd=self.work)
        self.forge = Forge(str(self.remote))
        self.app = Onboarding("client", self.key, self.forge)
        self.root = root
        self.base_url = f"file://{root / 'remote'}"

    def commit(self, text):
        (self.work / "VERSION").write_text(text)
        git("commit", "-q", "-am", text, cwd=self.work)
        return git("rev-parse", "HEAD", cwd=self.work)

    def message(self, parent, head, **extra):
        bundle = self.root / f"{head[:8]}.bundle"
        git("bundle", "create", str(bundle), f"{parent}..niwa/feature", cwd=self.work)
        digest = hashlib.sha256(bundle.read_bytes()).hexdigest()
        fields = dict(send_id="send-1", repository="acme/widget", base_branch="main", base_sha=self.base,
                      branch="niwa/feature", head_sha=head, tree_sha=git("rev-parse", head + "^{tree}", cwd=self.work),
                      expected_remote_head=None, expected_remote_id=None, title="Feature", body="Why", draft=True,
                      bundle_path=str(bundle), bundle_sha256=digest)
        return dict(fields, **extra)

    def run_publish(self, message):
        return publish(message, self.app, BINDING, git_base=self.base_url)

    def assertNothingWritten(self, result):
        self.assertEqual(result["state"], "not_sent", result)
        self.assertIsNone(self.forge.tip("niwa/feature"))
        self.assertEqual(self.forge.posts, [])

    def test_create_publishes_branch_and_draft_pr_then_replays_idempotently(self):
        head = self.commit("2\n")
        message = self.message(self.base, head)
        result = self.run_publish(message)
        self.assertEqual(result, dict(state="sent", remote_id="1", url="https://github.com/acme/widget/pull/1",
                                      head_sha=head, thread_id="pr:1"))
        self.assertEqual(self.forge.tip("niwa/feature"), head)
        self.assertEqual(self.forge.tip("main"), self.base)
        post = self.forge.posts[0]
        self.assertEqual((post["draft"], post["head"], post["base"]), (True, "niwa/feature", "main"))
        self.assertRegex(post["body"], r"^Why\n\n<!-- niwa-send:[0-9a-f]{64} -->$")
        self.assertEqual(self.forge.revoked, ["Bearer writetoken"])
        self.assertEqual(self.run_publish(message), result)
        self.assertEqual(len(self.forge.posts), 1)
        self.assertEqual(self.run_publish(dict(message, send_id="send-2"))["state"], "not_sent")

    def test_interrupted_create_completes_without_pushing_again(self):
        head = self.commit("2\n")
        git("push", "-q", str(self.remote), f"{head}:refs/heads/niwa/feature", cwd=self.work)
        result = self.run_publish(dict(self.message(self.base, head), bundle_path="/nonexistent"))
        self.assertEqual((result["state"], result["remote_id"]), ("sent", "1"))

    def test_update_fast_forwards_the_same_pull_request(self):
        first = self.commit("2\n")
        self.run_publish(self.message(self.base, first))
        second = self.commit("3\n")
        message = self.message(first, second, send_id="send-3", expected_remote_head=first, expected_remote_id="1")
        result = self.run_publish(message)
        self.assertEqual((result["state"], result["remote_id"], result["head_sha"]), ("sent", "1", second))
        self.assertEqual(self.forge.tip("niwa/feature"), second)
        self.assertEqual(len(self.forge.posts), 1)
        self.assertEqual(self.run_publish(message)["state"], "sent", "already at head is a replay")
        git("push", "-q", "--force", str(self.remote), f"{first}:refs/heads/niwa/feature", cwd=self.work)
        git("push", "-q", "--force", str(self.remote), f"{self.base}:refs/heads/niwa/feature", cwd=self.work)
        self.assertEqual(self.run_publish(message)["state"], "not_sent")
        self.assertEqual(self.forge.tip("niwa/feature"), self.base)

    def test_update_requires_the_original_open_draft_before_pushing(self):
        first = self.commit("2\n")
        self.assertEqual(self.run_publish(self.message(self.base, first))["remote_id"], "1")
        message = self.message(first, self.commit("3\n"), send_id="send-3",
                               expected_remote_head=first, expected_remote_id="1")
        pull = self.forge.pulls[0]
        for change in (dict(number=2), dict(state="closed"), dict(draft=False), dict(base=dict(ref="other"))):
            with self.subTest(change):
                self.forge.pulls = [dict(pull, **change)]
                self.assertEqual(self.run_publish(message)["state"], "not_sent")
                self.assertEqual(self.forge.tip("niwa/feature"), first)
        self.forge.pulls = [pull]
        self.assertEqual(self.run_publish(dict(message, expected_remote_id=None))["state"], "not_sent")
        self.assertEqual(self.forge.tip("niwa/feature"), first)

    def test_changed_draft_after_push_does_not_issue_a_receipt(self):
        first = self.commit("2\n")
        self.run_publish(self.message(self.base, first))
        second = self.commit("3\n")
        message = self.message(first, second, send_id="send-3", expected_remote_head=first, expected_remote_id="1")

        def changed(request, timeout):
            if self.forge.tip("niwa/feature") == second:
                self.forge.pulls[0]["state"] = "closed"
            return self.forge(request, timeout)

        self.app.opener = changed
        result = self.run_publish(message)
        self.assertEqual(self.forge.tip("niwa/feature"), second)
        self.assertEqual(result["state"], "unknown")
        self.assertNotIn("remote_id", result)
        self.assertEqual(self.run_publish(message)["state"], "unknown")
        self.assertEqual(len(self.forge.posts), 1)

    def test_replay_does_not_credit_an_unrelated_open_draft(self):
        message = self.message(self.base, self.commit("2\n"))
        self.run_publish(message)
        original = self.forge.pulls[0]
        self.forge.pulls = [dict(original, state="closed"), dict(original, number=2, body="Other draft")]
        self.assertEqual(self.run_publish(message)["state"], "unknown")
        self.assertEqual(len(self.forge.posts), 1)

    def test_refusals_write_nothing(self):
        head = self.commit("2\n")
        good = self.message(self.base, head)
        tampered = self.root / "tamper.bundle"
        tampered.write_bytes(Path(good["bundle_path"]).read_bytes() + b"x")
        for name, bad in dict(
                repository=dict(good, repository="evil/widget"), draft=dict(good, draft=False),
                branch=dict(good, branch="main"), outside=dict(good, branch="feature/x"),
                traversal=dict(good, branch="niwa/../main"), same=dict(good, base_branch="niwa/feature"),
                tree=dict(good, tree_sha=self.base), digest=dict(good, bundle_path=str(tampered)),
                head=dict(good, head_sha="a" * 40), base=dict(good, base_sha="b" * 40),
                relative=dict(good, bundle_path="x.bundle"), missing={}).items():
            with self.subTest(name):
                self.assertNothingWritten(self.run_publish(bad))
        self.forge.granted = dict(contents="read", metadata="read")
        self.assertNothingWritten(self.run_publish(good))

    def test_existing_foreign_branch_is_never_overwritten(self):
        other = self.commit("other\n")
        git("push", "-q", str(self.remote), f"{other}:refs/heads/niwa/feature", cwd=self.work)
        head = self.commit("2\n")
        result = self.run_publish(self.message(other, head))
        self.assertEqual(result["state"], "not_sent")
        self.assertEqual(self.forge.tip("niwa/feature"), other)
        self.assertEqual(self.forge.posts, [])

    def test_unconfirmed_pull_request_is_unknown_and_revoke_tolerates_errors(self):
        head = self.commit("2\n")
        self.forge.draft = False
        result = self.run_publish(self.message(self.base, head))
        self.assertEqual(result["state"], "unknown")
        revoke("t", lambda request, timeout: (_ for _ in ()).throw(OSError()))


    def test_publish_attempts_revocation_even_when_it_fails_unexpectedly(self):
        message = self.message(self.base, self.commit("2\n"))
        with unittest.mock.patch("publish.publish_with", side_effect=RuntimeError("boom")):
            with self.assertRaises(RuntimeError):
                self.run_publish(message)
        self.assertEqual(self.forge.revoked, ["Bearer writetoken"])

    def test_reply_posts_with_a_per_call_issues_token_and_revokes_it(self):
        self.forge.granted = dict(issues="write", metadata="read")
        destination = API + f"/repos/{self.forge.repo}/issues/7/comments"
        result = reply(dict(type="reply", destination=destination, body="Fixed."), self.app, BINDING)
        self.assertEqual(result, dict(state="sent", remote_id="501", url="https://github.com/acme/widget/issues/7#c"))
        self.assertEqual(self.forge.comments, [(f"/repos/{self.forge.repo}/issues/7/comments", "Fixed.",
                                                "Bearer writetoken")])
        self.assertEqual(self.forge.minted, [dict(repository_ids=[400], permissions=dict(issues="write"))])
        self.assertEqual(self.forge.revoked, ["Bearer writetoken"])

    def test_reply_refuses_anything_but_a_comment_on_the_bound_repository(self):
        self.forge.granted = dict(issues="write", metadata="read")
        for destination, body in ((API + "/repos/other/widget/issues/7/comments", "x"),
                                  (API + "/repos/acme/widget/pulls/7/comments", "x"),
                                  (API + "/repos/acme/widget/issues/7/comments/extra", "x"),
                                  (API + "/repos/acme/widget/issues/0/comments", "x"),
                                  (API + f"/repos/acme/widget/issues/7/comments", ""),
                                  ("http://api.github.com/repos/acme/widget/issues/7/comments", "x"),
                                  (None, "x")):
            with self.subTest(destination=destination, body=body):
                self.assertEqual(reply(dict(destination=destination, body=body), self.app, BINDING)["state"],
                                 "not_sent")
        self.assertEqual((self.forge.minted, self.forge.comments), ([], []))
        # A grant wider than Issues write is refused before anything is posted.
        self.forge.granted = dict(issues="write", contents="write", metadata="read")
        message = dict(destination=API + "/repos/acme/widget/issues/7/comments", body="x")
        self.assertEqual(reply(message, self.app, BINDING)["state"], "not_sent")
        self.assertEqual(self.forge.comments, [])

    def test_connector_sends_replies_through_the_publish_helper_when_its_own_token_is_read_only(self):
        seen = self.root / "helper-input"
        code = (f"import json,sys; m=json.load(sys.stdin); open({str(seen)!r}, 'w').write(json.dumps(m)); "
                "print(json.dumps(dict(state='sent', remote_id='9', url='https://github.com/acme/widget/issues/7#c')))")
        github = SimpleNamespace(publisher=[sys.executable, "-c", code], remote=GitHub.remote)
        github.publish = lambda message: GitHub.publish(github, message)
        self.assertEqual(GitHub.post(github, ("issue", "/repos/acme/widget/issues/7/comments"), "Hi"),
                         dict(remote_id="9", url="https://github.com/acme/widget/issues/7#c"))
        self.assertEqual(json.loads(seen.read_text()), dict(
            type="reply", destination=API + "/repos/acme/widget/issues/7/comments", body="Hi"))
        refused = "import json; print(json.dumps(dict(state='not_sent', error='No credential')))"
        github.publisher = [sys.executable, "-c", refused]
        with self.assertRaises(Rejected) as caught:
            GitHub.post(github, ("issue", "/repos/acme/widget/issues/7/comments"), "Hi")
        self.assertEqual((caught.exception.state, caught.exception.error), ("not_sent", "No credential"))
        # The publish helper never writes discussions, so a read-only App still refuses them.
        github = SimpleNamespace(app=True, writable=set(), publisher=["publish"], surfaces=dict(discussion=True),
                                 parse_thread=lambda thread: ("discussion", 3))
        with self.assertRaises(Rejected):
            GitHub.target(github, "discussion:3")

    def test_connector_forwards_to_the_publish_helper_and_never_invents_success(self):
        helper = lambda code: SimpleNamespace(publisher=[sys.executable, "-c", code])
        echo = "import json,sys; m=json.load(sys.stdin); print(json.dumps(dict(state='sent', remote_id=m['send_id'])))"
        self.assertEqual(GitHub.publish(helper(echo), dict(send_id="s")), dict(state="sent", remote_id="s"))
        for broken in ("print('not json')", "import sys; sys.exit(3)", "print('{\"state\": \"maybe\"}')"):
            self.assertEqual(GitHub.publish(helper(broken), {})["state"], "unknown", broken)
        self.assertEqual(GitHub.publish(SimpleNamespace(publisher=["/nonexistent/publish"]), {})["state"], "unknown")


if __name__ == "__main__":
    unittest.main()
