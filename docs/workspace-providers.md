# Workspace provider connections

Niwa connects the workspace Inbox and Outbox to code forges through separate
connector processes. GitHub watches a repository for issues, pull requests,
and optional Discussions. GitLab watches a project's issues and merge requests.
See the [GitHub guide](../connectors/github/README.md) or
[GitLab guide](../connectors/gitlab/README.md) for credentials and limitations.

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
enabled connections. Pause before `M-x niwa-connector-update`; an update
replaces the package snapshot and may run different code on resume. Remove
connections before removing their package. Removing a connection releases its
routes, keeps its history and unsent drafts, and retires its name. Use a new
name for a different source; Niwa never retargets old input or sends.

**Credential isolation:** a connector reads its own credential; Niwa does not
read or store it. GitHub uses `GITHUB_TOKEN` or `gh auth token`; GitLab uses
`GITLAB_TOKEN`. With an ordinary process on the same host, admitted work
with shell access can still read `GITHUB_TOKEN`, the `gh` credential, or
`GITLAB_TOKEN` if its account has access. For actual isolation, run the
connector under a separate account or container using a wrapped manifest
command, with only the connector credential and per-connection state mounted
there. The wrapper must preserve stdin and stdout. Keep secrets out of
connection JSON and manifest command arguments.

### Migrating from the pinned GitHub issue adapter

Remove `niwa-github-connections` from your init file and replace the old
`niwa-github-*` commands with the connector installation and connection above.
Use a fresh name. The new connection watches from now; old receipts, bindings
and drafts do not migrate or authorize new sends. Inspect old drafts before
staging a new reply. A bound PR produces an owner notice when it merges.
To watch one PR without binding a task, run `M-x niwa-connections-watch-pr-merge`
and choose the GitHub connection and PR number. This works for private PRs
in the connected repository when pull request intake is enabled. It watches
for a future merge; it does not look up past merges.

## Read and reply authority

In workspace chat, ask Niwa to investigate a thread already seen by the Inbox.
Delegate can look up the thread by title or URL in recent receipts and pass
its exact connection and thread ID. Later qualifying follow-ups go to that
same task even without another mention. Niwa does not infer a binding from
assignment text. For GitHub issue and PR comments, a known same-thread
`#issuecomment-N` reference can add the referenced text and URL as context.

To assign an existing thread yourself, open **Inbox threads** on the
connection and choose **Delegate this thread** on an item without a task.
If the thread has no receipt yet, choose **Delegate for a thread** and enter
its connector ID: `issue:7`, `pr:7` or `discussion:7` on GitHub, and
`issue:7` or `mr:7` on GitLab. The owner types the assignment; Niwa binds the
saved task before dispatching it. Future matching follow-ups reach that task,
including a later mention. Binding alone grants only **Draft only** replies.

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
same thread wait in order. Niwa can drain offers from a live connector. After
reconnect it waits for fresh offers because author admission may have
changed. It drops held facts when it decides the receipt.

### Admission and recovery

Each reservation, Router offer, binding, and staged mail names its event and
the thread generation under which it was admitted. Close and release advance
that generation. A match against the current generation permits the next
check; it does not replace checking the current offer and rules.

| State | Event | Next state and generation check |
|---|---|---|
| Fresh or reserved | Live offer or replay | Apply the same rules. Reuse an earlier start binding only if its event and admitted generation match the reservation; it is not a follow-up. |
| Router offered | Delegate or resume launch | Bind only if the offer's generation still matches, including after launch. A stale offer cannot bind. |
| Staged | Publish | Commit only for the current event and generation. If they changed, discard the staged mail and reassess admission. |
| Pending recheck (TRAMP) | Publish returns or session reopens | A saved copy is not admission. Keep it unclaimable until the current generation and admission are checked; durably retract it if refused. |
| Eligible mail | Settle, wake, or acknowledge | Compare the event and generation again. A mismatch returns to admission, not delivery. |
| Any unfinished state | Close or release | Advance the generation. Old offers and mail cannot dispatch under the new generation. |
| Already settled | Duplicate offer | Acknowledge the saved outcome without reauthorizing mail or starting work. |

With a local workspace store and a TRAMP sessions directory, an interruption
can leave a pending copy on disk. A worker cannot claim that copy while the
recheck is pending. This does not cancel a turn that already took up mail.

### Route new threads through workspace chat

Add `"on_new_thread": "ask_router"` to the connection's **Inbox** JSON to
send an admitted, unbound thread to the workspace chat instead of starting a
task directly. The default, `start_task`, keeps direct routing. A pending
thread gets one routing mail; later admitted events on it share that decision.
If the lead event loses admission, another eligible event on that thread can
take its place. Router mail stays pending without waking a Plan or capped chat.
The chat can start or bind a task with **Delegate**, or leave the thread
unassigned. If a turn with Router authority completes without a decision,
Niwa records **Router declined**. It acknowledges the events only after
recording a decision, and only records a start as routed once the assignment
is durable. Workspace chat can show forge text to anyone you share it with.

A responsible task can use **Delegate hand_back** to release its binding with
a reason. Workspace chat gets the reason, and the next qualifying event
follows `on_new_thread` again. Neither routing nor handing back a thread
authorizes a forge reply.

### Look up an Inbox event or thread

Use the **InboxLookup** specialist with the connection name and an event or
thread ID. The workspace chat can read all its receipts. Other sessions can
read threads they are responsible for or subscribe to. A thread lookup shows
its binding, subscribers and up to 50 recent events with one-line summaries.

An event lookup shows the receipt status and stored facts. With `include_body`,
the tool asks a capable, running connector for the current provider body. If
the connector cannot fetch it, the tool still returns the stored facts. Lookup
does not reuse bodies held for pending admission or cache a fetched body in the
Inbox. A fetched body appears in the requesting conversation as a normal tool
result. Lookup does not grant posting authority.

### Reply and execution boundaries

To follow a bound thread without taking responsibility, choose **Subscribe a
session** in **Inbox threads**, or use Delegate's `subscribe` action from
the session itself with the exact `connection` and `thread_id`. The session
receives new admitted events as read-only context, not assignments. It can
send a private finding with `SendMessage` to the responsible `session:` address
in the mail, but cannot use `StageReply` for that event. Delegate's
`unsubscribe` action stops delivery to the calling session. Releasing the
binding ends its subscriptions; a later binding starts with none.
An attempted delivery does not consume unread context. Replay reoffers it
unless the receiving session saved the receipt. Observer context, like
session mail, is [delivered at least once](adr/0097-store-durable-sessions-with-their-execution-target.md):
after a crash, an observer may see an event twice if the engine received it
before the receipt was saved. If the saved-session catalog cannot be read,
the Inbox keeps the subscription and waits for a source retry before
acknowledging a pending copy.

- Admitted input runs like the owner's prompts. It has the deployment's
  access to files, shell, network, and live Lisp. Connect only inputs you
  trust with that access. See [Tool execution and access](permissions.md).
- Before an unread input is dispatched, the Inbox checks the original
  recipient, binding generation, and current admission again. Changed
  admission or a released binding holds that input rather than retargeting it.
  This does not cancel a running turn or hold unrelated owner reports.
- The reply ceiling starts at **Draft only**. **Reviewed** requires approval
  of the exact text and thread. **Allow** is a standing grant to send staged
  replies to their bound thread. A tool result or internal report does not
  authorize a post. The forge controls who can see that thread. A task may
  use StageReply's `keep_as_draft` to keep its text private even under **Allow**.
- An uncertain send is never retried automatically. The connector checks
  the same thread for its hidden send marker; if delivery is still unknown,
  inspect the original thread and Outbox before starting a new send. Use
  `M-x niwa-workspace-outbox-review` to find revoked, unknown, and not-sent
  records by status and destination and read the original text.

## Connector packages and wire protocol

A package has a `niwa-connector.json` with `name`, `version`, `protocol: 1`,
`command` (an argument array), `settings` (a relative JSON description), and
`provides` (`inbox`, `outbox`, or both). Packages live under the Niwa user
directory in `connectors/`, separate from harness plugins. The shipped
settings descriptions are examples of typed fields, defaults, source-identity
fields, secret metadata, and the Inbox/Outbox policy fields. The connector
does not receive the Niwa rules or reply ceiling.

Run the command in the package directory. Exchange one JSON object per line
on standard input/output; log diagnostics to stderr. Do not write credential
values to the wire or logs. Closing stdin stops a process. After a process
exit, Niwa starts a new process with backoff and configures it again.

| Direction | Message fields |
|---|---|
| Connector → Niwa | `ready` |
| Niwa → Connector | `configure {connection, values, state_dir, probe?}` |
| Connector → Niwa | `configured {ok, account?, can_read?, can_post?, can_fetch?, error?, retryable?, retry_in?}` |
| Connector → Niwa | `event {event_id, thread_id?, facts}` |
| Niwa → Connector | `ack {event_id}` |
| Niwa → Connector | Optional `fetch {request_id, event_id}` |
| Connector → Niwa | Optional `fetch_result {request_id, event_id, body?}` |
| Niwa → Connector | `send {send_id, thread_id, text, in_reply_to?}` or `status {send_id}` |
| Connector → Niwa | `send_result {send_id, state, remote_id?, url?, error?}` |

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

With `probe: true`, report fresh preflight in `configured` and exit without
polling or posting. A regular child may recover from `retryable: true` by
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
