---
name: "Keep private request settlement within the original audience"
description: "Test that excluded collaborators receive neither an owner-only card nor its settlement event."
type: feedback
modified: 2026-12-06
---

# Keep private request settlement within the original audience

When a Niwa UI request is owner-only, enforce that audience for settlement as well as creation. Hiding the card is insufficient: an end event such as `ui-request-end` can reveal the request ID and timing even when collaborators never saw the card.

When changing request routing or testing audience isolation, observe what excluded collaborators actually receive and assert that neither event reaches them. A card missing from the rendered UI does not establish that its lifecycle was private.

**Source:** User statement in `2026-12-06T06-16-0125b96e2e61`, `segment-0001.chat.org`, completed turn 2. This was an acceptance requirement, not a reported passing test.
