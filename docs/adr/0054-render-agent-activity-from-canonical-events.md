# Render agent activity from canonical events

Status: accepted

Niwa renders compact agent activity rows from canonical tool and lifecycle
events: `Started PATH`, `send-message: PATH`,
`interrupt-turn: PATH`, and `Waiting for agents`. send-message render-data names
its disposition: `message queued`, `started`, or `waiting for a slot`.
Settled `wait-for-mail` calls render
`wait-for-mail: agents (OUTCOME)`; consecutive visible waits retain the final row
with a count. Canonical events remain unchanged, and UI code does not maintain
an independent activity state that can diverge from agent turns, mailbox
delivery, or tool settlement.
