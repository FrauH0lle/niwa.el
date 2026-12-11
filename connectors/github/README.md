# GitHub connector for Niwa

Install this directory with `M-x niwa-connector-install`, then use
`M-x niwa-connections` → **Add connection**. Enter a GitHub.com
`owner/repository`. Python 3.9 or later and its standard library are enough.
Installation does not start watching. Saving and enabling the connection does.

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
Inbox lookup can retrieve the current body of an issue, pull request, discussion,
or comment on an enabled surface, even after the event was acknowledged.

Replies use the exact source thread (top-level comment for a Discussion).
The connector stamps a hidden send marker and records intent before the write.
On an interrupted write it searches for an authored marker; it never posts
again under the same uncertain send ID. Leave the state directory and markers
intact and review unknown sends in Niwa before staging another reply.
Do not configure two connections for one repository: they have separate send
ledgers, so the other connection may treat a posted reply as an incoming event.

Offline check from this package directory:

```sh
python3 -B -m unittest discover -s tests
```
