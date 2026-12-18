Find files by name, including hidden and ignored files but excluding version-control metadata.
Use a relative pattern such as `src/**/*.{js,ts}`; absolute patterns and `..` are rejected.
Literal directory prefixes select the search root before case-insensitive matching.
A missing prefix returns no matches.

Use `path` for a file collection such as `workspace://work/`, `sessions://current/executions/output/`, `niwa://docs/` or a selected `skill://` package.
`memory://` excludes `memory://journal/`; search them separately.
At `tools://`, `skill://`, `info://`, `niwa://presets/`, `niwa://models/`, `mcp://` or a selected MCP server, match whole names ignoring case with `*`, `?` or bracket classes, not percent-encoded addresses.
`sessions://` and `workspace://history/` match session IDs, not titles.
`sessions://SID/agents/` matches paths like `root/review/*`; `sessions://SID/history/turns/` matches saved exchange IDs.
Live history and agent results do not support glob.
`artifact://` matches IDs; `artifact://ID/files` matches authored paths.

Results are unordered paths or addresses, capped at 100 entries and 30 KiB.
After truncation or a timeout (default 20 seconds), narrow `path` or `pattern`.
See `niwa://docs/tools/files.md` for other searchable collections, aliases and limits.
