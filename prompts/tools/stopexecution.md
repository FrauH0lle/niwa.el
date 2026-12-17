Stop one yielded bash, eval (batch), or monitor execution owned by this agent.

### When to use `execution-stop`

- A running command is obsolete or no longer needed.

### When NOT to use `execution-stop`

- Inferring a hang from quiet output alone; execution-io can wait for new evidence.
- Requesting only an interrupt for bash or monitor; execution-io accepts Ctrl-C,
  but that is not a guaranteed stop, and its terminal notice can wake you.

### How to use `execution-stop`

- Use the opaque `execution_id` from bash, batch eval, or monitor. read
  `sessions://current/executions/` to recover your live IDs. Only the caller's
  yielded executions are addressable; monitors belong to root.
- Returns the execution's final observation. Stopping ends that execution; it
  cannot be resumed and does not undo completed side effects.
- The result already holds the final state. A short stop notice (for example
  `stopped · 2 events`) still reaches you with your next request, but it never
  wakes an idle session and needs no action. Already delivered events are not
  retracted.

### Examples of good usage

<example>
execution-stop(execution_id="exec-42") after the temporary server is no longer needed
</example>

### Examples of bad usage

<example>
execution-stop(execution_id="make test")
<reasoning>
The argument is an execution ID, not command text.
</reasoning>
</example>
