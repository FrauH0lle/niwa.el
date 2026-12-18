Read a file or resource, not a wildcard or filesystem directory.
Ordinary files reflect saved contents, not unsaved buffer edits.
Text starts at line 1 and defaults to 2000 lines; over 512 KiB, specify `offset` or `limit`.
Output is capped at 50 Ki characters and 2000 characters per line.
Follow the returned continuation for the next page or the rest of a line (`char_offset` counts decoded characters, not bytes).
An unchanged repeat read may return a notice instead of the contents.

See `niwa://docs/tools/resources.md` for the common resource inventory; access depends on the caller and operation.
`workspace://` and `sessions://current` link to workspace and session resources.
`tools://` lists callable tools and their routes; `skill://` lists guidance, not permission to invoke it.
Inspection-only access covers the offered addresses, not every linked record.
Use a stored Inbox thread link as `thread`, not an event or view link.
Each page of an Inbox view, exact MCP resource or subscription quota makes a fresh request.

PNG, JPEG, GIF, WEBP and PDF delivery depends on model and backend support.
A media envelope alone does not show the contents.
See `niwa://docs/tools/files.md` for resource aliases, JSON selection, PDF rendering, resizing and fallback.
If the manual is unavailable, use only the known contract or report the missing guidance.
