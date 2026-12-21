# Limit active agent turns per session tree

Status: accepted. Incorporates ADR 0055.

## Current decision

One root-session setting bounds active non-root turns across the entire agent
tree, regardless of depth. It defaults to ten and descendants cannot override
it. A turn holds capacity through waiting and human interactions; settlement
releases it. Retained idle identities consume no slot.

`agent-start` reserves capacity before publishing a child. send-message reserves a slot
to start an idle non-root target; messaging an active target needs no new slot.
At capacity, mail remains queued and starts the recipient when a slot frees.
Settlement, preparation cancellation, and failed-start rollback reoffer queued
work after releasing capacity.
Idle-root wakes do not consume tree capacity;
see [ADR 0035](0035-separate-agent-messages-from-follow-up-work.md).

A second, process-wide gate sits in front of the tree bound. Every tree and
every unattended worker session shares one Emacs event loop, so while recent
event-loop stalls reach 10 s per minute, new non-root turns (spawns and mail
starts) and background root turns wait. The gate reopens after a minute at no
more than 3 s per minute. Waiters are never dropped: each starts once on
reopening or after five minutes at most. Root user turns and waking agent
reports (`MAIL` or `RESULT` from a child) to an attended Emacs chat bypass
this gate. Returning to the chat reoffers a waiting report. A bypass admits
only waking child reports and explicit user steering. The same turn exclusions
apply to `wait-for-mail` and prompt delivery, including mid-turn arrivals.
A queued schedule or other wake keeps its original lag deadline. At expiry
its grant admits the whole mailbox before considering a report-only turn.
Other wake holds still apply.
`niwa-admission-lag-gate` disables it.

## Rationale and consequences

One shared active-turn bound limits concurrent work without confusing runtime
cost with retained identity. Separate depth/total-agent limits, an unlimited
mode, capacity spawn queues, and residency eviction are not part of this design:
a spawn into a full tree still fails at once.
Waiting still holds a slot, so delegators must account for the tree's capacity.

A per-tree count cannot see load from other trees, and stalls, not turn counts,
are what the user feels. The lag gate therefore reads heartbeat delays already
measured by telemetry instead of a turn count. Its thresholds are internal
constants; only the on/off option is user-facing. It holds a spawn's tool call
open for at most five minutes, well below the MCP client idle timeout, and the
wait cap trades lag relief for guaranteed progress.

## Decision history

**December 2026: admit agent reports to watched chats.** Treating every
report as background work left a user waiting up to five minutes for an
answer already available in the root mailbox. Use the same window and
frame attention test as chat rendering, not merely a live session buffer.

**December 2026: delay new background work while Emacs lags.** Two weekly
sweeps with many concurrent trees showed stalls of up to 17 s and, on
2026-12-01, fail-closed hook timeouts during a cluster of CPU-bound stalls.
The user asked for workspace-wide admission by lag that queues instead of
dropping. The tree bound stays unchanged.

**October 2026: queue retained-agent work at capacity.** Merging FollowupAgent
into SendMessage removed the idle-follow-up capacity error. Existing mailbox
records retain deferred work; settlement reoffers wakes without a separate
admission queue. ADR 0035 records the stranded-mail evidence for this change.

**October 2026: raise the default from three to ten non-root turns.** The
user requested more room for parallel work and nested delegation. Inspection
confirmed that admission and persistence already support arbitrary positive
capacities; the previous value had no documented technical constraint or
measurement behind it. The root is excluded, allowing eleven active agents
in total. Existing sessions retain their persisted capacity.

**ADR 0029 established the tree-wide bound; ADR 0055 clarified idle follow-up
admission.** Treating every follow-up as a new turn would reject useful steering
when the tree was full. Active steering therefore keeps its existing slot;
idle activation uses the same capacity boundary as a new spawn. These records
express one admission decision and are consolidated here.
