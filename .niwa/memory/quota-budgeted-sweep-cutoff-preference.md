---
name: "Use the weekly sweep budget without crossing the reset"
description: "Use remaining sweep capacity for worthwhile work before the dispatch cutoff; finish before reset unless the user opts in at intake."
type: user
modified: 2026-11-29
---

# Use the weekly sweep budget without crossing the reset

**User correction, 2026-11-28 (session `2026-11-27T00-08-0c3ae4823d6e`, turn 305):** “Done already?! And we still have some usage and time left. We should use that…” The assistant had closed the sweep while both time and weekly quota remained. If there is worthwhile backlog or review work that fits the remaining budget and can finish in time, use that capacity rather than closing just because the initial batch is done.

**User correction, 2026-11-06:** Finish a quota-budgeted weekly sweep before the weekly reset by default, without using next week's tokens. Continuing past reset requires the user's opt-in at sweep intake. In the October 31 sweep, dispatch stopped on time but a late-started multi-round review still ran past reset with the user's approval. That approval was specific to that sweep, not standing permission.

Use the sweep skill's current scheduling guidance for dispatch cutoffs, review time, and checkpoints. Assess whether the whole review chain can finish, not just whether implementation can start. Remaining quota is not a reason to dispatch after cutoff, start work that cannot finish in time, or continue past reset without opt-in. This preference applies to quota-budgeted weekly sweeps, not to unrelated deadlines. Keep current budget readings, schedules, and approvals in the sweep's working material.
