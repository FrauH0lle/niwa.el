# Tie collaboration room lifetime to the host share

Status: accepted

Supersedes the host TTL and relay maximum-age decisions in ADR 0099.

## Current decision

A session room lasts while it has local access or a relay share. Each grant
ends independently ([ADR 0141](0141-open-the-browser-without-sharing.md));
closing the last tears down the room. Both end when the owning
session or data buffer ends, the host hands its work to a successor session
(such as a Worktree plan fork, whose own room then starts with fresh
credentials), or Emacs exits. Temporary network loss does not
end the share; the host transport reconnects and guests may rejoin with the
same bearer link. Starting a later share after teardown generates fresh
credentials.

A queued browser prompt is checked against its original grant and writable
tier again before delivery, after prompt preparation. If it came through an
invitation, that grant must still cover the workspace and tier. Losing the browser or
relay connection does not withdraw that grant. Revocation holds its unsent
prompts for the owner in Pending Inputs; a new room does not pick them up or
echo them back. Room prompts stay follow-ups rather than being converted to
steering, which has no room check. A fresh prompt on a current link can still
run. The hold does not cancel a running turn or prevent an independent owner
report from arriving.

Stopping or replacing a pending dial detaches its callbacks immediately and
retires its socket once network setup settles. Logical share teardown never
waits for asynchronous DNS cancellation; authentication reuses the same socket
cleanup helper.

The relay likewise imposes no absolute room age. It retains a room only while
its host connection is live, garbage-collects it immediately on disconnect,
and uses WebSocket keepalive to detect dead peers. The host sends its own
periodic WebSocket ping and requires inbound bytes within a liveness window,
so a connection that died silently, after a suspend or a network change, is
dropped and redialed while guests are still retrying. Relay pings and pongs
are answered or consumed inside websocket.el and do not notify the host
application, so the host observes them at its connection's process filter.

A workspace lobby is a deliberate exception. Its purpose is a
bookmark that survives restarts, which a share-scoped credential cannot be,
so its credentials persist in the workspace state directory. Its lifetime is
the user's intent rather than one Emacs process: a lobby runs until it is
stopped, its workspace root is recorded in the user directory while it runs,
and an Emacs exit leaves that record, so the next `niwa-install` restarts
the lobby on the same relay room. Stopping the lobby removes the record.
Rotating the credentials, not stopping the lobby, is its revocation
operation. Full and owner lobby Push subscriptions follow that credential
lifetime: the host replays private routing records after restart and drops
them on rotation. Session room subscriptions stay in memory. Saved-intent
inspection loads only lobby and workspace foundations;
starting a recorded lobby loads guest, artifact, file, editing, and transport
implementations. An absent, empty, or malformed intent record starts none of
those features. This preserves startup timing, warning and retry behavior. The rooms a lobby opens follow the ordinary share lifecycle and
end with Emacs; the lobby hands out a fresh link to each one on request, so
they need no persistence of their own.

The optional host lobby also persists credentials separately from restart
intent. Stopping it must not turn a workspace owner into a host administrator.
Each labelled invitation has an independent relay room: a single room key
cannot revoke one holder while keeping all the others connected. The host
attaches an invitation's connection to each session it reaches, not to all
sessions in advance. Revocation removes the grant and its derived paths
before closing those connections. Primary lobby rotation does not rotate
independent invitations. The cost is a connection per active invitation in
each room reached, rather than a new identity system or a relay that reads
content.

## Consequences

Each session bearer stays valid for its grant's lifetime, even without guests.
Stopping local access does not revoke relay links or vice versa. Neither
operation removes saved artifacts or revokes separate artifact links.

A lobby link is a long-lived bearer: it stays valid across restarts and
periods without guests until rotated, and a lobby left running is live again
whenever niwa is installed, until it is explicitly stopped. A full or owner lobby link can open,
and an owner link create, sessions in that workspace, and a full link can
read, upload and remove the project's files
([ADR 0122](0122-let-full-links-change-project-files-directly.md)), so it
carries more standing authority than any single room link.

A named invitation to one session or one shared artifact is a direct grant
bound to that share's relay room. It follows the share, not the workspace: a
session grant is held in memory and ends when the session stops, is handed
on, restarts or is shared again; an artifact grant is stored without an owner
token and is restored with its share. A grant made for an earlier room never
reaches a later one. Rotating an artifact's links keeps its named invitations,
as rotating a lobby's primary links keeps labelled ones; revoking or deleting
the share ends them. Their connected guests receive one `revoked` and reopen.
Making rotation end them instead is a one-line change in
`niwa-collaboration-artifact-room-sharing`.

Shared whiteboards and documents follow the same access lifetime. Their
accepted content is durable session state and survives the room; ending a
share revokes browser access, not the host's original. Unsynchronized browser
drafts retain a recovery download but do not authorize writes into a later
share. See [ADR 0120](0120-edit-shared-content-through-the-session-host.md).

## Decision history

The original room ended with its relay share. That would now disconnect a
local editor when the host stopped sharing. Revocation therefore follows the
access path, not the lifetime of the shared projection.

Immediate dial cancellation froze a CI worker. A local stress loop stalled at
iteration 413 with a native stack in `gai_suspend`, the same Emacs DNS wait
already observed in authentication. Direct socket deletion was replaced with
shared nonblocking retirement: buffers and callbacks detach immediately, and
the socket is deleted after setup settles. Two thousand repeated dial/cancel
iterations pass after the change; deterministic regressions cover delayed setup
and setup settling while cleanup installs its sentinel.

The lobby exception was added when a phone needed one stable entry point to
a host's sessions. Every session room got a fresh link per share, and the
browser's stored room list held only links that died with their shares, so
there was no address to bookmark. Persisting one per-workspace credential
gave that address while every session room kept its share-scoped bearer.

The lobby first persisted only its credentials: a restarted Emacs could
recreate the same room, but only when someone ran `/collab lobby` again.
Nothing did so at startup, so after every restart the bookmark showed "Room
closed" until the user returned to the keyboard, which defeated the phone
entry point the lobby exists for. The running state is therefore recorded
too, as a list of workspace roots under `niwa-user-dir`, because startup
has no workspace from which to find per-workspace state. Session rooms were
not given the same treatment: their bearer is scoped to one share by design,
and the lobby already hands out fresh links to them.

Two real collaboration sessions ended while still in use because the
host-side one-hour timer measured absolute room age, not inactivity. An idle
timeout was considered, but passive reading produces no application traffic
and a connected browser tab is not reliable evidence of user attention. Any
activity rule would therefore either terminate a reader or let an abandoned
tab retain the room indefinitely.

The former maximum-age
sweep only forced a reconnect: the Emacs host automatically recreated the
same room, so the sweep neither bounded share lifetime nor revoked its bearer.

Keepalive has to run in both directions for the reconnect this lifecycle
relies on. websocket.el answers a relay ping inside its own filter and never
surfaces one, so the host cannot observe the relay's pings stopping: a
suspended machine woke with a socket its kernel still called open and a room
the relay had already collected, and the bearer link stayed dead until the
session happened to send something. The host therefore writes its own ping on
the same interval. The relay's side is closed by then, the peer answers with
a reset, and the redial re-creates the room -- which is what makes "temporary
network loss does not end the share" true of a suspend and not only of a blip
the host was awake for.

The ping alone relied on that reset. A network change leaves no peer to send
one: packets to the old address are dropped, and the kernel keeps
retransmitting for minutes before it reports the connection broken, while
browser guests give up after three. The host now also requires inbound bytes
at least every 45 seconds and pings every 15 seconds instead of 30,
so a healthy connection always has a recent pong. websocket.el consumes
pongs without a callback, so the host wraps its connection's process filter
to timestamp every read instead of patching the library. The window spans
several pings, and the host reads any input waiting in the socket before
judging, because Emacs runs due timers before reading output after a busy
spell. It also outlasts the relay's 40-second dead-host detection, so a
redial normally finds the room collected rather than meeting the relay's
second-host refusal.

The loading scan found that empty-state installation loaded the browser runtime
before checking whether any lobby was recorded. Those dependencies now load at
lobby startup; the persistent intent decision is unchanged.
