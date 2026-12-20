Run Bash in the session working directory on the execution target.
A draft changes the working directory, not access to the original checkout; use draft paths.
Plan without a private draft allows only read-only commands.
Stdin is closed unless you start with `tty=true`.

Use `yield_time_ms` instead of shell backgrounding (`&`), which is rejected.
A running command returns an `execution_id`, not an exit status or timeout.
Use the shell command `timeout` for a deadline.
Root-owned completions wake an idle root without polling.
To wait longer, poll with `execution-io`: one poll waits up to an hour and returns when the command finishes or mail arrives.
Use `execution-io` for unread output or input, `execution-stop` to stop, and `sessions://current/executions/` to recover live IDs.

Results preserve exit codes and combine stdout and stderr.
For simple commands, exit 1 can mean no match (`grep`, `rg`), differences (`diff`), or false (`test`, `[`), not failure.
A failed pipeline stage can produce `[exit 0, 0.1s, failure]` even if the final stage succeeded.
Follow the log link for omitted output; exceeding the output limit (64 MiB by default) stops the command.
See `niwa://docs/tools/execution.md` for pipeline outcomes and execution lifetime.
