# GitLab connector for Niwa

Install this directory with `M-x niwa-connector-install`, then use
`M-x niwa-connections` → **Add connection**. Enter the GitLab HTTPS origin
(defaults to `https://gitlab.com`) and a project path or numeric ID.
Python 3.9 or later and its standard library are enough. Installing the
package does not start watching; saving and enabling the connection does.

Set `GITLAB_TOKEN` for the process. Use a project-scoped token with `api`
scope for posting (`read_api` only for intake), and sufficient project
access for the enabled surfaces. **Test connection** reads metadata and
never posts. Posting capability is advisory; it does not prove a particular
token or thread allows comments. Do not send a token to another GitLab
origin: run connectors for different hosts with separate credentials.
Owners adding a connection from the browser lobby can choose only origins
listed in `niwa-connections-browser-destinations` (default: `https://gitlab.com`).

**Credential isolation:** with the default command, admitted shell work on
the same host can read `GITLAB_TOKEN`. To keep it out of reach, install a copy
with a wrapped manifest command under another account or in a container,
with the credential there only. Keep stdin and stdout attached and expose
the per-connection `state_dir` at the same path for writing. Do not put the
token in connection JSON or the manifest.

The connector watches project issues and merge requests (both enabled by
default). It watches new notes and descriptions, not edits to old messages.
It ignores system and internal notes; a public reply must not quote an
internal note. By default an allowed numeric account ID mentioning the agent
starts work. Bound follow-ups need no mention. Optional member admission
requires positive evidence from GitLab's project member API, including
inherited access. The connector checks at most 100 distinct accounts per poll
and caches confirmed membership and nonmembership for five minutes. Blocked
IDs override everything. Reply permission starts at **Draft only**.

When a bound merge request merges, the default Inbox rules notify the owner
once (`mr_merged`) before releasing the binding (`thread_closed`). An ordinary
close only releases the binding. Neither event starts work. After updating an
older connector, review and accept the new `notify_owner_when` rule in
`M-x niwa-connections` before resuming the connection.

A new connection starts watching from now. The connector scans changed
issues and merge requests and reads their notes, including inline merge request
discussions, following pagination and
rate-limit backoff. This relies on GitLab's normal notes touching the parent
timestamp and on a synchronized local clock; imported notes or a server
that disables that update aren't covered. The cursor advances only with a
durable copy of outstanding events. Acknowledgements retire those copies;
later polls re-offer a bounded batch under current settings, including after reconnect.
A changed opening timestamp prevents a mention from starting work, even if the
change was not a body edit. Use a fresh note to start work on an updated thread.
For new, unedited messages from allowed authors containing the configured
`@login`, the connector uses GitLab's Markdown API to verify a user mention
outside code and quotes. By default it matches the token account's verified
user ID. If you configure an alias, it resolves the handle in project context,
compares user IDs rather than link labels, and refreshes the match after five
minutes when needed.
Fine-grained tokens need the Markdown **Render** permission to start work on
mentions. Each poll renders a bounded batch across threads. Temporary renderer
failures hold unresolved mentions and their same-thread follow-ups, without
blocking other threads or member lookups. The render and member-check budgets
reserve slots for due retries so fresh arrivals cannot starve them.
Same-thread `#note_…` references and merge request replies can include the
referenced note as quoted context. Internal and system notes are excluded.
Read a stored Inbox event's advertised `body` link for current descriptions
and public notes on enabled surfaces, even after the event was acknowledged.

Inline notes include the available diff position, also for replies to a public
discussion root. Read the stored MR thread (e.g. `mr:9`), then its advertised
`review` link for the current MR revision. The connector checks the
project and MR and reads a matching diff version. GitLab limits, unavailable
versions and omitted patches can leave a partial diff or just the verified
revisions. Retry if the MR changed while GitLab was preparing the diff.

Replies post a note to the source issue or merge request. The connector
refuses slash-command lines and carriage returns because GitLab can execute
quick actions or rewrite the approved text. Replies carry a hidden send marker.
On an interrupted write the connector searches for an authored marker; it
never reposts the same uncertain send ID. Leave the state directory and
markers intact and review unknown sends in Niwa before drafting again.
Do not configure two connections for one project: they have separate send
ledgers, so the other connection may treat a posted reply as an incoming event.

Offline check from this package directory:

```sh
python3 -B -m unittest discover -s tests
```
