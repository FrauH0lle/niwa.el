Poll your yielded execution or send input to a Bash PTY started with `tty=true`.
Read `sessions://current/executions/` for your live IDs; monitors belong to root.
Each poll returns the current state and combined unread stdout and stderr.
For truncated output, read the linked log rather than polling again.
Batch eval returns its value and diagnostics at completion and rejects all input, including Ctrl-C.

`yield_time_ms` limits the wait, not the command's lifetime.
One poll can wait up to 3600000; it returns at completion or when mail, an agent result or user steering arrives.
Root-owned completions and monitor events arrive without polling.
Polling a running monitor leaves notifications intact; observing completion clears the pending wake for that execution.
A single Ctrl-C requests an interrupt of Bash or monitor, even without a PTY (unavailable on Windows).
It may be ignored; `execution-stop` stops the execution without waking an idle root.
See `niwa://docs/tools/execution.md` for delivery and retention.
