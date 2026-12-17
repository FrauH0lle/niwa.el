Read text or supported media from a file or resource address, subject to access
permissions and the current model's media capabilities.

Use glob for filename patterns/directories and grep for content searches.
read does not expand wildcards or read ordinary directories.

- Relative paths start at the session working directory. Resource families:
  `workspace://` (project, worktrees, marked-code notes, private requests,
  connections, stored Inbox and Outbox records, jobs and runs),
  `sessions://` (coordination metadata, conversations and own wake-ups),
  `workspace://work/`, `sessions://current/work/`, `sessions://current/plans/`,
  `skill://`, `workspace://history/`, `memory://`,
  `mcp://`, `artifact://`, `info://`, `tools://` (live callable contracts),
  and `niwa://`. Read bare roots for available entries. `memory://` groups
  topics by source and links dated evidence separately.
  `sessions://current/history/` lists conversations.
  `sessions://SID/tasks/` links task details; `sessions://SID/goal` shows status and budget.
  `sessions://SID/agents/` lists live activity. Only your session's
  `sessions://SID/agents/root/PATH` returns a result, never a transcript.
  `sessions://current/executions/` lists your live commands; its `output/`
  collection holds retained logs and tool results, even after completion.
- Copy a stored Inbox thread link as `thread`, not an event or view link.
  Read an advertised view for fresh content. Each page fetches again.
- Text returns numbered lines starting at 1, by default up to 2000 lines.
  Use `offset` and `limit` for a focused range; files over 512 KB require a
  range. Lines over 2000 characters and output over 50 Ki characters are
  truncated. Each truncated line gives an exact read continuation using
  `char_offset` (zero-based decoded characters, not bytes). A positive
  `char_offset` selects one line; `limit` must be 1 or omitted. Follow the
  returned guidance to retrieve the rest without raising the output caps.
- Images (PNG, JPEG, GIF, WEBP) need model and backend image support. PDF
  document delivery also depends on backend support. An envelope alone does
  not mean the media was delivered; do not infer visual content from it.
- For PDF page rendering/resizing, media fallback, resource aliases, or JSON
  selection, read `niwa://docs/tools/files.md` before using those features.
- Missing, unreadable, or unsupported targets return an error. If a manual
  cannot be read, use the known ordinary contract or report missing guidance.

read(file_path="src/utils.ts", offset=40, limit=30) requests lines 40-69.
A bounded page is not proof of end-of-file; follow returned continuation hints.
