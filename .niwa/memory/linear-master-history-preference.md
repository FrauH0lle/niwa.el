---
name: "Do not infer approval to commit a draft or move master"
description: "Applying wording is not approval to commit it, and preparing a branch is not approval to move master."
type: feedback
modified: 2026-12-12
---

# Do not infer approval to commit a draft or move master

- **Collaborative wording still under review:** Permission to apply edits is not permission to commit them. Leave the applied draft available for review and hold the commit until the wording is approved or the user explicitly authorizes committing it. This prevents prematurely finalizing language the user is still evaluating. It is not a standing approval gate for every ordinary code commit. On 2026-11-17, after the assistant committed the pair skill too early, the user said, “now you were a bit too fast,” then confirmed, “Apply the changes but no commit yet.”
- **Landing onto `master`:** Ask before moving `master` itself unless the current authorization already covers that move and its conditions are met. A ready or tested branch is not that authorization. Use [Merges and history](docs/commits.md#merges-and-history) for the maintained procedure on `master` and private integration branches; it supersedes the earlier memory allowance for ticket-level merge commits on private integration branches. The November 20, 2026 memory recorded the approval boundary after the docked-composer and schedules integrations. The November 28 sweep journal (turn 295) recorded the user's correction about linear sweep integration history.
