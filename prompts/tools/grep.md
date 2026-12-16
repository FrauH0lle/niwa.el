Search file contents with ripgrep regular expressions.

Use Glob for filenames and Read for a known contiguous range.

- Searches from the session working directory unless `path` selects another
  file or directory. Supported resources: `workspace://work/`, `sessions://current/work/`, `sessions://current/plans/`, `sessions://current/executions/output/`, a selected `skill://` package,
  curated `memory://` or its descendants, separate `memory://journal/` evidence, `workspace://history/`
  (saved root conversations only), `sessions://SID/history/` (root across archives),
  `sessions://current/history/root` or an explicit retained-agent path below it,
  `artifact://` text views, `workspace://notes/` or a returned note address,
  and `niwa://docs/` or its descendants.
  Search callable summaries at `tools://`.
  Search preset summaries at `niwa://presets/` or model summaries at
  `niwa://models/` or its descendants without file filters.
  Search exact Info nodes at `info://MANUAL/NODE` without file filters.
  Search visible lists at `sessions://` or `workspace://worktrees/`.
  Search `sessions://SID/tasks/` for status rows or `sessions://SID/tasks/ID` for details.
  Search wake-up, job and run rows at their schedule links without file filters.
  Search live activity at `sessions://SID/agents/`, not result payloads.
  Under `workspace://connections/` and `workspace://inbox/`, search visible
  metadata and stored receipts, not provider bodies. Omit file filters.
  Search your private assignments and reports at `workspace://requests/`.
  Search `workspace://outbox/` or a returned item without file filters.
  At `skill://`, `mcp://` or a selected MCP server, search catalog rows, not bodies;
  omit file filters. Agent result addresses do not support Grep.
- Patterns use ripgrep syntax. For literal parentheses or braces, character
  classes such as `[(]` and `[{]` avoid escaping ambiguity. `multiline=true`
  permits matches across lines; ordinary patterns match within one line.
- The default result is file paths. `output_mode="content"` returns matching
  lines and supports context; `"count"` returns per-file match counts.
  `head_limit` and `offset` bound the returned entries, not the search scope.
- Long content lines are previews. Read the returned source and line with
  `limit=1`, then follow Read's `char_offset` continuations to reach the tail.
- Scope with `path`, `glob`, or `type`. Glob filters are relative to `path`;
  absolute filters and parent traversal are rejected. Ordinary traversal
  includes hidden files and respects ignores; an explicit path or positive
  glob can select ignored files. Version-control metadata is excluded.
- Ordering is unspecified. Timeouts (20 seconds by default) and output limits
  label partial results. Narrow the scope when results are partial; absence in
  a partial result is not proof of absence. Follow-up searches are valid.
- For resource aliases, search caps, and partial-output details, read
  `niwa://docs/tools/files.md`. If unavailable, stay within the known contract.

Grep(pattern="authentication failed", path="src", output_mode="content", context=3)
returns matches with three lines of surrounding context.
