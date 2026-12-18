# Use one patch-oriented file mutation tool

Status: accepted

The apply-patch review decision is superseded by [ADR 0139](0139-run-admitted-work-with-deployment-access.md).

## Current decision

`apply-patch` is the single model-facing text file mutation tool. One payload
describes a multi-file change set using Add, Update, Delete and Move operations.
Ordinary calls run without a per-call prompt. The pipeline checks both ends
of a move before applying the changes in one rollback-backed transaction.
The [tool reference](../tools/applypatch.md) owns matching and operation syntax.

Add writes a whole file, possibly empty. Both Add and Move can replace an
existing text file. Review marks overwrites and shows the old lines for Add.
The transaction rechecks the planned snapshots, including both ends of a Move.
Rewind can use checked in-place replacements but not a creation or deletion.
Remote artifact writes use the origin's file list and content hashes; a stale
destination fails the patch instead of retrying against unseen content.

`niwa-change` owns the shared file/buffer transaction used by apply-patch,
note changes, Rewind and memory consolidation. Consumers
may supply expected-before snapshots and current target ownership. Recovery
restores only this transaction's exact intended after-state; intervening disk
or unsaved-buffer edits remain intact and produce incomplete-recovery reporting.
Ownership checks also fence rollback, and a quit rolls back before cancellation
propagates.

Memory application supplies a target mutation callback for forward writes and
rollback. It checks snapshots and claim authority under the target-side lock
used by takeover. The transaction retains buffer synchronization and recovery
reporting.

## Rationale and alternatives

Separate Edit, Write and MkDir tools split a model's intended change set into
unrelated operations. One patch preserves that intent and supports aggregate
review. The cost is that permissions, snapshots and review state must understand
every affected source and destination rather than one path at a time.

A client-side ownership predicate alone cannot stop a filesystem operation
delayed past its claim's settlement. Target-side guarded mutations keep memory
application and takeover under the same authority boundary.

## Consequences

Selection changes the applied subset, but permissions and snapshots still cover
the affected paths. An application failure triggers recovery; an incomplete
rollback remains an explicit failure rather than a claim of atomic success.
Review must leave the user able to inspect conflicts and preserve intervening
work. [ADR 0109](0109-edit-patch-changes-side-by-side.md) defines staged editing.
Detailed conflict exceptions stay in the native review. A remote refusal sends
an actionable explanation and an explicit incomplete-rollback warning, not the
exception text: even a relative patch operand can produce an exception naming
private absolute host paths. The browser diff continues to use authored operands.

## Decision history

Add originally refused an existing target and required at least one line, and
Move refused an existing destination, so replacing a file meant an Update with
its complete old contents. Following Codex's whole-file operations avoids
repeating the old text or splitting replacement into two non-atomic calls.
The tradeoff is that a mistaken destination can replace unrelated text; the
unsaved-buffer and stale-state checks cannot detect a mistaken path.

ADR 0092 replaced the separate Edit, Write and MkDir model tools with ApplyPatch.
The tool became `apply-patch` across native calls, the `eval` bridge and hooks.
Keeping an alias would let a call bypass an exact hook matcher. Historical
calls retain their recorded names; structured grants and exact frozen tool
matchers migrate together.

The original rollback restored snapshots unconditionally. Tests reproduced a
buffer synchronization hook writing an intervening edit and then failing;
unconditional recovery would erase that work. Exact-after-state checks replaced
that behavior, with incomplete-recovery reporting when bytes or buffers have
moved. Memory's target mutation callback then supplied the lock-bound ownership
check that a delayed client-side predicate could not provide.
