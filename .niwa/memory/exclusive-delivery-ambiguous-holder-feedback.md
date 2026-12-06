---
name: "Hold exclusive delivery when the old executor may still act"
description: "Require complete claimant identity and distinguish ambiguous holder identity from confirmed executor death."
type: feedback
modified: 2026-12-06
---

# Hold exclusive delivery when the old executor may still act

For an exclusive delivery claim protecting an external effect, incomplete self identity must prevent claim publication. A different boot ID or PID namespace does not prove that the old executor died. Clones can share a machine ID, and shared storage can look local.

When the previous executor's status is ambiguous, hold delivery. Do not recommend deleting the claim or forcing takeover without independent proof that the old effect executor is disabled. Test the hold separately from recovery after confirmed same-kernel process death; a passing recovery test does not show that an ambiguous claimant is safely refused.

Apply this to exclusive effect delivery, not as a replacement for the documented session lease and control-transfer protocol.

**Source:** User statement in `2026-12-06T06-16-0125b96e2e61`, `segment-0001.chat.org`, completed turn 2.
