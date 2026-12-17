Create a durable goal and start pursuing it in this conversation.

### When to use `goal-create`

- The user or trusted system/developer instructions explicitly request creating
  a goal, for example: "Create a goal for fixing the failing integration tests."

### When NOT to use `goal-create`

- An ordinary task does not implicitly request persistent Goal execution.
- There is an unfinished goal, Plan mode is active, or an accepted Plan handoff
  is pending. Creation cannot replace or resume unfinished work.
- The objective needs tools this conversation lacks, such as editing in a
  read-only discussion. Goal turns keep the current tools; say what is missing.

### How to use `goal-create`

- Preserve the full requested outcome in `objective`. Set `token_budget` only
  when explicitly requested; omission uses the user's configured default.
- Report the returned objective and budget, then continue working. No additional
  confirmation is required. Active goals continue automatically between turns.
