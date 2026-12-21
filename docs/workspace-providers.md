# Workspace provider connections

Niwa connects the workspace Inbox and Outbox to code forges through separate
connector processes. GitHub watches a repository for issues, pull requests,
and optional Discussions. GitLab watches a project's issues and merge requests.
See the [GitHub guide](https://github.com/FrauH0lle/niwa.el/blob/master/connectors/github/README.md) or
[GitLab guide](https://github.com/FrauH0lle/niwa.el/blob/master/connectors/gitlab/README.md) for credentials and limitations.

```text
forge -> connector -> Inbox receipt -> responsible task
forge <- connector <- Outbox send   <- approved reply
```

## Set up a connection

1. Run `M-x niwa-connector-install` and supply `connectors/github/`,
   `connectors/gitlab/`, or another connector package directory. Git URLs
   are also supported when the package manifest is at the repository root.
   Installation starts nothing and grants no Inbox or Outbox access.
2. In your workspace, run `M-x niwa-connections`, choose **Add connection**,
   and select the installed connector. Fill in the repository or project,
   review the rules, and save. **Test connection** checks credentials and
   repository or project metadata in a separate process. It does not read
   event feeds, post, or take the writer claim. Its posting check is advisory.
   An owner link offers the same form under **Connections → + Add
   connection** in the workspace lobby, so no SSH or Emacs session is needed
   once the package and credentials are on the host.
3. Give **Allowed users** as provider account IDs, not usernames. A blocked
   ID always wins. Automatic collaborator or member admission is optional;
   an inconclusive membership check does not admit work. By default an
   allowed user's `@mention` starts a task, and a follow-up that passes the
   configured follow-up rule on a bound thread goes to the same task.

The form saves only explicit overrides and the enabled flag to
`.niwa/state/connections/<name>.json`. A changed default or out-of-form edit
that might widen access is held on refresh. The connection keeps using the
accepted values, and Niwa notifies the owner once per proposed change. Use
`M-x niwa-workspace-outbox-show-notices` to read those notices later.
**Keep current** pins the accepted values if the new description supports
them. Saving a potentially wider connection asks once for acceptance.
Pause disables polling and posting and keeps the existing cursor and drafts.
Resume catches up; opening the workspace chat also activates accepted and
enabled connections. Pause connections in all Emacsen sharing the install
directory before `M-x niwa-connector-update`; an update replaces the package
snapshot and may run different code on resume. Remove
connections before removing their package. Removing a connection releases its
routes, keeps its history and unsent drafts, and retires its name. Use a new
name for a different source; Niwa never retargets old input or sends.

Connection test status in Emacs and the browser says **credential isolation:
not verified; same-account tools may have access**. Use a least-privilege
token limited to the intended repositories and operations. A connector reads
its own credential; Niwa does not read or store it. Set `NIWA_GITHUB_APP_DIR`
for GitHub App installation tokens renewed by a separate host job (see the
[GitHub App setup](https://github.com/FrauH0lle/niwa.el/blob/master/connectors/github/README.md#github-app)).
Keep the signing key outside the agent. For the default App mention, start
a message with `@slug[bot]` and a space. Without that directory setting,
GitHub uses `GITHUB_TOKEN` or `gh auth token`; GitLab uses
`GITLAB_TOKEN`. With an ordinary process on the same host, admitted work
with shell access can still read installation tokens, `GITHUB_TOKEN`, the `gh` credential, or
`GITLAB_TOKEN` if its account has access. For actual isolation, run the
connector under a separate account or container using a wrapped manifest
command, with only the connector credential and per-connection state mounted
there. The wrapper must preserve stdin and stdout. Keep secrets out of
connection JSON and manifest command arguments.

### Credential destinations

A setting marked `"destination": true` in a package's settings description,
such as the GitLab origin, decides where the connector sends its credential.
An HTTPS origin typed in the browser does not show that the token belongs to
that server. Browser tests and saves therefore accept a destination only from
`niwa-connections-browser-destinations`, or the connection's already accepted
value. Without an entry for the connector, only the description's default is
accepted; an entry with no values accepts none. A `destination` marker must be
a JSON boolean, or Niwa refuses the description. Niwa checks this before
starting the connector. To let owners add a
self-hosted GitLab project from the browser, the host admin adds:

```elisp
(setq niwa-connections-browser-destinations
      '(("gitlab" "https://gitlab.example.org")))
```

The browser then offers only the listed origins. The Emacs form is not limited.

### Admission settings

A setting marked `"admission": true` says who may start tasks, such as the
allowed and blocked account IDs and the collaborator switch. An owner of one
workspace who is not the host owner sees only the existing connections of
that workspace, may pause and resume them and may change their admission
settings after accepting the review. They cannot add, test, keep or
disconnect a connection, see destination choices, or change any other setting.
The host owner can do all of it.

### Migrating from the pinned GitHub issue adapter

Remove `niwa-github-connections` from your init file and replace the old
`niwa-github-*` commands with the connector installation and connection above.
Use a fresh name. The new connection watches from now; old receipts, bindings
and drafts do not migrate or authorize new sends. Inspect old drafts before
staging a new reply.
To watch one PR without binding a task, run `M-x niwa-connections-watch-notice`
and choose the GitHub connection and PR number. The connector package declares
the available watch. It works for private PRs when accepted settings enable
pull request intake. It watches for a future merge, not past merges.

## Read and reply authority

In workspace chat, ask Niwa to investigate a thread already seen by the Inbox.
Find it under `workspace://inbox/` and pass its exact link as `thread` to
`delegate start`. For example, copy `workspace://inbox/forge/threads/issue%3A7`
without decoding it. Later qualifying follow-ups go to that
same task even without another mention. Niwa does not infer a binding from
assignment text. For GitHub issue and PR comments, a known same-thread
`#issuecomment-N` reference can add the referenced text and URL as context.

To assign an existing thread yourself, open **Inbox threads** on the
connection and choose **Delegate this thread** on an item without a task.
If the thread has no receipt yet, choose **Delegate for a thread** and enter
its connector ID: `issue:7`, `pr:7` or `discussion:7` on GitHub, and
`issue:7` or `mr:7` on GitLab. The owner types the assignment; Niwa binds the
saved task before dispatching it. The task's composer in Emacs and on browser
owner links names the connection and thread, and labels what you type as
private guidance, not a forge reply.
Future matching follow-ups reach that task,
including a later mention. Binding alone grants only **Draft only** replies.

A task started by an Inbox event or the Router works in its own Git worktree,
`.worktrees/<task id>` on branch `niwa/task-<task id>`, when the workspace root is a
Git checkout (uncommitted changes stay in the root), so unrelated tasks never edit
one directory at once. When a draft PR/MR from that task is published, its thread
is bound to the same task with `niwa-workspace-inbox-bind-publication`: reviews and
follow-ups arrive there, in the same conversation and worktree, without a mention.
With the default Inbox rules, merging a bound GitHub PR or GitLab MR notifies
the owner once. Closing without merging sends no notice. Both release the
binding without starting another task, even if the connector replays the events.

### Optional semantic filter

In the connection form's **Inbox** JSON, add a `semantic` string, for example
`"semantic": "The event reports a regression in search results."`. Niwa checks
the author gate and any start or follow-up rules first. The model cannot admit
events those checks reject. With `start_rules` absent, the semantic criterion
can select new work on its own after the author check. An explicit empty
`start_rules` array admits no starts. Close rules and owner notices do not use
the model.

The fast model resolved from the owner's default launch preset receives the
criterion and bounded event facts, which can include private issue or comment
text. It receives no chat history or Niwa tools. A match proceeds under the
current admission rules; a non-match is recorded without starting work. If
the classifier cannot decide, Niwa leaves the event unacknowledged and retries
with backoff. After eight attempts it stops. **Inbox threads** shows stopped
events and offers **Retry filter** to reset their budgets. Later events on the
same thread wait in order. Niwa keeps live offer facts only in memory. After
reconnect it waits for fresh offers because author admission may have changed.

### Admission and recovery

Niwa saves one record per connection and thread. It contains the owner,
the routing decision, and the events in arrival order, without their bodies.
Binding a task keeps the thread's epoch. Close, release, or loss of the owner
ends that epoch. Mail IDs include the epoch and fact revision, so a saved
copy from an earlier owner or a corrected offer cannot stand in for new mail.

| State | What happens next |
|---|---|
| Held | Use the latest live facts and current rules until Inbox records a decision. A verdict for superseded facts cannot decide a corrected event. |
| Router offered | The event has passed Inbox admission. Corrections refresh the routing mail but do not change the lead's authority in a turn that already took it up. |
| Deliver | Save the recipient and start or follow-up decision together. Retry incomplete session creation with the same ID until it has a saved head. Later events can be published, but neither session engine can take them up ahead of an earlier unclaimed event on that thread. |
| Claimed | The responsible session's engine sees only the copy that matches the live offer, recipient, and epoch. A later close or release never cancels a claimed turn. A claim whose Claude hook reply failed to write is released for one redelivery, because Claude provably never received it; any other claim that never reached a receipt becomes `interrupted` and is not resent. |
| Dropped | Acknowledge the durable outcome. A repeat offer does not restart work. |

Inbox rules and the classifier decide an event once per epoch, while it is
held. After delivery or routing is decided, body and title edits refresh the
cached text and lookup facts without running those filters again. Changing a
start or follow-up rule does not revoke a decision. An author veto, close, or
release can still prevent an unclaimed event from reaching an engine.

The connector is acknowledged after a claim or drop, not after publication.
A later close can therefore revoke an unread copy without waiting for the
worker. The claim step retires stale copies, including those left in a TRAMP
mailbox; the text can remain on disk until then. A confirmed task that later
disappears ends its epoch. An unreadable sessions directory is not evidence
of deletion. Niwa refuses a retired Inbox store without modifying it. To
reset offline, stop all Niwa instances serving the workspace, move
`.niwa/state/inbox.eld` aside as a backup, write `(:threads nil)` to a new
`inbox.eld` at that path, then restart. This starts an
empty Inbox: old receipts and bindings do not carry over, and connectors
may not replay events Niwa already acknowledged.

Subscribers need a matching live offer before the responsible session claims
the event. Afterward, they can read their committed copy without a live offer.
Inbox waits to acknowledge the claim until still-subscribed sessions have
their copies. If a subscriber missed publication, a corrected reoffer can
supply the missing copy without replaying the responsible session's turn.
A vetoed reoffer leaves committed copies alone and does not fill missing ones.
Inbox remembers which subscribers saw that revision, so a replay cannot
recreate a copy they already consumed.

### Route new threads through workspace chat

Add `"on_new_thread": "ask_router"` to the connection's **Inbox** JSON to
send an admitted, unbound thread to the workspace chat instead of starting a
task directly. The default, `start_task`, keeps direct routing. A pending
thread gets one routing mail; later admitted events on it share that decision.
If the lead event loses admission, another eligible event on that thread can
take its place. Router mail stays pending without waking a Plan or capped chat.
The chat can pass the offered `thread` link to `delegate` to start a task,
or to `inbox` to bind an existing task, or leave the thread
unassigned. For an event with no thread ID, the chat can start a one-off
task using the connection and `event_ref`, or decline it. If a turn with
Router authority completes without a decision, Niwa records **Router declined**.
While that decline still applies, later events do not need a classifier verdict.
It acknowledges the events only after
recording a decision, and only records a start as routed once the assignment
is durable. For a PR or MR, the routing mail and a new task's saved assignment
include the lead's bounded inline location and revision lookup guidance. Binding
an existing task routes future events without starting an assignment.
Workspace chat can show forge text to anyone you share it with.

A responsible task can use `inbox hand_back` with `thread`, the current binding
generation and a short reason. Inbox saves the reason with the release and delivers it to
workspace chat even if the client stops before sending it. The next qualifying
event follows `on_new_thread` again. Neither routing nor handing back a thread
authorizes a forge reply.

To prepare a routing announcement, set an optional `routing_reply` string in
the connection's **Outbox** JSON. After the Router starts or binds a task,
Niwa fills `{status}` with `assigned for review` and drafts the result. It
does not copy the assignment or any forge text. Even under **Allow**, only
the owner's Outbox approval of the exact draft can post it. Removing or
changing the accepted template invalidates a different draft. Inbox recovery
retries a missing draft from the committed decision without making a second
draft. The Router cannot supply public reply text.

### Look up an Inbox event or thread

Read `workspace://connections/` for accepted sources, runtime status and
known capabilities. The list excludes pending-only and removed connections.
It shows recognized GitHub repository and GitLab host and project identifiers,
not settings, credentials or grants. A stopped connector's live capabilities
are unknown. Read `workspace://inbox/` to find stored receipts, even after a
connector stops. Follow the connection's `events/` or `threads/` links or
grep their summaries. This never acknowledges an event or wakes a session.
An exact thread read can also show the [Inbox actions](tools.md#inbox)
available to this session. These are local routing choices, not reply grants.

Read a stored event or thread to find the running connector's applicable
view link. Only an explicit read of that link contacts the provider. Clicking
the link shows guidance, not the body. The bundled connectors offer `body`
on opening and comment events and `review` on enabled PR or MR threads.
Each page fetches again: check the returned revisions and any omissions.
If the view is unavailable, Read the parent for stored evidence and current
links. A cancelled request or one that loses access cannot deliver a body.

Workspace chat can read all its receipts. Other eligible roots see threads
they are responsible for or subscribe to. With only `(:inspect inbox)`, use
the exact event or thread address and its advertised views, not a directory.
The fetched body appears as a normal tool result in the requesting
conversation. Neither a receipt nor a view grants posting authority.

PR and MR tasks receive the thread ID and lookup instructions. Inline comments
also carry the available file, side, lines, revision and diff excerpt as context
(up to 1,200 characters), including on follow-ups without a mention. A comment
can point at an older revision. Read the thread's advertised `review` link
for the current repository, verified base and head and a bounded diff without
changing the task's worktree. If no verified revision is available, say so.
Check for missing or partial patches. Read again after branch updates. Verify
the local repository and revision before relying on local files or test results.

### Reply and execution boundaries

To follow a bound thread without taking responsibility, choose **Subscribe a
session** in **Inbox threads**, or use the `inbox subscribe` action from
the session itself with the exact `thread` link. The session
receives new admitted events as read-only context, not assignments. It can
send a private finding with `send-message` to the responsible `session:` address
in the mail, but cannot stage a reply to that event. `inbox unsubscribe`
stops delivery to the calling session. Releasing the
binding ends its subscriptions; a later binding starts with none.
The Router can also settle an offer with `inbox subscribe`. It subscribes
the Router chat, or the session named in `task_session`, without binding a
task. Later events that pass the follow-up filter reach subscribers as
read-only context. The last unsubscribe or a source close ends the
settlement. Binding a task to the observed thread keeps its subscribers.
If the new writer was a subscriber, it keeps its committed lead copy. If no
copy was committed, the Inbox delivers the lead as a writer request.
An attempted delivery does not consume unread context. Reconciliation and
replay restore a missing wake for a current unread copy, including the
lead kept by a promoted subscriber. Observer context, like
session mail, is [delivered at least once](adr/0097-store-durable-sessions-with-their-execution-target.md):
after a crash, an observer may see an event twice if the engine received it
before the receipt was saved. If the saved-session catalog cannot be read,
the Inbox keeps the subscription and waits for a source retry before
acknowledging a pending copy.

- Admitted input runs like the owner's prompts. It has the deployment's
  access to files, shell, network, and live Lisp. Connect only inputs you
  trust with that access. See [Tool execution and access](permissions.md).
- Before an unread input is dispatched, the Inbox checks the original
  recipient, binding epoch, latest offer, and any veto. It retires stale
  copies rather than retargeting them. This does not cancel a running turn
  or hold unrelated owner reports.
  If the workspace writer claim is unavailable, the Inbox keeps the copy
  and retries its wake without starting a turn for it.
- The reply ceiling starts at **Draft only**. **Reviewed** requires approval
  of the exact text and thread. **Allow** is a standing grant to send staged
  replies to their bound thread. A tool result or internal report does not
  authorize a post. The responsible session calls `outbox` with `operation:
  "reply"`, `connection` and `event_ref` from Inbox mail, and the exact `text`.
  Use `keep_as_draft: true` to keep it private even under **Allow**. The forge
  controls who can see a posted reply.
- Niwa checks the reviewed send ID, connection, thread, event and text when
  recording approval and before sending, including after restart. An approved
  reply with changed or missing proof returns to draft with the same ID and
  body. Review it again explicitly. No migration infers approval. This does
  not reset a send that might already have reached its destination.
- In the browser, a draft reply appears in the workspace page beside draft
  pull requests. The host owner sees the exact text, the connection and
  thread it goes to, and a warning that it will be public. Approving posts
  only what was shown: changed text or target, a revoked owner, a cancelled
  or already decided draft and a second click send nothing. A direct owner
  link can read the draft but cannot decide. A reply approval carries no pull
  request authority. For GitHub connected from the browser, the approved
  reply is posted by the plugin's publish helper with a token minted for that one reply.
- Draft pull requests have their own setting, `outbox.publish_permission`; see
  [Reviewed draft pull requests](#reviewed-draft-pull-requests). **Allow** for replies never
  covers them.
- After a confirmed send, workspace chat shows a one-line **Outbox** link
  instead of the reply text, without starting a model turn. In the browser,
  only an owner can open the exact send from that receipt; its text stays out
  of the shared transcript. If the chat does not exist yet, the receipt waits
  for its first open. Other thread observers receive the sent text as read-only
  context because connector self-echo filtering hides it from the Inbox.
  Resubscribing after an unsubscribe does not restore unread Inbox or Outbox
  copies from the earlier subscription. Repeating Subscribe while already
  subscribed leaves it unchanged. If the Inbox store cannot be read, unread
  Inbox and Outbox copies and their wakes stay queued for retry.
- **Public reply guidance** (`outbox.reply_guidance`, up to 4000 characters)
  is owner text for every session that stages replies on the connection, such
  as tone, signature, or topics to avoid. It reaches the responsible session
  with its Inbox mail. If the transcript shows that the model has not yet
  received the current guidance, Outbox stages no reply and supplies the
  current text or a withdrawal notice as context for the next model response.
  Calls from the same model response all remain blocked. The owner's own edit
  in the Emacs form or browser settings applies directly. A chat
  proposes a change by editing the connection file. It stays pending until the
  owner accepts it and never rides along with a narrowing.
  Guidance never changes the reply ceiling.
- An uncertain send is never retried automatically. The connector checks
  the same thread for its hidden send marker; if delivery is still unknown,
  inspect the original thread and Outbox before starting a new send. Use
  `M-x niwa-workspace-outbox-review` to find revoked, unknown, and not-sent
  records by status and destination and read the original text.

### Reviewed draft pull requests

A connection whose connector announces `can_publish`, `publish_repository`
and `publish_base` can open one kind of outward change: a **draft** pull
request. The responsible session calls `outbox` with `operation: "pull_request"`,
the `thread` link from mail or a stored thread, the `niwa/…` branch in its checkout
(`branch`), `title`, `body` and its test report (`tests`). For an update, pass
the earlier `publication_id` as `update_of` instead of `branch`.
Niwa itself reads the checkout (never through a shell): it resolves the base
and head commits, requires no tracked changes, computes the diff and writes an
immutable `git bundle`. The destination comes from the connector, never the
model. Nothing is sent.

`M-x niwa-publication-review` shows the destination, commits, full diff, the
session's test report (labelled as not run or verified by Niwa) and the exact
wording. **Reject** records the decision and never contacts a publisher.
**Approve** is bound to a hash of the exact request, expires after
`niwa-publication-approval-max-age`, and is rechecked at publish time against
the connection's grant epoch, the thread's binding and the bundle. The
GitHub publisher, not the session or feed connector, obtains the write token. An uncertain outcome
is `unknown` and is never retried; check the repository before staging again.
A confirmed publication stores a receipt, tells the owner and binds the new
pull request thread to the same task, so review comments return there. A
follow-up commit on the same branch is staged with `update_of`, shown as a
fast-forward from the published head, and needs its own approval. The review
names the original PR number; the update's title and body are notes for the
reviewer, not edits to the PR. Only the commits are pushed. Merging stays with
a human.

**Allow for draft pull requests.** `outbox.publish_permission` is `reviewed`
(the default and the value for browser-onboarded GitHub connections) or
`allow`. It is separate from the reply ceiling, covers only draft pull requests
and their updates on that branch, and never allows a merge. Only the host owner
can set it: it is not an admission field, so a workspace owner without host
authority cannot save it, and widening it waits for the owner's acceptance like a
wider reply permission. Under `allow`, staging approves the request through the
same `niwa-publication-approve` an owner's approval uses, as a standing grant
(`:approver` is `(:standing allow)`), not as a person, and then publishes it.
Every check stays: the exact request hash, the checkout and binding generation,
staleness, the thread's binding, the grant epoch, the bundle and one send. The
setting is read when approving and again when sending, so switching back to
`reviewed` stops an approved request that has not been sent. Narrowing shares
the connection's grant epoch with replies, so it also invalidates replies staged
but not yet sent. Switching back to `reviewed` does not stop a draft pull
request whose push has already started. While `allow` is on, only the host owner
can change who is admitted. A request that Allow cannot approve stays pending
for the owner. The publication review and the receipt show that it was sent
under Allow.

#### Where GitHub credentials are trusted

The GitHub helpers run as Niwa's user, so the AI can read the App key and any
token. Watching stays read-only, and an approved reply or draft pull request
gets a short-lived token for that one action, with revocation attempted on a
best-effort basis. The deployment is the trust boundary; see
[permissions](permissions.md) and the [micro-VM item in the
backlog](backlog.md) for the planned fix.

## Connector packages and wire protocol

A package has a `niwa-connector.json` with `name`, `version`, `protocol: 1`,
`command` (an argument array), `settings` (a relative JSON description), and
`provides` (`inbox`, `outbox`, or both). Packages live under the Niwa user
directory in `connectors/`, separate from harness plugins. The shipped
settings descriptions are examples of typed fields, defaults, source-identity
fields, secret metadata, credential destinations, and the Inbox/Outbox policy
fields. The connector does not receive the Niwa rules or reply ceiling.

An Inbox package may narrow local thread operations with `inbox_actions`.
Omitting the field means the full default object:

```json
{"bind":true,"hand_back":240,"subscribe":"router","unsubscribe":true}
```

In an explicit object, omit a key to disable that action. `hand_back` limits
the reason to 1–240 characters at most; `subscribe` can be `"self"` to
exclude selecting another subscriber or `"router"` to allow that input on a
current offer. Unknown actions and invalid limits invalidate the manifest.
Niwa checks the running package or, when stopped, the locally installed
package. A missing or invalid package offers no actions. This contract grants
no authority and adds no wire requests.

An Outbox package names its operations in `outbox_actions`. read
`workspace://connections/NAME` for the exact names and inputs. For example,
this connector accepts `operation: "comment"`, not `operation: "reply"`:

```json
{"comment":{"effect":"reply","inputs":{"event_ref":"string","text":4000}}}
```

Declare at most one operation per supported effect. The inputs are exact:

- `reply` requires `event_ref` and `text` as nonblank strings. In place of
  `"string"` for `text`, a positive integer limits its character count. To
  allow private drafts, also declare `"keep_as_draft":"optional_boolean"`.
- `pull_request` requires the connector field `thread_id` (Niwa derives it
  from the model’s `thread` link), `title`, `body` and `tests` as nonblank
  strings. For creation only declare `"branch":"string"`. To support updates,
  declare both `branch` and `update_of` as `"one_of"`; supply exactly one.

Omitted operations are unavailable. Unknown effects or extra fields invalidate
the manifest. Refresh installed packages with the new manifest before use.
Niwa checks the running package (installed copy if stopped) at staging and
the sender again before delivery. This can only narrow policy, never grant it.
Replace `StageReply` and `StagePullRequest` calls with the respective `outbox`
operations above. Saved calls keep their original names and are not replayed.

Run the command in the package directory. Exchange one JSON object per line
on standard input/output; log diagnostics to stderr. Do not write credential
values to the wire or logs. Closing stdin stops a process. After a process
exit, Niwa starts a new process with backoff and configures it again.

An Inbox package can declare one optional `notice_watch` object in its
manifest. All four fields are nonempty strings: `label` names the numbered
thread in the prompt, `enabled_setting` names a provider setting that must be
`true` in the accepted connection, `thread_prefix` is prepended to the decimal
thread number, and `event_kind` matches the event's `facts.kind` exactly. Niwa
records a thread-local, one-shot owner notice; the watch does not admit work or
grant reply authority.

| Direction | Message fields |
|---|---|
| Connector → Niwa | `ready` |
| Niwa → Connector | `configure {connection, values, state_dir, probe?}` |
| Connector → Niwa | `configured {ok, account?, can_read?, can_post?, can_fetch?, can_review?, inbox_views?, error?, retryable?, retry_in?}` |
| Connector → Niwa | Optional `poll_health {ok}` on the first poll and when health changes; GitHub reports false while any feed is incomplete and null when no feeds are enabled, without changing `can_read` or granting access |
| Connector → Niwa | `event {event_id, thread_id?, facts}` |
| Niwa → Connector | `ack {event_id}` |
| Niwa → Connector | Optional `fetch {request_id, event_id}` or `fetch {request_id, thread_id}` |
| Connector → Niwa | Optional `fetch_result {request_id, event_id, body?}` or `fetch_result {request_id, thread_id, body?}` |
| Niwa → Connector | `send {send_id, thread_id, text, in_reply_to?}` or `status {send_id}` |
| Connector → Niwa | `send_result {send_id, state, remote_id?, url?, error?}` |
| Niwa → Connector | Optional `publish {send_id, repository, base_branch, base_sha, branch, head_sha, tree_sha, expected_remote_head, title, body, draft: true, bundle_path, bundle_sha256}`; `configured` then also carries `can_publish`, `publish_repository`, `publish_base` |
| Connector → Niwa | `publish_result {send_id, state, remote_id?, url?, head_sha?, thread_id?, error?}`; `sent` needs `remote_id` (the PR number) and `head_sha` equal to the request's |

Every object has a `type` property. Facts are flat scalars, for example
`author_id`, `author_login`, `author_allowed`, `mentions_agent`, `kind`,
`body`, `url`. The optional `referenced_comment_body` and
`referenced_comment_url` strings add one same-thread quote to the recipient's
context; they do not grant admission. Use stable IDs scoped to the
connection; resend unacknowledged
events with the same IDs. Niwa acknowledges durably decided events, including
duplicates and no-matches. Persist outstanding events before advancing scan
progress so one unacknowledged event cannot stall other intake.

Advertise `can_fetch: true` only if the connector can look up an event body
by its stable ID, including after ack. Echo both IDs in `fetch_result`; omit
`body` if the event or body is unavailable. Fetch reads only from the
configured source. It does not change the cursor, pending events, or sends.

`can_review: true` signals thread fetch support. For PR/MR review, echo the request
and thread IDs. Omit `body` unless the configured repository, thread and full
revisions match. Include the verified revisions even if the diff is unavailable;
pin patches to those revisions and mark omissions or truncation. Limit the entire
review to 32,000 characters. For task mail, send flat `review_thread` and optional
`review_location` facts, separate from the author's `body` and mention checks.

To expose named views, include an `inbox_views` array in a successful
`configured` reply. For example:

```json
[
  {"name":"body", "target":"event_id", "kinds":["opened","comment"], "surfaces":["issue","mr"]},
  {"name":"review", "target":"thread_id", "thread_prefix":"mr:"}
]
```

Use one descriptor per supported fetch target. `name` follows connector
name rules. For `event_id`, optional `kinds` and `surfaces` arrays match
stored event facts exactly. For `thread_id`, optional `thread_prefix`
matches the raw thread ID. All supplied conditions must match. Unknown
fields, malformed conditions or duplicate targets suppress that view.
The connector must also declare Inbox, `can_read` and the corresponding
fetch capability. Niwa supplies the receipt or thread ID, not arbitrary
arguments from the link. Capability flags alone expose no view. With no
declarations only stored records remain readable. The same rules apply to
any connector; names and applicability come from its declarations, not a
provider list or a guessed URL.

With `probe: true`, report fresh preflight in `configured` and exit without
polling or posting. For preflight, set `can_read` to `true` only for verified feed access,
`false` for a known refusal, and `null` or omit it when feed access was not
verified. A successful account or repository check alone is not a feed read.
A regular child may recover from `retryable: true` by
sending another `configured`. Set `retry_in` to the delay in seconds if
waiting for a provider limit; Niwa allows that delay before the usual
30-second configuration timeout (up to 24 hours of delay).

Use `sent`, `not_sent`, `gone`, or `unknown` for a send or status response.
`not_sent` means the connector knows the provider did not accept the write;
its `error` may be a fixed owner-facing reason, such as a locked thread.
`gone` is permanent and requires confirmed deletion; `unknown` is not proof
of failure.
Persist send intent before posting. Embed a marker in the remote post, search
the thread for it when reconciling, and never retry an uncertain intent.

## One delivering Emacs per workspace

Only the process that holds the workspace writer claim starts connectors,
changes Inbox bindings, subscriptions or dispatch receipts, or delivers
replies. A second Emacs leaves sends staged and Inbox mail unread. The claim
lasts as long as the holder is alive; a paused host does not lose it. A
proven-dead host can be replaced, but any send already started must be
reconciled, not resent.

Supported: every host uses one Linux kernel and PID namespace, the same
user, and a local `.niwa/` store. A remote or inconclusive claim holds
delivery. Niwa offers no override; only independent proof that the old
sender cannot act could justify clearing its claim.
