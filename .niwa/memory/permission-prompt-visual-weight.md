---
name: "Keep permission review opt-in and routine work low-friction"
description: "Let authorized work proceed, use optional review to help the agent resolve concerns, and keep necessary user prompts readable."
type: feedback
modified: 2026-12-09
---

- **Routine work:** Keep already-authorized actions mostly invisible and automatic. This matters especially for delegates meant to work unattended. The user's reference to at least Edits-level autonomy described the desired ability to work, not standing authorization for Full Access or a commitment to retain the existing modes.
- **Exceptions:** Keep the command auto-reviewer opt-in. When enabled and it flags a concern before execution, Roland wants it explained to the agent first so the agent can choose a safer action without needlessly interrupting the user. Review is supervision, not confinement or authority to bypass policy. Consult `docs/permissions.md` for the current review and fallback contract.
- **Observational Eval:** When designing review policy, judge the visible expression's effects and relevance. Lack of confinement alone is not a reason to defer an otherwise task-relevant observational expression. This does not grant permission for live Eval, mutations, unknown effects, or access to unrelated private data. Keep bounded reviewer explanations available for diagnosis after transient cards disappear. The historical offline assertions established policy serialization, not live classification accuracy or fewer interruptions.
- **Human prompts:** When a user decision is still required, collapse secondary detail to reduce visual weight without hiding consequences or decision-relevant information. No exact sections were selected, and usability is not a reason to skip required approvals.

**Sources:** October 12, 2026 user feedback on imposing prompts; October 14 explicit confirmation of the observational review approach; December 8–9 session `2026-12-08T12-35-74e10973ab23`, `segment-0001.chat.org` turns 2 and 6 (routine autonomy), `segment-0002.chat.org` turn 31 (reviewer useful), and `segment-0003.chat.org` turn 57 (opt-in and agent-first explanation).
