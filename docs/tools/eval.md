# eval specialists

Specialist tools that are not native tools are called from live eval:

```elisp
(niwa-call-tool "NAME" :ARG VALUE ...)
```

Arguments are keyword/value pairs.
Use vectors for arrays, keyword plists for objects, and `t` or `:json-false` for booleans.
The call waits for a result or yield, then returns the tool's Lisp value.
Failure signals `niwa-tool-error` and stops evaluation unless handled with `condition-case`.
Not every negative answer signals an error: `emacs-find` can return an empty string, and `emacs-describe`, `imenu` and xref tools can return a diagnostic instead of a match.

Read `tools://` for the current catalog; glob matches names and grep searches summaries.
Follow a returned link for arguments, restrictions and the calling route.
If read itself is deferred, use live eval:

```elisp
(niwa-call-tool "read" :file_path "tools://")
```

Discovery grants nothing; an inspection-only read accepts only the advertised addresses.
Availability is checked again at execution.
Call a specialist directly when offered natively; otherwise use `niwa-call-tool` if offered.

When `tools://skill` offers live eval, for example:

```elisp
(progn (niwa-call-tool "skill" :name "review") t)
```

The form returns `t`.
Eval also delivers the prepared instructions or the fork's report, even if a later form fails.
Use `skill://` to inspect skills without invoking them.
