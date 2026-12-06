# Historical snapshot: event intake and restricted runs

Sources: the 2026-11-30 always-on design map, its glossary and authority
draft, and the PRDs and companion reports for **A: Report-only event
assignments** and **B: Restricted Claude Code/ACP**. This describes the
design at the time, not the workspace integration implementation. The
[index](README.md#which-branch-to-read) points to both branches' contracts.

## An event supplies evidence, not authority

The map separated three controls. **Unattended** says whether work can start
without the owner present. **Permission mode** governs tools within the
session. A **ceiling** caps the external effects an approved **mandate** may
authorize. Turning on unattended work or allowing more tools does not widen
the mandate. A model can reason within one; source text and model judgment
cannot grant one. Forwarded text keeps its original attribution.

| Boundary in Spec A | Responsibility |
| --- | --- |
| Source → gateway | Poll configured repositories, keep cursors, and emit bounded snapshots with event and author facts. The gateway is separate from the collaboration relay and does not decide which authors are trusted. |
| Gateway → durable inbox | Give each observed change a deduplication identity and a thread key. A repeat observation is not a second request to start work. |
| Inbox → dispatcher | Match stable author and event facts against owner-approved standing assignments. A comment trigger needs an eligible mention; quoted mentions and edits do not turn discussion into authority. Uncovered events can become suggestions, not unattended launches. |
| Dispatcher → fresh session | Record the launch before starting. Keep at most one active run for the thread; persist waiting events and what was consumed. Deliver the approved instructions and computed facts separately from untrusted event mail. |
| Run → owner | Report rather than write to the source. Store notices by workspace; a content-free wake only directs the authorized owner back to the relevant surface. |

The thread record mattered because intake could replay while the work was
still running or after a restart. Matching conflicts were meant to be
visible, not silently settled by an extra run. Timed schedules kept their own
wake path; the event assignment reused the standing-approval idea, not the
clock as an ingress transport.

## A tool list is not isolation

The design review separated write and network confinement from what a run
can **read**. An unattended run must not inherit the owner's broader readable
state or credentials. That restriction has to cover native tools, child
processes and delegated work, not just the first shell command. The spec
called for recording without launching when the available engine, preset,
or host could not enforce the boundary, rather than silently relaxing it.

Spec B extended the design to Claude Code via ACP. It proposed an isolated
adapter and a narrow model broker that holds the provider credential outside
the run, admits only a live run grant, and enforces a model and spending
limit. Its readiness check was meant to cover the actual adapter, broker,
and event-delivery path together. An installed adapter alone would not
justify starting a restricted run, and a failed check would not fall back
to the owner's unrestricted login.

## What carries over

Workspace integration already separates intake from reply authority and
records replayable input. It routes follow-ups to the bound work rather than
using the older fresh-run-per-claim model. The useful precedent is that an
input can be genuine, admitted and durable without granting a send or a new
standing assignment. The gateway, host-wide thread dispatcher and model
broker above are not contracts of the workspace provider adapters.
