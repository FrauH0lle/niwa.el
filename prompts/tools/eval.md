Evaluate one Emacs Lisp form (`progn` for multiple forms).
`live` (default) runs inside the editor with its buffers and authority.
Minibuffer questions and passphrase prompts fail rather than waiting.
Arbitrary Lisp is not mediated by tool hooks or sandboxed.
Authorized Lisp can do work without a dedicated tool.
Do not use eval to bypass a tool denial.

Only live eval can call Niwa tools.
Read `tools://` for available tools and `tools://NAME` for arguments and invocation routes.
Call skill directly when offered natively, like other native tools.
For tools offered through eval, use `niwa-call-tool`:

```elisp
(let ((text (niwa-call-tool "read" :file_path "README.md")))
  (if (stringp text) (length text) text))
```

Pass keyword/value pairs, vectors for arrays, keyword plists for objects and `t` or `:json-false` for booleans.
Each call runs through the normal tool checks, appears in the transcript and waits for a result or yield.
It returns the tool's Lisp value or signals `niwa-tool-error`, which stops evaluation unless caught with `condition-case`.
Lookup misses can be ordinary results, including empty strings or diagnostics.
Skill results reach the model even if Lisp discards them or a later form fails.
Interrupting the turn cancels pending work where possible; completed effects are neither undone nor replayed.

`batch` starts a separate unconfined `emacs -Q --batch` process with the current load path but no editor state or tool bridge.
It is unavailable on remote targets.
Use `execution-io` or `execution-stop` for a yielded batch call.
Results print shared objects once (`#1=` defines, `#1#` refers); bind `print-circle` to `t` when printing them yourself.
See `niwa://docs/tools/eval.md` for specialist calls and `niwa://docs/tools/execution.md` for process and state details.
