---
name: "Verify both sides of the request lifecycle audience"
description: "Excluded recipients must see neither event; recipients shown a mirrored card must see it settle through every supported decision surface."
type: feedback
modified: 2026-12-10
---

# Verify both sides of the request lifecycle audience

When changing Niwa UI-request routing, verify creation and settlement from the recipients’ actual surfaces. For an owner-only request, assert that excluded collaborators receive neither the card nor its settlement event. An end event alone can disclose the request ID and timing; absence from the rendered UI is not proof that no event reached the client.

For intentionally mirrored requests, verify that authorized recipients see the card retire regardless of which supported surface decides it. Check live settlement and reconnect when those paths are relevant; an empty owner queue does not prove that a shared view or its restored snapshot retired the card. Do not solve stale mirrored cards by broadcasting settlement to recipients outside the request’s audience.

**Sources:** The exclusion rule was a user acceptance requirement, not a reported passing test (December 6, 2026, session `2026-12-06T06-16-0125b96e2e61`, `segment-0001.chat.org`, turn 2). The mirrored-card rule is inferred from the December 9 observed owner-surface settlement failure (session `2026-12-09T16-03-45c123efa3ee`, turn 12); commit `1ae09b95` records the fix, not evidence of deployment.
