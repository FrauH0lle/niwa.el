Write this session's tasks, an owner status note, or both in one atomic batch.
A note is kept only while its owner has open tasks; it does not mark code.

Omit `id` to create a task with a nonblank `subject`.
Check `sessions://current/tasks/` before retrying an uncertain create to avoid duplicates.
Update by returned integer ID with only changed fields.
`blockedBy` and `metadata` replace rather than merge; `blockedBy: []` clears prerequisites.
Unknown and completed prerequisites drop out; a cycle among open tasks rejects the batch.

Root manages all tasks and notes; agents manage their own and descendants' work plus shared Main and non-path buckets.
Assigning another owner changes who can update the task on the next call, not who starts a turn.
A successful agent turn completes its open tasks, unblocks dependents and clears its note.
Failure or interruption leaves work open.
