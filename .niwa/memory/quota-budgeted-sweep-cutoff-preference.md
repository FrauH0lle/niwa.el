---
name: "Plan weekly sweeps to finish before reset without abruptly killing in-flight work"
description: "Use remaining capacity before cutoff, distinguish predicted from actual reset, and do not treat graceful completion as permission to start new work across reset."
type: user
modified: 2026-12-12
---

# Plan weekly sweeps to finish before reset without abruptly killing in-flight work

**Planning and dispatch.** The user wants quota-budgeted weekly sweeps to finish before the weekly reset by default, without spending next week's allocation. Plan to cross it only with the user's opt-in at intake. Use the sweep skill's current cutoffs and checkpoints, allowing time for the whole review chain. If worthwhile work fits before cutoff, use available capacity rather than closing merely because the first batch is done. Remaining quota does not justify a late dispatch.

**Already-running work.** If the predicted reset arrives while work is still running, the user prefers to let that work finish smoothly rather than kill it. The user noted that resets can be delayed and asked to keep working and check. Distinguish the forecast from the observed reset; do not use this exception for in-flight work to plan an overrun or dispatch another batch into the next allocation. Keep current readings and approvals in sweep working material.

**Sources:** User statements on 2026-11-06 (finish before reset by default; earlier approval of an overrun was specific to that sweep); 2026-11-28 (session `2026-11-27T00-08-0c3ae4823d6e`, turn 305, use available time and quota); and 2026-12-12 (session `2026-12-12T00-01-3ca0570d8307`, `segment-0001.chat.org`, turns 3 and 6, let running work finish and check the delayed reset).
