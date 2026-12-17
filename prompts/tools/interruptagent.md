Interrupt a retained agent's turn or, from the watchdog, a watched workspace session's turn.

### When to use `interrupt-turn`

- The current assignment is obsolete, rests on a disproved assumption, or needs
  to release its active-turn slot.

### When NOT to use `interrupt-turn`

- Redirecting useful work; send-message delivers a revised task at a safe boundary.
- Stopping work merely because it exceeded an estimate; activity and results give
  evidence that elapsed time alone cannot supply.

### How to use `interrupt-turn`

- For a retained agent, use a canonical or relative descendant path. `/root`, the caller
  itself, malformed/unknown paths, and opaque internal IDs are rejected.
- An idle target has no turn to abort; any pending mail wake is cancelled.
  Later messages or child results can start it again. An active target keeps its path,
  conversation, mailbox, descendants, and follow-up capability. The spawn parent
  receives one RESULT with outcome `interrupted`, the reason, and partial work.
- The tool result reports only activity immediately before the call. Interruption
  does not undo completed edits or stop retained descendants.
- Interrupting a turn stops its owned executions, including yielded bash, as any
  ended turn does; the agent stays retained.
- From the watchdog root, use a different local `session:ID` within the job's
  current scope and give a nonblank `reason`. It is stored as mail before stopping the turn;
  this mail does not start a replacement turn. Closed or leased-away sessions,
  user turns, recent user activity and repeated interrupts are refused.
  Stopping a `delegate` task aborts its request; tell the workspace chat so it
  can reassign or drop the work rather than asking the stopped task to report.

### Examples of good usage

<example>
interrupt-turn(target="/root/spec_review") after the reviewed design is withdrawn
</example>

### Examples of bad usage

<example>
interrupt-turn(target="/root")
<reasoning>
The caller cannot interrupt itself; a different live workspace root needs its session address.
</reasoning>
</example>
