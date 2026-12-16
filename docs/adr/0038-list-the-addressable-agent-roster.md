# List the addressable agent roster

Status: accepted

Read `sessions://current/agents/` for the caller's live tree, including
`/root`, sorted by canonical path. Glob matches paths; Grep searches activity
rows. Each row gives the path, role, target-native working directory, any
start delay and current activity (`starting`, `running`, `waiting`,
`permission-blocked`,
`interaction-blocked`, or `idle`), plus
`quiet_seconds` for a non-root agent
in an active turn: whole seconds since its last tool call or streamed model
output, or since the turn started. Only the owning session gets links to
retained results. The list excludes opaque IDs, parent fields
already encoded by the path, transcript or final-response content, and
last-turn outcomes already delivered through the mailbox. Listing reflects
addressable identities rather than runtime residency.

At `sessions://` the addressable identities are workspace root sessions,
not retained agents. The roster exposes stable addresses, titles, host-local
state (`idle`, `busy`, or `closed`) and available activity markers (checkpoint
age, outcome, origin and last user time). Session addresses route mail
between existing roots without delegation or a new conversation service.
The workspace is the boundary, not the sessions directory: saved metadata
must match the workspace's durable identity and native root on its execution
host. Reject stores outside the workspace's filesystem domain (including any
TRAMP hops) before reading them. Compare the saved incarnation against the
caller's target for both local and remote sessions: the storage host alone
does not identify the execution host. Read only the published metadata to
make this comparison before listing a root or restoring it for mail. If the
incarnation changed, a manual resume must reconcile it first. An incomplete
read reports only a count of unreadable entries, without their identities.
Mail from roots never grants transcript access or execution under the other
session's identity.

## Decision history

**December 2026: share admission with session discovery.** `sessions://`
projects the same roots for inspection, with the caller's Inbox restrictions.
An exact link rechecks visibility. The live root takes precedence over its
saved row; a closed row describes saved progress, not liveness elsewhere.
Discovery never exercises the mail path's ability to wake a recipient.

**December 2026: separate activity from results.** `sessions://SID/agents/`
replaced the tree scope of `ListAgents` and `sessions://` replaced its
workspace scope. A shared tree lets filters, delay and quiet time describe
the same agents as messaging and waiting. Peers get live activity links;
only the owner gets result links. Neither observation grants control.

**December 2026: add a liveness signal.** Turns in a twenty-agent tree stopped
silently while the roster still read `running`, so stalls surfaced only after
40–90 minutes. `quiet_seconds` makes a stall visible in minutes without exposing
transcript content.
