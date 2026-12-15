---
name: "Settle the design and carry it through acceptance"
description: "Use concrete examples to settle design questions, then check specifications and implementation against the agreed design, not just slice exit criteria."
type: feedback
modified: 2026-12-14
---

## Settle the design before doing implementation work

When asked to review or settle a design, resolve the questions with the user before editing code or prototypes, delegating edits or runs, or adding backlog entries. Prefer one coherent design to using v1/v2 labels or backlog entries to postpone unresolved design choices. Give one or more concrete examples or mockups with each design-review question so the user can judge what a choice means in practice. An inline example is discussion; editing a prototype file is not. Do not present an example as already approved.

An explicit prototype or implementation request changes what work is in scope, not unrelated permission limits. If the chosen workflow starts with a design grill, finish that discussion before prototyping or implementing. (November 18, 2026 floating-composer correction after a premature `.scratch` prototype; November 19 schedules discussion about one coherent design; November 22 schedule-visibility review, session `2026-11-22T13-22-fe5c835dc36a`, `segment-0001.chat.org`, turn 3.)

## Carry the agreement into the plan and audit

When turning an agreed design into a specification, tickets, acceptance checks, or an implementation, reconcile those artifacts with what the user actually agreed to. Do not silently drop verification, move prerequisites to a follow-up, or narrow the selected design.

- **Verification counts.** The user caught an agreed TRAMP store round-trip measurement that had been moved out of scope (November 11, `segment-0001.chat.org`, turn 51).
- **Selected visuals count.** Keep the per-author colors from the chosen note-label design without importing the separate, unconfirmed ambient-underline experiment (November 13, `segment-0003.chat.org`, turns 245–246).
- **An example is not necessarily a limit.** The user corrected a PNG-only thumbnail plan: it should cover all supported formats. Establish which supported variants apply and make any justified exclusion explicit (November 27, session `2026-11-27T00-08-0c3ae4823d6e`, turns 166–167).
- **Slice exit criteria are not the whole design.** In the December 10–11 workspace audit, the assistant reported a plugin boundary that met a narrower implementation shape but conflicted with the language-neutral design. The user also said the routing Slow Path was intended for the initial implementation. Compare exit criteria and implementation with the agreed design, including decisions recorded in discussion. Use cited designs to find candidate requirements, then check whether the user adopted them; a reference article or unconfirmed alternative is not itself an agreement. (Session `2026-12-10T13-58-0c75bccb9854`, `segment-0001.chat.org`, turns 10–11, and `segment-0002.chat.org`, turn 32.)
- **Test the choice that was made, not just the easy case.** In browser onboarding, the user objected when an agreed multi-repository choice was implemented more narrowly: “Why ask if the end result is something different?!” Exercise a case that distinguishes the selected design from the narrower implementation. If delivery needs to be staged, surface the difference and get agreement before treating the narrow version as the accepted scope or moving the remainder to backlog. (December 13–14, session `2026-12-13T22-59-84eb513dd094`, `segment-0001.chat.org`, turn 13 follow-up, as recorded in the inherited summary.)

Before handoff, distinguish implemented, agreed but missing, explicitly deferred, and undecided items. A rewritten document is not approval. Keep the actual checklist, dependencies, and decisions in the tracker or maintained specification.
