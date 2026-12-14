# Open the browser without sharing

Status: accepted. Amends [ADR 0099](0099-project-live-collaboration-from-host-authoritative-state.md)
and [ADR 0114](0114-tie-collaboration-room-lifetime-to-host-share.md).

## Current decision

Opening a session or editing a whiteboard on the Emacs machine should not
require publishing a relay room. A second viewer or a second session room
would duplicate projection, edit delivery and interaction handling. Instead
the session has one host room with independently revocable sub-transports:

```text
Local viewer  ── loopback ── local grant ─┐
                                          ├─ one room, one session
Other devices ── relay ───── relay grant ─┘
```

Each path gets a random room ID, key and tokens. The transport distinguishes
peers by path as well as connection. Loopback is not proof of authority:
local peers use the same sealed protocol and host admission checks. Emacs
opens an owner link. New sessions, forks and handoffs stay on the originating
path; local access grants no lobby, invitations, sharing controls or Web Push.
Queued input cannot switch grants when one ends.

`niwa-browser-server.el` serves only packaged viewer assets and accepts
`websocket.el` connections on one ephemeral `127.0.0.1` listener. It checks
Host and WebSocket Origin against that listener. This needs no Node server,
Go relay or additional HTTP package. Both servers isolate scripted artifacts
in a [sandboxed frame](../collaboration.md#artifact-viewing) rather than
permitting inline scripts in the viewer that holds the credentials.

## Consequences

The last local session closes the listener. Restarting changes the browser
origin and room identity: pending browser-only drafts cannot be recovered
there. The host's committed edits survive. [Browser collaboration](../collaboration.md#open-locally)
describes the commands and recovery boundary.
