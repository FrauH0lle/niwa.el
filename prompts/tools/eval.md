Evaluate one Emacs Lisp form. Use `progn` for multiple forms.

- `live` (default) runs inside the editor. Read live buffers and state, or call
  a Niwa tool with `(niwa-call-tool "Read" :file_path "README.md")`. ToolSearch
  shows specialist signatures. Call tools directly when their native schemas
  are offered; call Skill directly to load instructions.
- `batch` starts a separate unconfined `emacs -Q --batch` process for each
  invocation, with the current load path. It has no running editor state or
  tool bridge. Use WriteStdin, ListExecutions or StopExecution for a yielded
  execution. Remote targets do not support batch Eval.

```elisp
(let ((text (niwa-call-tool "Read" :file_path "README.md")))
  (if (stringp text) (length text) text))
```

Call arguments are keyword/value pairs. Use vectors for arrays, keyword plists
for objects, `t`/`:json-false` for booleans. A call returns the tool's Lisp
value. Failure signals `niwa-tool-error` and stops evaluation unless handled
with `condition-case`. Children run the ordinary tool pipeline
and have inspectable transcript rows. Async calls wait for a result or yield
without keeping the command loop busy. Interrupting the turn stops evaluation
and cancels pending work where possible. Continuing the conversation does not
replay the expression or undo completed effects.

Arbitrary Lisp is not mediated by tool hooks. Native Lisp runs with the
process's authority; it is not sandboxed. Keep editor work short. Do not use
Eval to work around a tool denial. For slow local Lisp computation use batch.
Live Eval cannot ask minibuffer questions: they and passphrase prompts signal
an error.

The result prints shared structure once: `#1=` labels an object and `#1#`
refers to it. Printing inside the form does not; bind `print-circle` to `t`
before printing a function, closure or struct yourself.
