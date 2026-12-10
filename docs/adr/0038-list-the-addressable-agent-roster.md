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
must name the workspace's durable identity and native root. Mail never
grants transcript access or execution under the other session's identity.
