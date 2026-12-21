# Report Delegate work as structured state

Status: accepted. Adopted from the `orchestrator_report` idea of DeepSeek's
dsh-superagent-prototype; ADR 0127 (one Ask at a time) and ADR 0035 (agent
messages) govern neighbouring channels, not this one.

## Current decision

A task answers an assignment with `delegate report`, giving a `state`, a
`summary` and an optional single `question`.

- `ready`, `failed` and `dropped` are final. The report is delivered to the
  requester once, as before, under the same mail ID and replay rules. A failed
  or dropped body starts with its state. A final report clears the question.
- `progress` and `blocked` leave the request open for a later final report.
  Progress is silent. A new or changed blocker wakes the live requester with
  ordinary private mail containing its summary and question. Retrying the same
  blocker reuses its mail ID so a failed notice can be retried without
  repeating one already seen. After offering the committed mail to the requester,
  Niwa records `:blocker-notified` so compaction does not rearm the notice.
  A failed acknowledgement write is diagnostic only: it cannot prevent the
  wake, but a retry after compaction can repeat the notice if the mark was
  not saved. A closed requester is not started.
- `question` replaces the open question; omitting it keeps it; an empty
  string clears it. The tool schema has no nullable type, so an empty string
  stands for the JSON null the backlog entry named. A `blocked` report must
  leave a question open.
- An open question is "needs you" for the owner: the task tree buffer and the
  browser's task row (`report` with `needsYou`) show it. The requester can
  read it at `workspace://requests/ID`.
- A task whose turn ends with a question open is not lost. Only a deleted
  task releases the request.
- A turn that took up Router mail hides `ask`, even in a chat whose owner once
  took it over, because nobody waits for an answer there. The alternative is
  to route, make no call, or use `notify` when a person must decide. An ordinary
  wake in an owner-attended chat keeps `ask`.

## Rationale

The requester can surface a blocker or adjust dependent work without polling.
The notice is separate from the single final `REPORT` so it neither closes the
request nor consumes the receipt that crash replay relies on. The record is
saved first; if notification fails or the requester is closed, the question
remains inspectable but the notice is not automatically replayed.

## Consequences

- The record gains `:state`, `:summary` and `:question`. A final report keeps
  only `:state`; its body stays in the requester's mailbox. Only requester and
  recipient roots can inspect the record via `workspace://requests/ID`. After
  acknowledgement the resource uses the retained typed delivery and matching
  receipt, never nearby prose. Missing evidence is unavailable.
- The question stays open until the task clears or replaces it or reports
  finally; resuming the task does not clear it by itself.
- Records saved before this decision hold a free-text `:report` without a
  state. `scripts/migrate-sessions.el` gives them `ready` (`dropped` for a
  refused assignment); the runtime reads only the new shape.

## Decision history

- **Wake on blocked (2026-12-21).** Originally only the owner saw a blocker
  without polling. That left a requester waiting for a final report that could
  not arrive until someone answered the question.

- **Private inspection (2026-12-16).** `Delegate status` could not show settled
  report text. Reuse participant mail evidence rather than extending body
  retention in the workspace route file. Ordinary file access to that file
  can already reveal progress while open; the resource changes neither file
  permissions nor the owner's task views.
