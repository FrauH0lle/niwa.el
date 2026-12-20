# Wait for agents explicitly

Status: accepted. Incorporates ADR 0044.

## Current decision

wait-for-mail suspends its ordinary asynchronous callback until queued or arriving
mail, user input, or timeout releases it. It
names no target, polls no provider, and spends no extra model turn while waiting.
Its turn stays active and holds capacity. The result describes the wake-up;
mail contents arrive through the separate conversation delivery path.

Release the transient wait registration and its timer before invoking its
callback. A callback can synchronously wait again, or fail after a transport
reconnect; neither may retain the old registration or clear a successor.
Callback failure does not consume mail. Durable mailbox delivery, not retention
of the callback, protects unread messages, and a later wait sees them immediately.

A caller need not wait. The root may end its turn while its descendants
continue; their RESULTs wake it. A non-root caller's answered turn stays
unsettled while a direct child is active and continues on its RESULT
([ADR 0035](0035-separate-agent-messages-from-follow-up-work.md)). A non-root
agent has finished once its spawn parent consumes its terminal RESULT and no
waking mail is queued for it. Its still-running descendants then end; their
interrupted RESULTs are committed without waking, so the finished agent stays
idle. The root is exempt. The cleanup is bound to that agent's latest
settlement RESULT, and committed mail still awaiting its wake mark counts as
waking. Both are runtime state: after a restart a RESULT consumed from before it,
or restored unread mail, leaves descendants running, which session recovery
already settles as interrupted ([ADR 0061](0061-recover-abandoned-agent-turns-as-interrupted.md)).

The default timeout is 30,000 milliseconds. Numeric values are normalized within
10,000–3,600,000 milliseconds; unrepairable values are rejected. A timeout is a
successful outcome, after which the caller may work or wait again. A MAIL wake-up
does not prove sender completion; RESULT identifies terminal settlement.

## Rationale and consequences

Explicit waiting lets the caller choose whether it needs another result within
the current request. Ending the turn instead needs no timeout and is the default
for long waits. A finished non-root agent leaves no running descendants behind.
Delegators receive wait-for-mail with their control bundle; communicating leaves
do not. A bounded successful timeout prevents a missed notification from parking
a turn indefinitely without claiming the delegated task failed.

## Decision history

**December 2026: a non-root turn waits for its children.** A child that ended
its turn while its own children ran published an early RESULT; once its parent
consumed it, those children were stopped, and their later RESULTs would have
started a second turn with a second RESULT. The user chose to let an answered
child turn wait for its active direct children and continue on their results,
as it already did for its commands, so that ending a turn is safe for every
agent. Tool guidance now prefers ending the turn over `wait-for-mail`.

**December 2026: a finished agent ends its descendants.** A nested reviewer
stayed `running` for about eleven hours after its parent had reported, holding
the sleep inhibitor; a later case ran three hours, and interrupting it woke the
finished parent again. The user chose to end a non-root agent's descendants once
its parent has consumed its final result and nothing will wake it, keeping the
idle wait for helpers' RESULTs before that point and exempting the root.

**ADR 0036 replaced implicit BWAIT parking** and its injected FSM state,
terminal interception, and watchdog machinery with the ordinary async tool path.
**ADR 0044 added bounded successful timeouts** to that same waiting decision.
The original phrase “completion from any agent” means a result actually addressed
to this recipient; WaitAgent does not subscribe to every tree event or broadcast
another parent's child results.

The August 2026 durable-settlement tests retained failed waiter callbacks so
notification failure could be retried. Reconnect failures showed that a dead
callback instead prevented every later wait with "Agent is already waiting".
Retiring callbacks before delivery preserves the durable unread mail while
allowing a fresh callback to observe it, and also fixes synchronous reentry.
