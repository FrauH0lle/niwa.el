# Evaluate Lisp and call Niwa tools through one tool

Status: accepted. Supersedes [ADR 0111](0111-run-programmatic-tool-calls-in-a-closed-machine.md)
and [ADR 0133](0133-add-persistent-sandbox-eval.md).

Niwa no longer uses a closed language or a persistent confined child for
composition. `Eval` runs ordinary Lisp in the editor (`live`) or a new
unconfined `emacs -Q --batch` process (`batch`). Live Lisp can call Niwa tools
with `(niwa-call-tool "Read" :file_path "README.md")`. Those calls use the
ordinary tool pipeline and retain child rows. Arbitrary Lisp is not mediated
by tool hooks. Historical ToolCall rows remain readable but cannot execute.

The closed interpreter and its checkpoints were useful when Niwa treated
code composition as a separate confinement boundary. Now that admitted work
runs with the process's authority, they duplicate Lisp, add a second tool
language, and maintain a second recovery path. As in
[Pi codemode](https://docs.pi.dev/latest/codemode), a language sequences tool
operations without turning those operations into reversible computations.
Niwa uses Emacs Lisp rather than Pi's JavaScript or Pi's sandbox model.
