# Always-on design history

These travel references explain the older always-on design choices that bear
on workspace integration. They are historical summaries, not setup guides,
accepted ADRs, or a roadmap for `workspace-super-agent/integration`.

| Reference | What it preserves | Source material |
| --- | --- | --- |
| [Event intake and restricted runs](event-intake-and-runs.md) | Source facts versus authority, durable intake, run isolation, and owner notices | Always-on design map, glossary, authority draft, and Specs A–B |
| [Remote review and forge actions](remote-review-and-forge.md) | Exact publication review, phone link scope, external effects, and forge-instance identity | Always-on design map and Specs C–F |

The map was charted on 2026-11-30. Spec letters and titles identify the
original PRDs and their companion design reports; the snapshots paraphrase
them instead of reproducing their text, figures, or local links.

## Which branch to read

- **Workspace integration ([`aaf6163c`][workspace-tip]).** Start with
  [workspace providers at that revision][workspace-providers] for the then-tracked
  GitHub pinned-issue and test Maildir adapters. Both were command-driven.
  GitHub replies use destination-scoped Outbox grants; the test Maildir adapter
  was draft-only. The provider contract describes why another Emacs cannot take over an Outbox send
  just because its writer is unresponsive. See [Delegate](../../../docs/tools.md#delegate)
  for workspace coordination and [ADR 0135](../../../docs/adr/0135-wake-sessions-through-schedules.md)
  for timed work. These are the workspace branch's operating references.
- **Older always-on integration ([`51396511`][legacy-tip]).** The branches
  diverged; the older branch is not the base of workspace integration. Its
  [ADR 0137][legacy-authority], [event assignments][legacy-events],
  [restricted execution][legacy-restriction], [host link][legacy-host-link],
  and [forge proposal readiness][legacy-forge] are already public at this
  revision. Use them for the old branch's documented behavior rather than
  inferring implementation from a PRD.

The original scratch files are not included. Ticket queues, pilot results,
local research, deployment details, and prototype material of unclear
publication status do not travel with this index. The workspace super-agent
design snapshots are a separate set and are not reproduced here.

[workspace-tip]: https://github.com/FrauH0lle/niwa.el/tree/aaf6163c28799d4b07b98b71c814e098e0c22850
[workspace-providers]: https://github.com/FrauH0lle/niwa.el/blob/aaf6163c28799d4b07b98b71c814e098e0c22850/docs/workspace-providers.md
[legacy-tip]: https://github.com/FrauH0lle/niwa.el/tree/51396511ec6044c6735aacc8117a9c8c82948a58
[legacy-authority]: https://github.com/FrauH0lle/niwa.el/blob/51396511ec6044c6735aacc8117a9c8c82948a58/docs/adr/0137-owner-grants-event-report-authority.md
[legacy-events]: https://github.com/FrauH0lle/niwa.el/blob/51396511ec6044c6735aacc8117a9c8c82948a58/docs/tools.md#event-assignments
[legacy-restriction]: https://github.com/FrauH0lle/niwa.el/blob/51396511ec6044c6735aacc8117a9c8c82948a58/docs/permissions.md#restricted-child-processes
[legacy-host-link]: https://github.com/FrauH0lle/niwa.el/blob/51396511ec6044c6735aacc8117a9c8c82948a58/docs/collaboration.md#host-link-and-projects
[legacy-forge]: https://github.com/FrauH0lle/niwa.el/blob/51396511ec6044c6735aacc8117a9c8c82948a58/docs/propose-checks.md
