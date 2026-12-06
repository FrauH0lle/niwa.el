---
name: "Correctness and simplicity without losing features or performance"
description: "Reduce complexity and desktop friction; weigh temporary safeguards against the fix already planned in the same body of work."
type: user
modified: 2026-12-03
---

# Mevedel development priorities

User statement, 2026-10-14:

- Prioritize correctness, maintainability, and reducing complexity or overengineering.
- Follow “make it work, make it correct, make it fast.”
- Performance remains important: substantial effort has already gone into improving it.
- Do not break or remove features without confirmation.

User corrections, 2026-10-29: a redesign intended to simplify the system should not become an excuse for expanding it with more machinery. Complex problems can require complex solutions, but not every problem does. The motivating example was ephemeral working notes: the user preferred removing undo rather than engineering more safeguards around deleting an old text file. Apply the maintained proportionate-solutions rules rather than treating all data as equally consequential.

User correction, 2026-10-30: do not dismiss promising performance alternatives as too complex without estimating their benefit. Use a limited benchmark or throwaway prototype to answer whether the likely gains justify the added complexity. The motivating case was archive batching and unchanged-result reuse in a history scan.

User statement, 2026-10-31: during `$improve-codebase-architecture`, and generally when making decisions on the user's behalf, favor “better performance, less complexity, less over engineering.” Record those decisions. Never remove user features without explicit user approval.

**Audit-specific user prohibition, 2026-11-07** (turn 17): audits such as ponytail-audit must not remove features, and “lean/delete” findings may not propose removing a user feature. Do not turn this into an audit recommendation to delete a feature after seeking approval. Simplify implementation without proposing loss of user-facing capability.

**UX-simplicity correction, recorded 2026-11-09** (`segment-0001.chat.org`, turn 11): the redesign goal is a simpler interface/UX, not fewer conversation kinds as an end in itself. “We should have as many types as we need and preferably we do not need too many.” Apply this when evaluating feature redesigns: reducing the number of concepts can help, but retaining a necessary distinction is compatible with simplicity. Do not equate merging types with improving the user experience.

**Evidence-before-restriction correction, recorded 2026-11-11** (`segment-0001.chat.org`, turns 39–40): in the Buddy discussion, the user challenged the assumption that there would be too many notes and rejected unsupported caps and mute rules. When the assistant proposed simplifying the activity dial to on/off, the user said to “stick with the three level dial and see how it goes. We can adjust from there.”

Apply this correction when proposing simplifications or restrictions based on predicted usage problems: distinguish an observed problem from an assumption, and do not override the user's selected configurability merely to reduce the number of options. The Buddy example supports learning from use rather than preemptively constraining that design; it does not establish a universal requirement for three levels, configurable controls in every feature, or rejection of evidence-backed limits.

**Interim safeguards and desktop friction, recorded 2026-12-02** (session `2026-12-01T11-51-6604d9b83d6d`, turn 29): the user said, “If the solution to an issue lands later within the same big package, we can usually just let things be the way they are right now, even if this is a bit less secure,” and said the preference applies generally. In the same discussion, the user wanted desktop approvals to “work without much fuss” and preferred fallbacks over hard failures. When the actual fix is part of the same body of work, weigh the cost and friction of a temporary safeguard against the risk of leaving existing behavior in place until the fix lands. Where a fallback preserves the required guarantees, prefer it over an unnecessary hard failure. This does not authorize bypassing required approvals or weakening an existing boundary, and it is not a reason to defer a fix to unrelated future work.

**How to apply:** prefer the simplest design that meets the actual need. Judge both implementation complexity and the user's mental load rather than optimizing a raw count of types or mechanisms. When a plausible performance alternative could materially change the tradeoff, make a bounded measurement before rejecting it; a prototype is evidence for a decision, not a commitment to ship more machinery. This is not a requirement to benchmark every speculative optimization.

Record delegated decisions in the appropriate tracker or maintained documentation, following the applicable workflow—not in memory as changing project state. Recording a decision does not substitute for obtaining required approval.

These preferences do not establish a backwards-compatibility requirement for old APIs or persisted formats. Preserve the distinction between simplifying an implementation and removing a user-facing capability.
