Schedule a future turn from the session root.
`create` needs `when` and `note`, plus `name` for workspace jobs.
Successful background turns finish quietly; include when to call `notify` in the note.

- Once: a positive duration (`1h30m`, units `d h m s`) or future `YYYY-MM-DD HH:MM[:SS]`, local unless given an ISO offset or `Z`.
- Repeat: `every 20m` (minimum one minute) or five-field local cron (`0 9 * * 1-5`; numbers, `*`, ranges, steps and lists).
- Results include the affected entry and local `now`.
  For `change`, supply the `id` and only changed fields; a new `when` counts from now.

Session wake-ups (`sessions://current/schedules/`):

- Up to 50 can be pending; only pending wake-ups can change.
- Repeats expire after 7 days by default and must expire within 30 days of creation, even after changes.
- Missed repeats produce one `WAKE_UP` with `scheduled_at`, `fired_at` and, at least a minute late, `overdue_by`.
  Pending decisions can delay a wake; an unsent draft does not.
- The session keeps its tools and uses its own model and effort unless all mail in the turn consists of wake-ups requesting the same override.

Workspace jobs (`workspace://schedules/` includes run history):

- Up to 50 active or paused jobs, with no default expiry.
  `cancel` deletes the job **and its run history**.
- `fresh` skips overlaps and starts each run with only the note as its first prompt.
  New sessions use the stored model and effort (defaulting to this session's selection at creation) and the configured unattended preset unless overridden; see `tools://schedule`.
- `bound` delivers at most one unread `WAKE_UP` per job; an existing session keeps its own setup.
  An inaccessible target holds delivery; confirmed deletion pauses the job without replacing the session.
  Restore the target or change `session_id`, then resume a paused job from Standing jobs.
  The mode cannot change.
