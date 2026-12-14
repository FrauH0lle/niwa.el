"""Exercise the GitHub forwarder and publisher with a local bare remote and fake API."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace

sys.path.insert(0, os.environ["NIWA_TEST_PUBLISH_HELPER"])
sys.path.insert(0, str(Path(os.environ["NIWA_TEST_PUBLISH_HELPER"]).parent / "tests"))
from main import GitHub
from publish import publish
from test_publish import Forge


def emit(kind, **fields):
    print(json.dumps({"type": kind, **fields}), flush=True)


def git(repo, *args):
    done = subprocess.run(["git", *args], cwd=repo, capture_output=True, text=True, check=True)
    return done.stdout.strip()


def sign(message):
    remote = Path(os.environ["NIWA_FAKE_REMOTE"])
    forge = Forge(remote, first_number=2)
    pulls = remote.parent / "pulls.json"
    if pulls.exists():
        forge.pulls = json.loads(pulls.read_text())
    app = SimpleNamespace(opener=forge, mint=lambda binding, scope: ("offline", binding))
    result = publish(message, app, dict(full_name=forge.repo), git_base=remote.parents[1].as_uri())
    pulls.write_text(json.dumps(forge.pulls))
    return result


def verify(message, remote):
    """Independently verify the staged bundle before forwarding."""
    branch, head = message["branch"], message["head_sha"]
    with tempfile.TemporaryDirectory() as scratch:
        git(scratch, "init", "-q", "--bare")
        git(scratch, "fetch", "-q", remote, "+refs/heads/*:refs/remote/*")
        git(scratch, "bundle", "verify", message["bundle_path"])
        git(scratch, "fetch", "-q", message["bundle_path"], "refs/heads/*:refs/incoming/*")
        if git(scratch, "rev-parse", "refs/incoming/" + branch) != head:
            raise ValueError("Bundle head mismatch")
        if git(scratch, "rev-parse", head + "^{tree}") != message["tree_sha"]:
            raise ValueError("Bundle tree mismatch")
        parent = message["expected_remote_head"] or message["base_sha"]
        count = git(scratch, "rev-list", "--count", parent + ".." + head)
        if git(scratch, "rev-parse", f"{head}~{count}") != parent:
            raise ValueError("Bundle is not based on the expected parent")


def main():
    if sys.argv[1:] == ["--sign"]:
        print(json.dumps(sign(json.load(sys.stdin))))
        return
    provider = SimpleNamespace(publisher=[sys.executable, __file__, "--sign"])
    emit("ready")
    for line in sys.stdin:
        message = json.loads(line)
        if message["type"] == "configure":
            emit("configured", ok=True, account="publication", can_read=False, can_post=True,
                 can_publish=True, publish_repository="owner/repo", publish_base="main")
        elif message["type"] == "publish":
            try:
                verify(message, os.environ["NIWA_FAKE_REMOTE"])
            except (ValueError, subprocess.CalledProcessError, KeyError, OSError) as error:
                emit("publish_result", send_id=message["send_id"], state="not_sent", error=str(error))
            else:
                keys = ("send_id", "branch", "head_sha", "title", "draft", "expected_remote_id", "expected_remote_head")
                with open(os.environ["NIWA_FAKE_LOG"], "a", encoding="utf-8") as file:
                    file.write(json.dumps({k: message[k] for k in keys}) + "\n")
                emit("publish_result", send_id=message["send_id"], **GitHub.publish(provider, message))


if __name__ == "__main__":
    main()
