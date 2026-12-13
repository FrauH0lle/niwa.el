"""Host-only draft pull request publisher. Run a trusted copy as the signer account, never in the task shell.

Reads one `publish` message on stdin and prints the result fields for `publish_result`. NIWA_GITHUB_APP_CLIENT_ID,
NIWA_GITHUB_APP_KEY and NIWA_GITHUB_BINDING (the owner-verified binding.json) come from the host environment. The
destination is the verified binding, never the message. The write token lives in this process and one git
child's environment, is requested only when a message arrives, and is revoked afterwards.
"""

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import quote
from urllib.request import Request, build_opener

from main import API, HTTP, NoRedirect
from onboarding import GITHUB, Onboarding, git_env
from wire import FetchError, NETWORK_ERRORS, Rejected, marker

BRANCH = re.compile(r"niwa/[A-Za-z0-9][A-Za-z0-9._-]*(?:/[A-Za-z0-9][A-Za-z0-9._-]*)*\Z")
SHA = re.compile(r"[0-9a-f]{40}\Z")
MAX_BUNDLE = 100 * 1024 * 1024


class Refused(Exception):
    """Nothing was written; the message or the remote state does not allow publication."""


def read_binding(path):
    record = json.loads(Path(path).read_text())
    return dict(installation_id=record["installation_id"], repository_id=record["repository"]["id"],
                full_name=record["repository"]["full_name"])


def check(message, binding):
    """Return the message fields after refusing anything outside the verified destination."""
    keys = ("send_id", "repository", "base_branch", "base_sha", "branch", "head_sha", "tree_sha",
            "expected_remote_head", "expected_remote_id", "title", "body", "draft", "bundle_path", "bundle_sha256")
    if not all(key in message for key in keys):
        raise Refused("Incomplete publish request")
    m = {key: message[key] for key in keys}
    required = ("send_id", "repository", "base_branch", "branch", "title", "bundle_path", "bundle_sha256")
    if not all(isinstance(m[key], str) and m[key] for key in required) or not isinstance(m["body"], str):
        raise Refused("Invalid publish request")
    if m["repository"].lower() != binding["full_name"].lower():
        raise Refused("Not the repository bound to this workspace")
    if m["draft"] is not True:
        raise Refused("Only draft pull requests are published")
    if not BRANCH.fullmatch(m["branch"]) or m["branch"].endswith(".lock") or ".." in m["branch"]:
        raise Refused("Only niwa/ branches are published")
    if m["branch"] == m["base_branch"] or not re.fullmatch(r"[A-Za-z0-9._/-]{1,200}", m["base_branch"]):
        raise Refused("Invalid base branch")
    shas = [m["base_sha"], m["head_sha"], m["tree_sha"]] + ([m["expected_remote_head"]]
                                                             if m["expected_remote_head"] is not None else [])
    if not all(isinstance(sha, str) and SHA.fullmatch(sha) for sha in shas):
        raise Refused("Invalid commit ID")
    number = m["expected_remote_id"]
    if m["expected_remote_head"] is None:
        if number is not None:
            raise Refused("An update needs the previous head")
    elif not isinstance(number, str) or not re.fullmatch(r"[1-9][0-9]*", number):
        raise Refused("An update needs the original pull request number")
    if not (os.path.isabs(m["bundle_path"]) and re.fullmatch(r"[0-9a-f]{64}", m["bundle_sha256"])):
        raise Refused("Invalid bundle reference")
    return m


def git(args, env, cwd=None):
    return subprocess.run(["git", *args], cwd=cwd, env=env, check=True, capture_output=True, text=True,
                          timeout=900).stdout.strip()


def verify_and_push(m, repository, token, git_base):
    """Check the bundle against the remote in a scratch repository, then push only the one ref."""
    path = Path(m["bundle_path"])
    if not path.is_file() or path.stat().st_size > MAX_BUNDLE:
        raise Refused("Bundle is missing or too large")
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b""):
            digest.update(chunk)
    if digest.hexdigest() != m["bundle_sha256"]:
        raise Refused("Bundle does not match its approved digest")
    url = f"{git_base}/{repository['full_name']}.git"
    branch, expected, head = m["branch"], m["expected_remote_head"], m["head_sha"]
    env = git_env(token)
    work = tempfile.mkdtemp(prefix="niwa-publish-")
    try:
        scratch = os.path.join(work, "repo")
        git(["init", "--quiet", "--bare", scratch], env)
        try:
            git(["fetch", "--quiet", "--no-tags", url, f"+refs/heads/{m['base_branch']}:refs/niwa/base"], env, scratch)
            git(["merge-base", "--is-ancestor", m["base_sha"], "refs/niwa/base"], env, scratch)
        except subprocess.CalledProcessError:
            raise Refused("Base commit is not on the remote base branch") from None
        parent = m["base_sha"]
        if expected is not None:
            git(["fetch", "--quiet", "--no-tags", url, f"+refs/heads/{branch}:refs/niwa/remote"], env, scratch)
            if git(["rev-parse", "refs/niwa/remote"], env, scratch) != expected:
                raise Refused("Remote branch is not at the approved head")
            parent = expected
        try:
            git(["fetch", "--quiet", "--no-tags", str(path), f"refs/heads/{branch}:refs/niwa/incoming"], env, scratch)
            tip = git(["rev-parse", "refs/niwa/incoming"], env, scratch)
            tree = git(["rev-parse", head + "^{tree}"], env, scratch)
            git(["merge-base", "--is-ancestor", parent, head], env, scratch)
            added = int(git(["rev-list", "--count", f"{parent}..{head}"], env, scratch))
        except subprocess.CalledProcessError:
            raise Refused("Bundle does not build on the approved parent") from None
        if tip != head or tree != m["tree_sha"] or not added:
            raise Refused("Bundle does not contain the approved commit")
        lease = f"--force-with-lease=refs/heads/{branch}:{expected or ''}"
        git(["push", "--quiet", lease, url, f"{head}:refs/heads/{branch}"], env, scratch)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def remote_tip(http, full_name, branch):
    try:
        return http.call(f"/repos/{full_name}/git/ref/heads/{quote(branch, safe='/')}")[0]["object"]["sha"]
    except FetchError as err:
        if err.status == 404:
            return None
        raise


def publish(message, app, binding, git_base=GITHUB):
    """Return publish_result fields. Retrying the same send_id completes or reports; it never duplicates."""
    try:
        m = check(message, binding)
    except Refused as err:
        return dict(state="not_sent", error=str(err))
    try:
        token, repository = app.mint(binding, "publish")
    except (ValueError, FetchError) + NETWORK_ERRORS:
        return dict(state="not_sent", error="No publishing credential for the bound repository")
    http = HTTP(token, app.opener)
    name, branch, head, expected = repository["full_name"], m["branch"], m["head_sha"], m["expected_remote_head"]
    stamp = marker(m["send_id"])

    def branch_pulls():
        rows = http.call(f"/repos/{name}/pulls?head={quote(name.split('/')[0])}:{quote(branch, safe='')}"
                         "&state=all&per_page=100")[0]
        return [row for row in rows if row["head"]["ref"] == branch]

    def reviewed_draft(rows):
        active = [row for row in rows if row["state"] == "open"]
        if len(active) != 1:
            return None
        row = active[0]
        if row.get("draft") is not True or row["base"]["ref"] != m["base_branch"] or row["head"]["ref"] != branch:
            return None
        if expected is not None:
            return row if str(row["number"]) == m["expected_remote_id"] else None
        return row if (row.get("body") or "").endswith(stamp) else None

    try:
        try:
            tip = remote_tip(http, name, branch)
            pulls = branch_pulls()
        except (FetchError,) + NETWORK_ERRORS:
            raise Refused("Could not read the repository state") from None
        if expected is None and tip not in (None, head):
            raise Refused("Remote branch already exists at a different commit")
        if expected is not None and tip not in (expected, head):
            raise Refused("Remote branch is not at the approved head")
        if (expected is not None or pulls) and not reviewed_draft(pulls):
            if tip == head and (expected is not None or any((row.get("body") or "").endswith(stamp) for row in pulls)):
                return dict(state="unknown", error="Branch updated but the original draft could not be confirmed")
            raise Refused("The branch does not target the approved open draft pull request")
        if tip != head:
            try:
                verify_and_push(m, repository, token, git_base)
            except subprocess.SubprocessError:
                landed = remote_tip(http, name, branch)
                if landed == head:
                    pass
                elif landed == tip:
                    raise Refused("Git could not verify or push the branch") from None
                else:
                    return dict(state="unknown", error="Push outcome could not be verified")
        if expected is None and not pulls:
            try:
                row, _, _ = http.call(f"/repos/{name}/pulls", write=True, payload=dict(
                    title=m["title"], head=branch, base=m["base_branch"], draft=True,
                    body=m["body"] + "\n\n" + stamp))
            except Rejected:
                return dict(state="unknown", error="Branch published but the draft pull request was not created")
            pulls = [row]
        elif tip != head:
            # A Git lease protects the ref, not the PR's state while the push runs.
            pulls = branch_pulls()
        pull = reviewed_draft(pulls)
        # The ref is authoritative; a pull request's cached head can lag a fresh push.
        if not pull or remote_tip(http, name, branch) != head:
            return dict(state="unknown", error="Could not confirm the original draft and published head")
        return dict(state="sent", remote_id=str(pull["number"]), url=pull["html_url"], head_sha=head,
                    thread_id=f"pr:{pull['number']}")
    except Refused as err:
        return dict(state="not_sent", error=str(err))
    finally:
        revoke(token, app.opener)


COMMENTS = re.compile(r"https://api\.github\.com/repos/([^/]+/[^/]+)/issues/[1-9][0-9]*/comments\Z")


def reply(message, app, binding):
    """Post one approved reply as an issue or pull request comment on the bound repository.

    The token allows Issues write on that repository only, exists for this one call and is revoked after."""
    destination, body = message.get("destination"), message.get("body")
    found = COMMENTS.fullmatch(destination) if isinstance(destination, str) else None
    if not found or found[1].lower() != binding["full_name"].lower() or not isinstance(body, str) or not body:
        return dict(state="not_sent", error="Not a reply to the bound repository")
    try:
        token, _ = app.mint(binding, "reply")
    except (ValueError, FetchError) + NETWORK_ERRORS:
        return dict(state="not_sent", error="No reply credential for the bound repository")
    try:
        row, _, _ = HTTP(token, app.opener).call(destination, payload=dict(body=body), write=True)
        return dict(state="sent", remote_id=str(row["id"]), url=row["html_url"])
    except Rejected as err:
        return dict(state=err.state, error=err.error)
    finally:
        revoke(token, app.opener)


def revoke(token, opener=None):
    request = Request(API + "/installation/token", method="DELETE", headers={
        "Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json",
        "User-Agent": "Niwa-GitHub-Publisher"})
    try:
        with (opener or build_opener(NoRedirect()).open)(request, timeout=12):
            pass
    except (OSError, ValueError):
        pass  # shortcut: an unrevoked token still expires within the hour; alert on repeated failures.


if __name__ == "__main__":
    try:
        env = os.environ
        message = json.load(sys.stdin)
        result = (reply if message.get("type") == "reply" else publish)(
            message, Onboarding(env["NIWA_GITHUB_APP_CLIENT_ID"], Path(env["NIWA_GITHUB_APP_KEY"])),
            read_binding(env["NIWA_GITHUB_BINDING"]))
    except Refused as err:
        result = dict(state="not_sent", error=str(err))
    except (OSError, KeyError, TypeError, ValueError, FetchError, subprocess.SubprocessError) + NETWORK_ERRORS:
        result = dict(state="unknown", error="Publication outcome could not be verified; check the repository")
    print(json.dumps(result))
