---
name: "Delegation roles and model selection"
description: "Keep design ownership with the coordinator, choose models per task, and scope named model assignments to the work that prompted them."
type: user
modified: 2026-12-11
---

# Delegation roles and model selection

The user generally prefers the main assistant to coordinate and review, retain substantive design ownership, and delegate implementation when appropriate. This is not a requirement to delegate every task, nor does it rule out specialist input or an explicit request to delegate design. (October 26 and November 14, 2026 user statements; November 14 `segment-0001.chat.org`, turn 176.)

**Niwa simplification work:** The user wants Codex to do substantive investigation and implementation, not just implement findings delegated to Claude Code. In the December 9 review discussion, they asked for Opus high as a second opinion and Fable for UX/UI and difficult design questions. Pi and Freehand were examples of less complex harnesses, not specifications to copy. (Session `2026-12-09T23-08-dc38be88abac`, `segment-0001.chat.org`, turns 2, 3, and 5.)

**Permissions simplification:** The December 10 user instruction was more specific: delegate implementation to gpt-6.2 sol high workers, use 6.2 astra for reviews, and ask Fable for tough issues and UI/UX work. Use that split when continuing that work, subject to current availability and any newer selection. Do not treat it as a permanent model assignment or an instruction to switch models on unrelated work. (Session `2026-12-10T13-58-0c75bccb9854`, `segment-0001.chat.org`, turn 2.)

**Model selection otherwise:** Respect explicit selections and applicable presets; choose model and effort per task from what is currently configured. On November 16 the user withdrew the standing Codex gpt-6.1-sol implementation preference because the subscription was not permanent. On October 30 the user replaced an earlier fixed fallback because it selected one model too consistently. If Agent's tier list is incomplete, check configured gptel backends and the supported exact `BACKEND:MODEL` selection rather than assuming a remembered model is available.
