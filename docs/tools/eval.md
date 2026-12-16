# Eval specialists

Specialist tools that are not native tools are called from live Eval:

```elisp
(niwa-call-tool "NAME" :ARG VALUE ...)
```

Arguments are keyword/value pairs. Use vectors for arrays, keyword plists for
objects, and `t` or `:json-false` for booleans.

Read `tools://` for the current catalog. Glob matches names and Grep searches
summaries. Follow a returned link for arguments, restrictions and the calling
route. If Read itself is deferred, use live Eval:

```elisp
(niwa-call-tool "Read" :file_path "tools://")
```

Discovery grants nothing. An inspection-only Read accepts only the advertised
addresses. Availability is checked again at execution.

Call a specialist directly when the tool is natively offered; otherwise use
`niwa-call-tool`.
