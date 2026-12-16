# GitHub connector for Niwa

Install this directory with `M-x niwa-connector-install`, then use
`M-x niwa-connections` → **Add connection**. Enter a GitHub.com
`owner/repository`. The connector needs Python 3.9 or later and its standard library.
Installation does not start watching. Saving and enabling the connection does.

## GitHub App

Use a private [GitHub App](https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/registering-a-github-app)
to act as a bot. Install it on selected repositories only. Disable webhooks
for this polling connector. Grant **Issues** and **Pull requests** read
access, plus **Discussions** only if used. No Contents, administration,
workflow or user permissions are needed. Start read-only.

```text
Trusted host: App private key -> scheduled issue_token.py -> one-repo token file
                                                               | read-only mount
Connector:    GitHub API <- installation token <----------------+
```

1. Keep the downloaded PEM file private to the host account running the job.
   Use a trusted copy of `connector/` and an absolute, private runtime directory
   outside the project. Neither the key nor the job's code, environment or
   output directory may be writable by the agent. Never mount the key in
   the agent container. The host job needs Python 3.9+ and the OpenSSL CLI.
2. Run the following on the host once, then **schedule the same command every
   20 minutes** (e.g. cron `*/20 * * * *`), including after reboot. Use the
   App's client ID, not a client secret. Run one job per repository.

   ```sh
   python3 -B /opt/niwa/github/connector/issue_token.py CLIENT_ID \
     /private/app.pem OWNER/REPO /run/niwa-github
   ```

   The job looks up the installation, requests a one-hour token for only that
   repository, verifies the returned scope and resolves the bot's numeric ID.
   It atomically replaces `owner/repo.json` (lowercase, mode 0600). Monitor
   job failures: a failed renewal leaves the previous file until expiry.
   Add `--discussions` for Discussions. For issue replies only, grant **Issues**
   read and write, accept the updated installation permissions and use
   `--issue-replies`. PRs and optional Discussions stay read-only. For replies
   on all requested feeds grant each write access and use `--replies` instead.
   A positive posting check means at least one enabled feed allows replies;
   the connector checks the destination again before sending. GitHub grants
   more than comment access; Outbox rules govern only connector replies.
3. Give the connector read-only access to the **directory**, not a bind mount
   of the individual file (renewal replaces it). Map the reader UID accordingly.
   Set `NIWA_GITHUB_APP_DIR` to the absolute directory inside the connector's
   environment. Its presence selects App mode for every GitHub connection in
   that environment. No `GITHUB_TOKEN` or `gh` fallback is attempted. An
   unprovisioned repository fails even if public. The connector rereads the
   file before requests; it refuses expired credentials and changes of bot,
   repository ID or permissions. If a reboot starts the watcher before the
   first renewal, it retries missing or expired tokens. A probe fails immediately.
   Pause and retest after intentional changes.
4. **Test connection** should show `slug[bot]`. Leave **Agent mention** blank
   and start a fresh issue body or comment with `@slug[bot]` followed by a
   space and the request. This is a Niwa command, not a GitHub notification:
   GitHub may link only the bare slug to a different account. Bare `@slug`,
   quoted examples and edits do not count. An explicit different login uses
   GitHub's rendered user mentions instead. Set **Allowed account IDs** before
   saving; leave collaborator admission off for a single tester.

The host job only supplies connector credentials. It does not configure Git,
create branches or open PRs. Mounting the token directory in an agent container
lets its shell read **every token in that directory**, even on a read-only mount.
Use a separate connector account or container for isolation as described below.

## Self-service connect and reviewed publication

Instead of the manual job above, a host owner can connect a repository from the
browser lobby (**Connect GitHub**) or Emacs. This needs a GitHub App with
**Device flow** enabled. Add **Contents** read for the checkout, and **Contents**
and **Pull requests** write only if reviewed publication is wanted. Niwa runs the
helpers as its own user, so the AI can read the App key and any token it mints:

```text
onboarding.py  App key -> verify user/installation/repository, clone, renew issue token
publish.py     App key -> approved bundle -> pushed niwa/ branch + draft PR, revocation attempted
               App key -> approved reply  -> one issue or PR comment, revocation attempted
```

Both read `NIWA_GITHUB_APP_CLIENT_ID` and `NIWA_GITHUB_APP_KEY` (a PEM path) from
their environment and never print a token. Point Emacs at the first with
`niwa-github-onboarding-command` (its last element names `onboarding.py`) and
`niwa-github-onboarding-app-directory` (the same directory as the connector's
`NIWA_GITHUB_APP_DIR`). For the repository an owner connected, Niwa starts the
connector with `NIWA_GITHUB_PUBLISH_COMMAND` set to that command with
`publish.py`, and `NIWA_GITHUB_BINDING` set to that repository's own
`.niwa/state/github-onboarding/<repository-id>/binding.json`; nothing else
needs setting. A hand-installed connector needs both set by hand, and a
connection installed by hand is never taken over by name.

The owner enters a one-time code on github.com; GitHub tells the helper who they
are and which repositories they reach through the App, and only those can be
chosen. A workspace can connect several repositories; each has its own binding
record (without credentials, never a user token) keyed by the immutable
repository ID, a connection named `github-<id>` and a checkout in the direct
child `github-<id>` of the workspace. The clone installs only a new child
(existing files are never replaced; an exact existing checkout of that
repository is reused read-only) and is authorized with a one-repository,
read-only token passed through git's environment. Initial renewal must succeed
before the read-only connection is created for the verified user; renewal
resumes after a restart for every enabled repository. Pause stops watching and
renewal and Resume renews first, so a failed renewal leaves it paused.
Disconnect pauses the connection, stops renewal, removes only that binding and
keeps the checkout, worktrees and history.

`publish.py` accepts only an approved `publish` message for the bound repository
and `niwa/` branches. It verifies the bundle in a scratch repository, pushes one
ref with an expected-old-value lease, opens a draft PR only on create, and finds
its earlier work by a hidden marker, so a repeat of one send ID never duplicates.
Updates carry both `expected_remote_id` (the original PR number as a string)
and `expected_remote_head` (the previous published commit). Both are null on
create. Before pushing an update, the publisher checks that the original draft
is still open on that branch against the reviewed base. The Git lease protects
the branch head, not concurrent changes to the PR's status or base.
It blocks the connector while it runs (up to 15 minutes).

The watcher's own token stays read-only. With `NIWA_GITHUB_PUBLISH_COMMAND` set,
an owner-approved reply on an issue or pull request is also posted by
`publish.py`: for that one reply it mints a token with Issues write on the bound
repository only, posts the one comment and then attempts to revoke the token
(best effort: a failed revocation is ignored, and the token expires within the
hour). Every helper that mints a token does the same. Discussions are not
posted this way. Connections created by self-service connect default to
**Reviewed** replies, so nothing is posted without the owner approving the
exact text; the App needs **Issues** write for this.

## User token

Set `GITHUB_TOKEN` for the connector process, or use `gh auth login` for
`github.com`; the process runs `gh auth token --hostname github.com` when no
environment token is set. Use a token scoped to the intended repository. With
a fine-grained PAT, grant Issues and Pull requests read access for the
corresponding enabled surfaces and write access for replies; enable Discussions
access if that surface is used. Verified collaborator checks also need access
to the repository's collaborator permission endpoint. A classic token needs
`public_repo` for public repositories or `repo` for private ones. **Test
connection** reads metadata and never posts. The status shows expected posting
capability, not proof that the token or a particular thread permits a reply.

## Isolation and behavior

**Credential isolation:** with the default command, admitted shell work on the
same host can read `GITHUB_TOKEN` or the same `gh` credential. To keep it out of
reach, install a copy with a wrapped manifest command that runs under a
separate account or container, with the credential there only. Keep stdin and
stdout attached and give that process write access to its per-connection
`state_dir`, mounted at the same path. Do not mount that account's credential
store into the session or give the session permission to run the wrapper with
arbitrary arguments. Do not put a token in the manifest or connection JSON.

Issues and pull requests are watched repository-wide, including top-level and
inline review comments. Standalone review summaries are not watched, and edits
are not new events. Discussions and threaded discussion replies
are opt-in. The default rule starts on a mention of the configured login
(the authenticated login if left blank). Bound threads take follow-ups without
a mention. An author must have an explicitly Allowed numeric account ID or a
verified collaborator permission when that option is enabled. Blocked IDs
always win; a missing or inconclusive check does not admit work. A merge of a
bound PR records an owner notice; it never starts a turn. Closing a thread ends
the binding. Reply permission starts at **Draft only**.

A new connection watches from now, not from repository history. Polls page
through the current REST window with ETags and respect rate-limit backoff.
The scan cursor advances only with a durable copy of any unacknowledged events;
Niwa acknowledgements retire those copies. Later polls re-offer a bounded batch
under current settings, including after reconnect. On first setup, Niwa keeps
the fractional cutoff: an event GitHub dates to the start of the setup second
is skipped if that second started before setup. Polling assumes GitHub
exposes changes in its updated feeds within the two-minute overlap and that
the local clock is synchronized; it is not a historical archive.
An opening body reported as edited cannot start work. The REST feed does not
distinguish body edits from other updates to an issue or PR, so a changed opening
timestamp also prevents a start; mention the agent in a fresh comment instead.

Watching pull requests includes inline review comments via GitHub's repository-wide
updated feed. It does not include standalone review summary bodies: GitHub's
[review list](https://docs.github.com/en/rest/pulls/reviews#list-reviews-for-a-pull-request)
is per PR and has no `since` filter. Reliable polling would have to revisit and
page the review history of every PR that could still get a review, even on an
idle repository. Put `@agent` requests in a timeline or inline review comment.
Use a same-thread `#issuecomment-…` or `#discussion_r…` reference to include a
specific comment as quoted context. Inline replies also include their parent.
Read a stored Inbox event's advertised `body` link for the current text of an
issue, pull request, discussion or comment on an enabled surface, even after
the event was acknowledged.

Inline review locations include available lines, side, commit and a short hunk.
Read the stored PR thread (e.g. `pr:20`), then its advertised `review` link for
the current PR revision. The SHA-pinned comparison needs **Contents: read**.
The bundled App token issuer does not request that permission. Without access
the connector still returns verified base and head SHAs, not a local fallback.
GitHub comparisons list at most 300 files; check for partial or missing patches.

Replies use the exact source thread (top-level comment for a Discussion).
The connector stamps a hidden send marker and records intent before the write.
On an interrupted write it searches for an authored marker; it never posts
again under the same uncertain send ID. Leave the state directory and markers
intact and review unknown sends in Niwa before staging another reply.
Do not configure two connections for one repository: they have separate send
ledgers, so the other connection may treat a posted reply as an incoming event.

Offline check from this package directory (includes OpenSSL signing with a disposable key):

```sh
python3 -B -m unittest discover -s tests
```
