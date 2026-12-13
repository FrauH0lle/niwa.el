from email.message import Message
from io import BytesIO
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "connector"))
from onboarding import Onboarding, main, revoke

PERMISSIONS = dict(contents="read", issues="read", pull_requests="read", metadata="read")


class Response(BytesIO):
    def __init__(self, value):
        super().__init__(json.dumps(value).encode())
        self.headers = Message()


class Forge:
    """Fake github.com and api.github.com; records who presented which credential."""

    def __init__(self):
        self.seen = []
        self.device = dict(error="authorization_pending")
        self.permissions = dict(PERMISSIONS)
        self.granted = dict(contents="read", metadata="read")
        self.full_name = "acme/widget"
        self.scope_id = 400
        self.suspended = None
        self.revoked = []

    def __call__(self, request, timeout):
        uri = urlsplit(request.full_url)
        auth = request.headers.get("Authorization", "")
        body = request.data.decode() if request.data else ""
        self.seen.append((request.full_url, auth, body))
        path = uri.path
        if uri.netloc == "github.com":
            return Response(dict(device_code="dev123", user_code="ABCD-1234", expires_in=900, interval=5)
                            if path == "/login/device/code" else self.device)
        if path == "/app":
            return Response(dict(slug="garden"))
        if path == "/user":
            assert auth == "Bearer usertoken"
            return Response(dict(id=11, login="tester"))
        if path == "/user/installations":
            return Response(dict(installations=[
                dict(id=42, app_slug="garden", account=dict(login="acme")),
                dict(id=43, app_slug="other", account=dict(login="evil"))]))
        if path == "/user/installations/42/repositories":
            return Response(dict(repositories=[
                dict(id=400, full_name="acme/widget", private=True),
                dict(id=401, full_name="acme/old", private=False, archived=True)]))
        assert auth.startswith("Bearer ") and auth != "Bearer usertoken"
        if path == "/installation/token":
            self.revoked.append(auth)
            return Response({})
        if path == "/app/installations/42":
            return Response(dict(id=42, app_slug="garden", suspended_at=self.suspended,
                                 permissions=self.permissions))
        if path == "/app/installations/42/access_tokens":
            assert json.loads(request.data)["repository_ids"] == [400]
            return Response(dict(token="scopedtoken", permissions=self.granted,
                                 repositories=[dict(id=self.scope_id, full_name=self.full_name, private=True)]))
        if path == "/users/garden%5Bbot%5D":
            assert auth == "Bearer scopedtoken"
            return Response(dict(type="Bot", login="garden[bot]", id=91))
        raise AssertionError(path)


class OnboardingTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.directory = Path(tempfile.mkdtemp())
        cls.key = cls.directory / "key.pem"
        subprocess.run(["openssl", "genrsa", "-out", cls.key, "2048"], check=True, capture_output=True)

    def setUp(self):
        self.forge = Forge()
        self.app = Onboarding("client", self.key, self.forge)
        self.binding = dict(installation_id=42, repository_id=400, full_name="acme/widget")

    def test_begin_uses_client_id_only(self):
        reply = self.app.begin()
        self.assertEqual(reply["install_url"], "https://github.com/apps/garden/installations/new")
        self.assertEqual(reply["verification_uri"], "https://github.com/login/device")
        self.assertEqual(parse_qs(self.forge.seen[-1][2]), dict(client_id=["client"]))
        with patch("onboarding.form_post", return_value=dict(error="device_flow_disabled")):
            with self.assertRaises(ValueError):
                self.app.begin()

    def test_poll_verifies_user_installation_and_repositories(self):
        self.assertEqual(self.app.poll("dev123"), dict(status="pending", interval=None))
        self.forge.device = dict(error="access_denied")
        self.assertEqual(self.app.poll("dev123"), dict(status="access_denied"))
        self.forge.device = dict(access_token="usertoken")
        result = self.app.poll("dev123")
        self.assertEqual(result["user"], dict(id=11, login="tester"))
        # Other Apps' installations and archived repositories are never offered.
        self.assertEqual(result["choices"], [dict(installation_id=42, account="acme", repository_id=400,
                                                  full_name="acme/widget", private=True)])
        self.assertNotIn("client_secret", " ".join(body for _, _, body in self.forge.seen))
        for url, auth, _ in self.forge.seen:
            if "/user" in url:
                self.assertEqual(auth, "Bearer usertoken")
        self.forge.device = dict(error="bad_verification_code")
        with self.assertRaises(ValueError):
            self.app.poll("dev123")

    def test_bind_reports_gaps_then_verified_identity(self):
        self.forge.permissions.pop("contents")
        gap = self.app.bind(42, 400)
        self.assertEqual(gap["gaps"], ["contents"])
        self.assertNotIn("repository", gap)
        self.forge.permissions["contents"] = "read"
        bound = self.app.bind(42, 400)
        self.assertEqual(bound["repository"], dict(id=400, full_name="acme/widget", private=True))
        self.assertEqual(bound["bot"], dict(login="garden[bot]", id=91))
        self.assertNotIn("scopedtoken", json.dumps(bound))
        self.forge.suspended = "2026-12-01T00:00:00Z"
        with self.assertRaises(ValueError):
            self.app.bind(42, 400)

    def test_mint_refuses_wrong_scope_rename_and_unknown_preset(self):
        self.assertEqual(self.app.mint(self.binding, "clone")[0], "scopedtoken")
        for bad in (dict(scope_id=401), dict(full_name="acme/renamed"),
                    dict(granted=dict(contents="write", metadata="read")),
                    dict(granted=dict(contents="read", issues="read", metadata="read"))):
            with self.subTest(bad=bad):
                forge = Forge()
                for key, value in bad.items():
                    setattr(forge, key, value)
                with self.assertRaises(ValueError):
                    Onboarding("client", self.key, forge).mint(self.binding, "clone")
        with self.assertRaises(KeyError):
            self.app.mint(self.binding, "admin")
        for broken in (dict(self.binding, repository_id=0), dict(self.binding, full_name="../x"), {}):
            with self.assertRaises(ValueError):
                self.app.mint(broken, "clone")
        self.forge.granted = dict(contents="write", pull_requests="write", metadata="read")
        self.assertEqual(self.app.mint(self.binding, "publish")[0], "scopedtoken")

    def test_every_minted_token_gets_a_revocation_attempt(self):
        """Best effort: each path after minting asks GitHub to revoke, whatever else happens."""
        token = ["Bearer scopedtoken"]
        self.app.bind(42, 400)
        self.assertEqual(self.forge.revoked, token)
        for bad in (dict(scope_id=401), dict(full_name="acme/renamed"), dict(granted=dict(contents="write"))):
            forge = Forge()
            for key, value in bad.items():
                setattr(forge, key, value)
            with self.assertRaises(ValueError):
                Onboarding("client", self.key, forge).mint(self.binding, "clone")
            self.assertEqual(forge.revoked, token, bad)
        app, _ = self.origin({"VERSION": "1\n"})
        before = len(self.forge.revoked)
        with patch.dict(os.environ, NIWA_GITHUB_HANDOFF_DIR=tempfile.mkdtemp()):
            Path(app.clone(self.binding)["bundle"]).unlink()
            app.git_base = "file:///nonexistent"
            with self.assertRaises(subprocess.SubprocessError):
                app.clone(self.binding)
        self.assertEqual(len(self.forge.revoked) - before, 2, "a successful and a failed clone")
        before = len(self.forge.revoked)
        with patch("onboarding.renew", side_effect=OSError("disk full")), self.assertRaises(OSError):
            self.app.renew(self.binding, "/nonexistent")
        self.assertEqual(len(self.forge.revoked) - before, 1)
        # A revocation that fails never hides the real outcome.
        self.app.opener = lambda request, timeout: (_ for _ in ()).throw(OSError("offline"))
        revoke("t", self.app.opener)

    def origin(self, files):
        remote = Path(tempfile.mkdtemp())
        work = Path(tempfile.mkdtemp())
        (remote / "acme").mkdir()
        run = lambda *args, cwd=None: subprocess.run(
            ["git", "-c", "user.name=t", "-c", "user.email=t@example.com", *args], cwd=cwd, check=True,
            capture_output=True, text=True).stdout.strip()
        run("init", "-q", "-b", "main", str(work))
        for name, text in files.items():
            (work / name).parent.mkdir(exist_ok=True)
            (work / name).write_text(text)
        run("add", "-A", cwd=work)
        run("commit", "-q", "-m", "one", cwd=work)
        run("clone", "-q", "--bare", str(work), str(remote / "acme" / "widget.git"))
        return Onboarding("client", self.key, self.forge, git_base=f"file://{remote}"), run

    def test_clone_leaves_a_token_free_bundle_for_the_owner(self):
        app, run = self.origin({"VERSION": "1\n", "src/a.py": "x\n"})
        handoff = Path(tempfile.mkdtemp())
        real, calls = subprocess.run, []

        def spy(args, **kwargs):
            calls.append((args, kwargs.get("env", {})))
            return real(args, **kwargs)

        with patch("onboarding.subprocess.run", spy), patch.dict(os.environ, NIWA_GITHUB_HANDOFF_DIR=str(handoff)):
            result = app.clone(self.binding)
        bundle = Path(result["bundle"])
        self.assertEqual(os.listdir(handoff), [bundle.name], "only the bundle is left in the handoff directory")
        self.assertEqual(bundle.stat().st_mode & 0o777, 0o644)
        self.assertEqual(result["branch"], "main")
        self.assertNotIn("scopedtoken", json.dumps([call[0] for call in calls]))
        self.assertIn("http.extraheader", [call for call in calls if call[0][0] == "git"][0][1].values())
        self.assertNotIn(b"scopedtoken", bundle.read_bytes())
        checkout = Path(tempfile.mkdtemp()) / "repo"
        run("clone", "-q", str(bundle), str(checkout))
        self.assertEqual(run("rev-parse", "HEAD", cwd=checkout), result["head"])
        self.assertEqual((checkout / "src" / "a.py").read_text(), "x\n")
        self.assertNotIn("scopedtoken", (checkout / ".git" / "config").read_text())

    def test_clone_without_a_handoff_directory_uses_the_temp_directory_and_leaves_nothing_on_failure(self):
        app, _ = self.origin({"VERSION": "1\n"})
        with patch.dict(os.environ):
            os.environ.pop("NIWA_GITHUB_HANDOFF_DIR", None)
            bundle = Path(app.clone(self.binding)["bundle"])
            self.addCleanup(bundle.unlink)
            self.assertEqual(bundle.parent, Path(tempfile.gettempdir()))
            before = set(os.listdir(tempfile.gettempdir()))
            app.git_base = "file:///nonexistent"
            with self.assertRaises(subprocess.SubprocessError):
                app.clone(self.binding)
            self.assertEqual(set(os.listdir(tempfile.gettempdir())) - before, set())

    def test_cli_replies_never_contain_tokens(self):
        environ = dict(NIWA_GITHUB_APP_CLIENT_ID="client", NIWA_GITHUB_APP_KEY=str(self.key))
        with patch("onboarding.Onboarding", lambda *args: self.app):
            reply = main(dict(op="bind", installation_id=42, repository_id=400), environ)
            self.assertNotIn("scopedtoken", json.dumps(reply))
            with self.assertRaises(ValueError):
                main(dict(op="mint"), environ)


if __name__ == "__main__":
    unittest.main()
