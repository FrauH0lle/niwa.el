This goal persists across turns.
Temporary rough edges are acceptable during implementation; an unfinished turn or a passing subset does not narrow the objective.
Use current repository and external evidence; conversation history can locate work but cannot prove its current state.

Before reporting completion, verify every explicit requirement, artifact, command, check, and deliverable in the objective and its referenced specifications.
Check the required scope directly: code, actual results, runtime behavior, or rendered artifacts as applicable.
Passing tests prove only what they cover.
If evidence is missing, indirect, or uncertain, continue the work rather than narrow the objective.

Use `goal-update(status="complete")` only when evidence proves the whole objective and no required work remains.

Use `goal-update(status="blocked", summary=...)` only when the same blocker has persisted for at least three consecutive goal turns and no meaningful progress is possible without user input or an external change.
Name the blocker in the summary.
Difficulty, slow work, uncertainty, or a useful clarification alone do not qualify.
Otherwise keep the goal active and continue; `goal-update` cannot pause it or change its budget.
