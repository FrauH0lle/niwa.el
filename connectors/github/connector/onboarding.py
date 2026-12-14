"""Host-only GitHub App onboarding: verify, bind, clone. Run a trusted copy outside the agent.

Reads one JSON request on stdin and writes one JSON reply on stdout. NIWA_GITHUB_APP_CLIENT_ID and
NIWA_GITHUB_APP_KEY (a PEM path) come from the host environment, never from the request. No operation
prints a token or key: tokens live in this process and in one git child's environment.
"""

import base64
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from urllib.error import HTTPError
from urllib.parse import quote, urlencode
from urllib.request import Request, build_opener

from issue_token import assertion, renew
from main import API, HTTP, NEXT, NoRedirect, check_repo
from wire import FetchError, NETWORK_ERRORS

GITHUB = "https://github.com"
GRANT = "urn:ietf:params:oauth:grant-type:device_code"
SLUG = re.compile(r"[a-z0-9][a-z0-9-]*\Z")
# The only permission sets this helper ever mints. Write sets are for publish.py after an approval.
PRESETS = {"clone": dict(contents="read"), "publish": dict(contents="write", pull_requests="write"),
           "reply": dict(issues="write")}
NEEDED = ("contents", "issues", "pull_requests")
STOPPED = ("expired_token", "access_denied", "device_flow_disabled", "incorrect_device_code")


def positive(value):
    return type(value) is int and value > 0


def listing(http, path, key, pages=5):
    rows = []
    for _ in range(pages):
        data, links, _ = http.call(path)
        rows += data[key]
        link = NEXT.search(links)
        if not link:
            break
        path = link[1]
    return rows


def form_post(url, fields, opener=None):
    if not url.startswith(GITHUB + "/login/"):
        raise ValueError("Unexpected GitHub endpoint")
    request = Request(url, data=urlencode(fields).encode(),
                      headers={"Accept": "application/json", "User-Agent": "Niwa-GitHub-Onboarding"})
    try:
        with (opener or build_opener(NoRedirect()).open)(request, timeout=12) as response:
            return json.load(response)
    except HTTPError as err:
        with err:
            raise FetchError(err.code) from None


def check_binding(binding):
    if not (isinstance(binding, dict) and positive(binding.get("installation_id"))
            and positive(binding.get("repository_id"))):
        raise ValueError("Invalid GitHub binding")
    check_repo(binding.get("full_name"))


def revoke(token, opener=None):
    """Ask GitHub to revoke an installation TOKEN. Best effort: a failure is ignored."""
    request = Request(API + "/installation/token", method="DELETE", headers={
        "Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json",
        "User-Agent": "Niwa-GitHub-Onboarding"})
    try:
        with (opener or build_opener(NoRedirect()).open)(request, timeout=12):
            pass
    except (OSError, ValueError):
        pass  # shortcut: an unrevoked token still expires within the hour.


def git_env(token):
    """A git environment that reads no user config and carries the token only in its env."""
    basic = base64.b64encode(f"x-access-token:{token}".encode()).decode()
    return dict(PATH=os.environ.get("PATH", "/usr/bin:/bin"), HOME="/nonexistent", GIT_TERMINAL_PROMPT="0",
                GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_COUNT="1",
                GIT_CONFIG_KEY_0="http.extraheader", GIT_CONFIG_VALUE_0="Authorization: Basic " + basic)


def move_without_replacing(source, target):
    """Move one entry, failing with FileExistsError if TARGET exists, even when it appeared a moment ago.

    A directory is claimed with mkdir and then renamed over that empty directory only; a file or
    symlink is hard-linked, which refuses to replace, and then unlinked from the checkout."""
    if os.path.isdir(source) and not os.path.islink(source):
        os.mkdir(target)
        os.rename(source, target)
    else:
        os.link(source, target, follow_symlinks=False)
        os.unlink(source)


def adopt(checkout, destination):
    """Move a fresh checkout's entries into an existing directory that holds nothing but .niwa.

    The directory itself is never replaced, so its inode, mounts and open handles survive. Nothing
    existing is overwritten, even a file created while this runs: that entry stops the move and the
    entries already moved go back. `.git` goes last."""
    names = sorted(os.listdir(checkout), key=lambda name: name == ".git")
    if any(os.path.lexists(os.path.join(destination, name)) for name in names):
        raise ValueError("The repository has files that would replace existing ones")
    moved = []
    try:
        for name in names:
            move_without_replacing(os.path.join(checkout, name), os.path.join(destination, name))
            moved.append(name)
    except FileExistsError:
        for name in reversed(moved):
            os.rename(os.path.join(destination, name), os.path.join(checkout, name))
        raise ValueError("The repository has files that would replace existing ones") from None
    except OSError:
        for name in reversed(moved):
            os.rename(os.path.join(destination, name), os.path.join(checkout, name))
        raise
    with open(os.path.join(destination, ".git", "info", "exclude"), "a") as exclude:
        exclude.write("\n/.niwa/\n")


class Onboarding:
    def __init__(self, client_id, key, opener=None, git_base=GITHUB):
        self.client_id, self.key, self.opener, self.git_base = client_id, key, opener, git_base

    def app(self):
        return HTTP(assertion(self.client_id, self.key), self.opener)

    def begin(self):
        slug = self.app().call("/app")[0]["slug"]
        code = form_post(GITHUB + "/login/device/code", dict(client_id=self.client_id), self.opener)
        if code.get("error") or not isinstance(code.get("device_code"), str) or not SLUG.fullmatch(slug):
            raise ValueError("GitHub device flow is unavailable; enable it in the App settings")
        return dict(device_code=code["device_code"], user_code=code["user_code"],
                    verification_uri=GITHUB + "/login/device", expires_in=code["expires_in"],
                    interval=code["interval"], slug=slug, install_url=f"{GITHUB}/apps/{slug}/installations/new")

    def poll(self, device_code):
        """Return pending, a stop reason, or the verified user with the repositories they can reach."""
        reply = form_post(GITHUB + "/login/oauth/access_token", dict(
            client_id=self.client_id, device_code=device_code, grant_type=GRANT), self.opener)
        error = reply.get("error")
        if error in ("authorization_pending", "slow_down"):
            return dict(status="pending", interval=reply.get("interval"))
        if error in STOPPED:
            return dict(status=error)
        if error or not isinstance(reply.get("access_token"), str):
            raise ValueError("GitHub device authorization failed")
        slug = self.app().call("/app")[0]["slug"]
        user_http = HTTP(reply["access_token"], self.opener)  # Verification only; never stored.
        user, _, _ = user_http.call("/user")
        choices = []
        for installation in listing(user_http, "/user/installations?per_page=100", "installations"):
            if installation["app_slug"] != slug:
                continue
            path = f"/user/installations/{installation['id']}/repositories?per_page=100"
            choices += [dict(installation_id=installation["id"], account=installation["account"]["login"],
                             repository_id=row["id"], full_name=row["full_name"], private=row["private"])
                        for row in listing(user_http, path, "repositories")
                        if not (row.get("archived") or row.get("disabled"))]
        return dict(status="ok", user=dict(id=user["id"], login=user["login"]), choices=choices[:100])

    def token(self, installation_id, repository_id, preset):
        """Mint a one-repository token with exactly PRESET's permissions, or fail."""
        wanted = PRESETS[preset]
        grant, _, _ = self.app().call(f"/app/installations/{installation_id}/access_tokens",
                                      payload=dict(repository_ids=[repository_id], permissions=wanted))
        token = grant["token"]
        try:
            [repository] = grant["repositories"]
            granted = grant["permissions"].copy()
            if repository["id"] != repository_id or granted.pop("metadata", "read") != "read" or granted != wanted:
                raise ValueError("Unexpected GitHub App token scope")
        except BaseException:
            revoke(token, self.opener)  # Minted but unusable: do not leave it behind.
            raise
        return token, repository

    def bind(self, installation_id, repository_id):
        """Check the installation still covers the repository and report what the App may do."""
        installation, _, _ = self.app().call(f"/app/installations/{installation_id}")
        if installation["suspended_at"] or not SLUG.fullmatch(installation["app_slug"]):
            raise ValueError("GitHub App installation is suspended or invalid")
        permissions = installation["permissions"]
        gaps = [name for name in NEEDED if permissions.get(name) not in ("read", "write")]
        result = dict(installation_id=installation_id, permissions=permissions, gaps=gaps)
        if gaps:
            return result
        token, repository = self.token(installation_id, repository_id, "clone")
        login = installation["app_slug"] + "[bot]"
        try:
            bot, _, _ = HTTP(token, self.opener).call("/users/" + quote(login, safe=""))
        finally:
            revoke(token, self.opener)
        if bot["type"] != "Bot" or bot["login"].lower() != login:
            raise ValueError("Invalid GitHub App bot account")
        return dict(result, repository=dict(id=repository_id, full_name=repository["full_name"],
                                            private=repository["private"]), bot=dict(login=login, id=bot["id"]))

    def mint(self, binding, preset):
        """Return (token, repository) after proving BINDING is current. For host-side callers only."""
        check_binding(binding)
        token, repository = self.token(binding["installation_id"], binding["repository_id"], preset)
        if repository["full_name"].lower() != binding["full_name"].lower():
            revoke(token, self.opener)
            raise ValueError("Repository was renamed or transferred; connect it again")
        return token, repository

    def clone(self, binding, destination):
        """Clone into a new path, or into an existing directory holding nothing but .niwa."""
        destination = Path(destination)
        adopting = destination.is_dir() and set(os.listdir(destination)) <= {".niwa"}
        if (not destination.is_absolute() or not destination.parent.is_dir()
                or (destination.exists() and not adopting)):
            raise ValueError("Clone destination must be new or an empty workspace")
        token, repository = self.mint(binding, "clone")
        url = f"{self.git_base}/{repository['full_name']}.git"
        env = git_env(token)
        work = tempfile.mkdtemp(dir=destination.parent, prefix=".niwa-clone-")
        try:
            checkout = os.path.join(work, "repo")
            subprocess.run(["git", "clone", "--quiet", "--", url, checkout], env=env, check=True,
                           capture_output=True, timeout=600)
            head = subprocess.run(["git", "-C", checkout, "rev-parse", "HEAD"], env=env, check=True,
                                  capture_output=True, text=True, timeout=30).stdout.strip()
            if adopting:
                adopt(checkout, destination)
            else:
                os.rename(checkout, destination)
        finally:
            shutil.rmtree(work, ignore_errors=True)
            revoke(token, self.opener)
        return dict(path=str(destination), head=head)

    def renew(self, binding, directory):
        """Refresh the read-only issue feed token for the bound repository only."""
        token, _ = self.mint(binding, "clone")  # Proves the repository ID still names this repository.
        try:
            renew(self.client_id, self.key, binding["full_name"], directory)
        finally:
            revoke(token, self.opener)
        return {}


def main(request, environ=os.environ):
    app = Onboarding(environ["NIWA_GITHUB_APP_CLIENT_ID"], Path(environ["NIWA_GITHUB_APP_KEY"]))
    op = request.get("op")
    if op == "begin":
        return app.begin()
    if op == "poll":
        return app.poll(request["device_code"])
    if op == "bind":
        return app.bind(request["installation_id"], request["repository_id"])
    if op == "clone":
        return app.clone(request["binding"], request["destination"])
    if op == "renew":
        return app.renew(request["binding"], request["directory"])
    raise ValueError("Unknown operation")


if __name__ == "__main__":
    try:
        print(json.dumps(dict(ok=True, **main(json.load(sys.stdin)))))
    except FetchError as err:
        print(json.dumps(dict(ok=False, error=f"GitHub request failed: HTTP {err.status}")))
        sys.exit(1)
    except (OSError, KeyError, TypeError, ValueError, subprocess.SubprocessError) + NETWORK_ERRORS:
        print(json.dumps(dict(ok=False, error="GitHub onboarding failed; check the App settings, key and request")))
        sys.exit(1)
