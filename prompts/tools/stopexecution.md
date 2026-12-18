Stop your yielded Bash, batch eval or monitor execution and return its final state.
Read `sessions://current/executions/` for your live IDs; only root owns monitors.
A stopped execution cannot resume; completed effects and delivered events remain.
The stop notice arrives with the next request without waking an idle session.
For an interrupt instead, send Ctrl-C through `execution-io` to Bash or monitor.
The command may ignore it, and its eventual exit can still wake the root.
