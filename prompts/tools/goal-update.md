Request independent completion verification or report a persistent blocker for
this turn's active goal. No address is needed. The objective cannot be changed.

### When to use `goal-update`

- `complete`: the objective is achieved and no required work remains.
- `blocked`: the same condition has recurred for at least three consecutive goal
  turns, and progress requires user input or an external change.

### When NOT to use `goal-update`

- Work is difficult, slow, uncertain, or unfinished, or you are stopping because
  the budget is nearly spent. These do not establish completion or a blocker.
- Pausing, resuming, or changing the budget; those controls belong to the user.

### How to use `goal-update`

- For `blocked`, `summary` must name the recurring condition and the specific
  input or external change needed.
- `complete` starts an independent verification of the workspace. The goal
  completes if it passes, or with a recorded note if only an environmental
  limitation kept the verifier from checking some requirements. Otherwise the
  verifier's findings are returned, the goal stays active, and the turn ends.
  The next goal turn addresses them, then calls `goal-update` again. Repeated
  rejected claims block the goal for the user.

### Examples of bad usage

<example>
goal-update(status="blocked", summary="The refactor is bigger than expected.")
<reasoning>
Difficulty is not a blocker. Continue useful work; blocked requires a recurring
condition that cannot be resolved without user input or an external change.
</reasoning>
</example>
