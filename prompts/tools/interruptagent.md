Stop one turn and its executions, including yielded bash, without undoing edits or stopping descendants.
The result reports `previous_activity`, not confirmation that the turn has settled.

Use a canonical agent path or relative descendant path, never `/root` or yourself.
An interrupted agent sends its spawn parent one `RESULT` with outcome `interrupted` and any available partial work.
Even for an idle agent, interruption cancels pending wakes but preserves unread mail and the conversation.
New mail or child results can wake it again.
Use `send-message` to redirect work without stopping it.

Only the watchdog root can target a different `session:ID` running a watched background turn, live and writable here.
User turns, recent user activity, drafts, pending decisions or follow-ups and repeated interrupts within the watchdog window prevent the stop.
The required `reason` is saved as mail before the stop and does not wake a replacement turn.
Stopping an accepted `delegate` assignment aborts the request unless a final report is already saved.
Tell workspace chat about an aborted request so it can reassign or drop the work.
