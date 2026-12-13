"""Host-only GitHub App renewal job. Run a trusted copy outside the agent."""

import argparse
from base64 import urlsafe_b64encode
import json
from pathlib import Path
import subprocess
import tempfile
import time
from urllib.parse import quote

from main import HTTP, LOGIN, app_identity, app_path, timestamp
from wire import FetchError, NETWORK_ERRORS


def encode(value):
    return urlsafe_b64encode(value).rstrip(b"=")


def assertion(client_id, key):
    now = int(time.time())
    claims = dict(iss=client_id, iat=now - 60, exp=now + 480)
    message = encode(b'{"alg":"RS256","typ":"JWT"}') + b"." + encode(json.dumps(claims).encode())
    signature = subprocess.run(["openssl", "dgst", "-sha256", "-sign", str(key), "-passin", "pass:"],
                               input=message, capture_output=True, check=True, timeout=10).stdout
    return (message + b"." + encode(signature)).decode("ascii")


def renew(client_id, key, repo, directory, *, replies=False, issue_replies=False, discussions=False):
    path = app_path(directory, repo)
    app = HTTP(assertion(client_id, key))
    installation, _, _ = app.call(f"/repos/{repo}/installation")
    installation_id = installation["id"]
    login = installation["app_slug"] + "[bot]"
    if type(installation_id) is not int or installation_id <= 0 or not LOGIN.fullmatch(login):
        raise ValueError("Invalid GitHub App installation")
    level = "write" if replies else "read"
    permissions = dict(issues="write" if issue_replies else level, pull_requests=level)
    if discussions:
        permissions["discussions"] = level
    grant, _, _ = app.call(f"/app/installations/{installation_id}/access_tokens",
                           payload=dict(repositories=[repo.split("/")[1]], permissions=permissions))
    # Never publish an installation-wide or more privileged credential.
    [repository] = grant["repositories"]
    granted = grant["permissions"].copy()
    if (repository["full_name"].lower() != repo.lower() or granted.pop("metadata", "read") != "read"
            or granted != permissions):
        raise ValueError("Unexpected GitHub App token scope")
    bot, _, _ = HTTP(grant["token"]).call("/users/" + quote(login, safe=""))
    if bot["type"] != "Bot" or bot["login"].lower() != login.lower():
        raise ValueError("Invalid GitHub App bot account")
    data = dict(repository=repo.lower(), repository_id=repository["id"], permissions=permissions,
                login=login, account_id=bot["id"], token=grant["token"], expires_at=timestamp(grant["expires_at"]))
    app_identity(data, repo)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as output:
        temporary = Path(output.name)
        try:
            json.dump(data, output)
            output.close()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("client_id")
    parser.add_argument("key", type=Path)
    parser.add_argument("repo", metavar="OWNER/REPOSITORY")
    parser.add_argument("directory", type=Path)
    writes = parser.add_mutually_exclusive_group()
    writes.add_argument("--issue-replies", action="store_true", help="Request write access only for Issues")
    writes.add_argument("--replies", action="store_true", help="Request write access for all requested feeds")
    parser.add_argument("--discussions", action="store_true", help="Also request Discussions access")
    try:
        renew(**vars(parser.parse_args()))
    except FetchError as err:
        parser.exit(1, f"GitHub App renewal failed: HTTP {err.status}\n")
    except (OSError, KeyError, TypeError, ValueError, subprocess.SubprocessError) + NETWORK_ERRORS:
        parser.exit(1, "GitHub App renewal failed; check signing key, installation, scope and output directory\n")
