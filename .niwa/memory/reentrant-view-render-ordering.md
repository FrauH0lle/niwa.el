---
name: "Preserve the order that makes a timing regression possible"
description: "Force reachable interleavings, preserve meaningful deferred boundaries in fixtures, and distinguish a reproduced mechanism from a live incident."
type: feedback
modified: 2026-12-12
---

# Preserve the order that makes a timing regression possible

An ordinary green replay does not show that a timing-sensitive failure was reached or fixed. Impose a reachable failing order and compare old and changed behavior under it. Where callbacks can reenter, exercise both nesting orders when relevant: older work can resume after nested finalization and restore obsolete state. Use this when ordering is material to the claim, not to impose an artificial schedule on every regression.

Preserve meaningful deferred boundaries in test doubles. If production queues a zero-delay callback that runs after the caller returns, do not stub the timer to run inline in a test of that ordering. Queue the callback, let the caller return, then drain the queue. An inline stub can still be appropriate for a test whose claim does not depend on deferred execution. In the December 12, 2026 admission review (session `2026-12-12T00-01-3ca0570d8307`, `segment-0003.chat.org`, turns 276–281), the reviewer identified this problem with the timer fixture. The reported regression exercised simulated deferred timers, not the real wake paths.

## What a controlled reproduction establishes

- **View rendering, 2026-09-16:** Ordinary streaming and a live update nested inside settlement passed. Injecting settlement during fontification inside an older live update let the older update resume, duplicate rendered text, and restore retained-tail state. Loaded native functions reproduced that injected failure in temporary buffers. The authoritative transcript had one copy and a fresh render was correct. That distinguished the view failure from duplicate model output without establishing the original order of events.
- **Remote hook startup, 2026-09-18:** Ordinary replays passed after a reported `PreToolUse` timeout. Coalescing the final TRAMP exec and JSON writes, without changing bytes or their order, reproduced a shell read-ahead loss of hook stdin. Raising the timeout would have masked the race rather than repaired it; do not weaken or remove the check to make this failure disappear. Consult `docs/hooks.md` and source history for the current transport contract.

A controlled reproduction can establish a mechanism with matching symptoms; it is not a trace of the original incident. Keep isolated validation and live deployment evidence separate.
