# eval specialists

Specialist tools that are not native tools are called from live eval:

```elisp
(niwa-call-tool "NAME" :ARG VALUE ...)
```

Arguments are keyword/value pairs. Use vectors for arrays, keyword plists for
objects, and `t` or `:json-false` for booleans.

Read `tools://` for the current catalog. glob matches names and grep searches
summaries. Follow a returned link for arguments, restrictions and the calling
route. If read itself is deferred, use live eval:

```elisp
(niwa-call-tool "read" :file_path "tools://")
```

Discovery grants nothing. An inspection-only read accepts only the advertised
addresses. Availability is checked again at execution.

Call a specialist directly when the tool is natively offered; otherwise use
`niwa-call-tool`.
