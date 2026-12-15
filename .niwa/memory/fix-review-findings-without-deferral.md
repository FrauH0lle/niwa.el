---
name: "Fix encountered issues without deferral"
description: "Fix authorized findings in the same pass, even when reviewers label them non-blocking; distinguish area work from a full backlog sweep."
type: feedback
modified: 2026-12-13
---

For review-and-fix work, fix every authorized finding in the same pass. The user said on 2026-10-15, “Please do not defer any findings. Fix them immediately.” On October 19 the user clarified that their browser collaboration UI/UX review meant review **and** fix; on October 20 they extended the expectation to issues encountered during implementation work, including test flakes and coverage gaps.

A reviewer's “later” or “non-blocking” label does not authorize postponing an in-scope finding. On December 12 the user asked, “Why was this not done?” after flagged process waits had been left for later. The same rule was used for optional reviewer follow-ups. This clarifies how to handle findings, not permission to implement every speculative enhancement. (Session `2026-12-12T00-01-3ca0570d8307`, `segment-0005.chat.org`, turns 334, 346 and 349.)

## Area work versus a full sweep

- **Area work:** Revisit `docs/backlog.md`, including the Inbox, as work proceeds and pick up bugs that fit the area being touched. The October 31 correction was about checking only once, not about sweeping unrelated work into every task.
- **Full backlog sweep:** In the November 17 `$pair` handoff correction (`segment-0001.chat.org`, turn 13), “solve the backlog” included defects, debt, flaky tests, and the Inbox, not just the sections named in the draft. Carry that scope into delegation.

## Curation is not a fix

The user said on November 17, “No new deferrals. We either solve it now, delete or keep it.” Distinguish fixing a resolved item, deliberately dropping an obsolete or unwanted request, and explicitly retaining an unresolved item. Moving a finding does not fix it. The user wanted the backlog to favor genuinely new features and items such as “Hook extensions”; this was not a complete taxonomy. A separate `docs/defects.md` was the assistant's suggestion, not an approved destination. Keep actual findings and their current disposition in the tracker or maintained documentation.

## Timing and limits

The user favors implementing fixes incrementally as review notes arrive when the environment supports hot-loading. That does not authorize loading or evaluating modules in the user's running Emacs. Respect ownership, coordination, explicit read-only or mock-only scope, and “no code changes yet.” When a real blocker prevents an authorized fix, surface it rather than silently postponing the work or claiming completion.

The user asked to be consulted before choosing between two reasonable UX designs in the browser collaboration review. Fixing every finding does not authorize removing a user-facing feature, and the backlog's solve/delete/keep wording does not relax separate prohibitions on proposing or removing features.
