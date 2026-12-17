Poll a bash, eval (batch), or monitor execution, or send input to a bash PTY.

Start new commands with bash. Completion and monitor events arrive automatically;
poll for evidence, not to keep root work moving. Use execution-stop for a definite
stop; its stop notice never wakes you.

- Use the `execution_id` returned by bash, batch eval, or monitor. Read
  `sessions://current/executions/` to recover your live IDs. Omit `chars`
  or pass an empty string to poll the combined unread stdout/stderr spool.
  Polling monitor output is separate from its stdout event notifications.
- eval returns its formatted value and diagnostics at completion and
  rejects all non-empty input, including Ctrl-C. execution-stop kills its child.
- Ordinary input requires bash with `tty=true` at launch; monitor rejects it.
  A single Ctrl-C character requests an interrupt in either mode (unavailable
  on Windows). It is not a guaranteed stop and does not suppress a terminal wake.
- `yield_time_ms` bounds this observation, not the command's lifetime. Polls
  default to 5000ms, input sends to 250ms. Choose a wait appropriate to the
  expected output; a quiet interval is not completion or failure evidence.
- Returns new unread output and execution state. Keep the same ID for further
  observations when needed. Only this agent's yielded executions are addressable;
  monitors belong to root. For lifecycle details, read `niwa://docs/tools/execution.md`.
