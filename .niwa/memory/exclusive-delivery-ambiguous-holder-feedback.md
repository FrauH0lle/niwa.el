---
name: "Hold exclusive delivery when the old executor may still act"
description: "Distinguish reply authorization from delivery ownership, and test takeover with the old executor still able to resume."
type: feedback
modified: 2026-12-08
---

# Hold exclusive delivery when the old executor may still act

Permission to publish a reply is not proof that the sending host still owns delivery. For an exclusive claim protecting an external effect, incomplete self identity must prevent claim publication. A different boot ID or PID namespace does not prove that the old executor died. Clones can share a machine ID, and shared storage can look local.

When the previous executor's status is ambiguous, hold delivery. Do not recommend deleting the claim or forcing takeover without independent proof that the old effect executor is disabled. Apply this to exclusive effect delivery, not as a replacement for the documented session lease and control-transfer protocol.

Test the hold separately from recovery after confirmed same-kernel process death. To test whether a still-live executor can send after a takeover attempt, pause it immediately before delivery, attempt takeover, resume it, and count calls at the receiver **before deduplication**. A restart test removes the executor whose behavior is in question; a single visible result can hide multiple sends.

**Sources:** User statement in `2026-12-06T06-16-0125b96e2e61`, `segment-0001.chat.org`, completed turn 2, for the identity and hold requirements. The paused-executor check is a model inference from code inspection and test design in `2026-12-03T10-43-1d94212b92d6`, `segment-0005.chat.org`, turn 118. The reported run and review in turns 123–124 covered two processes sharing a local store under one Linux kernel, not cross-machine failover.
