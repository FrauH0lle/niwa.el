Find files by name patterns, including hidden and ignored files except
version-control metadata.

Use Grep for file contents and Read for a known file.

- Patterns such as `**/*.ts`, `*.{js,jsx}`, and `src/**/*.py` are relative to
  `path`, which defaults to the session working directory. Absolute patterns
  and parent traversal are rejected; set `path` to the intended search root.
- Supported resources: `workspace://work/`, `sessions://current/work/`, `sessions://current/plans/`, `sessions://current/executions/output/`, a selected `skill://` package,
  curated `memory://` or its descendants, separate `memory://journal/` evidence,
  `workspace://history/` (match saved session IDs),
  `workspace://notes/` or a returned note UUID address, and `niwa://docs/` or its descendants.
  Use `sessions://` to match workspace session IDs, not titles, and
  `workspace://requests/` for your private request IDs.
  At `sessions://SID/tasks/` match task IDs.
  Match wake-up, job and run IDs under the corresponding schedule links.
  At `sessions://SID/agents/` match paths such as `root/review/*`.
  Match visible names or IDs under `workspace://connections/` and `workspace://inbox/`.
  Match workspace IDs under `artifact://` or authored paths under `artifact://ID/files`.
  For local artifacts, match numbers under `artifact://ID/versions/` or discussion
  IDs under `artifact://ID/discussions/`. Use Grep for contribution history.
  Use `workspace://outbox/` to match outgoing item IDs.
  At `tools://` (callable names), `skill://`, `info://`, `info://MANUAL`,
  `niwa://presets/`, `niwa://models/`, a backend directory, `mcp://` or a selected MCP server,
  match whole names (not their percent encoding) with `*`, `?`
  or bracket classes, ignoring case. Live history and agent results do not support Glob.
- Results are newline-separated paths or resource addresses, with unspecified
  ordering and a default cap of 100 entries. Timeouts (20 seconds by default)
  and output limits label partial results; narrow the path or pattern to continue.
- For resource aliases and detailed search limits, read
  `niwa://docs/tools/files.md`. If unavailable, stay within the known contract.

Glob(pattern="**/*.test.js", path="src") finds test files beneath src.
