Track this session's work. Tasks and an optional owner status note commit
as one batch or not at all. The note can stand alone; it never marks code.

- Omit `id` to create with a nonblank `subject`. Use the returned integer
  ID for updates, with only changed fields. After an uncertain result, check
  `sessions://current/tasks/` before retrying: repeating a create duplicates it.
- `blockedBy` and `metadata` replace, not merge. Include every prerequisite
  to keep; `[]` clears blockers. Unknown and completed IDs drop out. A cycle
  in the final open tasks rejects the batch.
- Root manages all tasks and notes. Agents manage their own and descendants'
  work; Main and non-path buckets are shared. Creating for or transferring to
  another owner assigns credit, not an agent turn. The new owner rules apply
  on the next call.
- Successful agent settlement completes its open tasks, unblocks dependents
  and clears its note. Failure or interruption leaves work open for recovery.
