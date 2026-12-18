Search text with ripgrep regular expressions, not Emacs regexps.
Traversal includes hidden files, respects ignore rules and excludes version-control metadata.
An explicit path or positive `glob` can select ignored files; directory filters must be relative to `path` without `..`.

Use `path` for file collections such as `workspace://work/`, `sessions://current/executions/output/`, `niwa://docs/` or a selected `skill://` package.
`memory://` excludes `memory://journal/`; search them separately.
At `skill://`, `mcp://` or a selected MCP server, search catalog rows, not bodies.
Omit file filters for these catalogs, `niwa://presets/`, `niwa://models/` and exact `info://MANUAL/NODE` searches.
`tools://` searches callable summaries and `artifact://` searches text views, not linked files.
`workspace://history/` searches saved root conversations; `sessions://SID/history/` searches one root across archives.
Use `sessions://current/history/root` for live text or an exact retained-agent path below it for that conversation.
`sessions://SID/agents/` searches activity, not results; `workspace://inbox/` searches stored receipts, not live provider views.

`offset` and `head_limit` page unordered output lines, including headings and context.
Content stops at 1,000 matches per file even with `head_limit=0`.
For a long-line preview, read that source line with `limit=1` and follow its `char_offset` hints.
After a timeout (default 20 seconds) or the 200 KiB output cap, narrow the search rather than paging partial results.
See `niwa://docs/tools/files.md` for more collections, aliases, counts and limits.
