Execute bash commands for builds, tests, version control, and system operations.

Prefer read, grep, glob, and apply-patch for ordinary text operations and review.
Communicate directly in responses, not through shell output.

- Commands start in the session working directory. Quote shell arguments
  correctly; command substitution still executes inside double quotes.
- Give every call a `description`: a short active label of three to six words,
  such as `Run tests` or `Start dev server`. The user tracks running commands
  and completion notices by it; without one they see the raw command line.
- bash runs directly on the session's execution target. In a draft session, use
  draft paths, not paths into the original checkout.
- After `yield_time_ms` (10 seconds by default), a running command returns an
  `execution_id`. Root-owned completion automatically wakes an idle root, so
  polling just to keep the task moving is unnecessary. Use execution-io for unread
  output and execution-stop to stop a command. Read `sessions://current/executions/`
  to recover your live IDs.
  Commands have no automatic timeout; use the native `timeout` command for a deadline.
- Pipe stdin is closed. Use `tty=true` for interactive input or required terminal
  behavior. Avoid shell backgrounding (`&`); lower `yield_time_ms` to yield early.
- Results preserve exit codes. Simple grep/rg no-match, diff differences, and
  test/[ false are classified as expected command outcomes, not execution failures.

bash(command="make build && make test", description="Build and run tests")
runs tests only if the build succeeds. Yielding is not evidence of success.
