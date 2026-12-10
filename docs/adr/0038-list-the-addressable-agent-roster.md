# List the addressable agent roster

Status: accepted

By default, `ListAgents` returns every retained agent in the current root session tree,
including `/root`, sorted by canonical path and optionally filtered by path
prefix. Each entry contains only `path`, `role`, and exact current activity
status (`starting`, `running`, `waiting`, `permission-blocked`,
`interaction-blocked`, or `idle`). It excludes opaque IDs, parent fields
already encoded by the path, transcript or final-response content, and
last-turn outcomes already delivered through the mailbox. Listing reflects
addressable identities rather than runtime residency.

With `scope: "workspace"`, the addressable identities are root sessions,
not retained agents. The roster exposes only stable addresses, titles, and
host-local state (`idle`, `busy`, or `closed`). Session addresses route mail
between existing roots without delegation or a new conversation service.
The workspace is the boundary, not the sessions directory: saved metadata
must match the workspace's durable identity and native root on its execution
host. Compare the saved session directory's filesystem domain (including any
TRAMP hops) and the saved remote target incarnation before a background
restore. If the incarnation changed, a manual resume must reconcile it first.
An incomplete read reports
only a count of unreadable entries, without their identities. Mail from roots
never grants transcript access or execution under the other session's identity.
