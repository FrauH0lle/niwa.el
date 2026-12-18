# Evaluate Lisp and call Niwa tools through one tool

Status: accepted. Supersedes [ADR 0111](0111-run-programmatic-tool-calls-in-a-closed-machine.md)
and [ADR 0133](0133-add-persistent-sandbox-eval.md).

Niwa no longer uses a closed language or a persistent confined child for
composition. `eval` runs ordinary Lisp in the editor (`live`) or a new
unconfined `emacs -Q --batch` process (`batch`). Live Lisp can call Niwa tools
with `(niwa-call-tool "read" :file_path "README.md")`. Those calls use the
ordinary tool pipeline and retain child rows. Arbitrary Lisp is not mediated
by tool hooks. Historical ToolCall rows remain readable but cannot execute.

`tools://` describes the receiving caller's native and live eval routes from
the existing rosters, without loading schemas. This keeps contracts reachable
through native read in Standard and via live eval in Minimal. A contract is not a
grant: each bridge child must still be callable at dispatch. Without eval,
only callers with promotion authority can receive catalog specialists as
native tools. The catalog and current restrictions still apply. Independently
native tools, including `skill` where offered, are not bridge promotions.

Successful `skill` children return their post-hook value to Lisp and deliver
it separately in the Eval result. Ordinary output limits apply to the rest
of the expression, not to the instructions or fork report. The transcript
records the prefix length for bounded evidence after restore.

The closed interpreter and its checkpoints were useful when Niwa treated
code composition as a separate confinement boundary. Now that admitted work
runs with the process's authority, they duplicate Lisp, add a second tool
language, and maintain a second recovery path. As in
[Pi codemode](https://docs.pi.dev/latest/codemode), a language sequences tool
operations without turning those operations into reversible computations.
Niwa uses Emacs Lisp rather than Pi's JavaScript or Pi's sandbox model.

## Decision history

Full exposed a larger native roster. With `tools://` and live eval, both
[built-in presets](../tools.md#discovery-and-stable-native-tools) can offer
the same permitted tools without sending every schema. The former Lean preset
became Standard, replacing Full as the interactive default. Minimal replaces
Bash for autonomous work. Neither inherits Full's native promotion grant when
Plan removes eval.

`skill` used to require a native offer: a composed expression could discard
its instructions after activating the skill. Separating delivery from Lisp's
return value removes that failure without restricting composition or adding
a native tool to either preset. Literal-call detection is for display only.

`ToolSearch` formerly served contracts and its presence also identified
callers entitled to native promotion. Removing the name alone stranded
specialists for some roles without Eval; promoting every catalog would widen
access for others. Separate promotion authority from `tools://` discovery.

The bridge originally checked membership against the roster captured when
Eval began. A previous child could withdraw a tool and a later child could
still call it. Retain the admission check and recheck current membership on
the main thread before passing each child to the ordinary pipeline.

Claude root turns formerly froze promotions before applying an explicit
skill's restriction. In Plan this exposed specialists absent from gptel's
offer. Apply preparation before freezing and recheck promotions at dispatch:
otherwise removing a discovery tool can either strand authorized inspection
or leave a stale promotion usable after narrowing.
