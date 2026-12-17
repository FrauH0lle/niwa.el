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
- `progress` and `blocked` are not final. They update the request record, send
  no mail, wake no one and leave the request `awaiting`, so the task can
  report again after the owner answers and a later final report still
  reaches the requester.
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

Asking the requester or router to read prose to learn that a task is blocked
wakes a model for information the owner needs, not the model. A non-final
record gives the owner the question without a terminal mail and without
changing the delivery state machine, whose crash replay depends on one report
per request. Keeping the single final report keeps that replay unchanged.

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
- A requester learns of a blocked task by reading the request, not a wake.
  Waking it on `blocked` is a later, separate choice.

## Decision history

- **Private inspection (2026-12-16).** `Delegate status` could not show settled
  report text. Reuse participant mail evidence rather than extending body
  retention in the workspace route file. Ordinary file access to that file
  can already reveal progress while open; the resource changes neither file
  permissions nor the owner's task views.
