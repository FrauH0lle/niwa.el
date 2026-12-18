Find definitions by name pattern with a local file's xref backend.
`file_path` selects the backend and project context, not a filter on `file:line: summary` results.
Pattern syntax and coverage depend on the backend; Emacs Lisp searches symbols known to the running Emacs.
No matches, missing backends and missing tags tables return diagnostics, not tool errors.
For remote workspaces or a missing index, use `imenu` for one file or `grep` for source text.
