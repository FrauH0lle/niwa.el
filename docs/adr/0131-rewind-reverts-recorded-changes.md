# Rewind prepares recorded file reversals

Rewind also offers [workspace snapshot candidates](../sessions.md#rewind); exact tool records retain precedence.

Status: accepted. Revises the file policy in ADR 0072 and the objection to
independent conversation sessions in ADR 0091.

## Decision

Rewind commits the conversation under [ADR 0072](0072-make-rewind-in-place-undo.md).
Its Emacs file review prepares text reversals without modifying checkout files,
visiting buffers or the index. The user can compare a proposal in Ediff,
transfer selected differences, and save through normal Emacs commands. The
browser's conversation-only Rewind skips working file reads. Redo republishes
conversation history, not checkout files: publication does not prove what the
user chose to transfer or save.

Use the checked local apply-patch operation's before and after bytes and mode,
not a file observed at the end of a turn. Within a turn, known operations must
form a contiguous chain. User-revised patches, breaks in that chain, and
legacy turn snapshots have no single attributable result. Their paths are
held, as are dirty visiting buffers, remote files, links, creations, deletions
and binary changes. For paths with proof, walk the discarded turns newest
first while each exact postimage matches. If an older operation doesn't match,
show the exact newer suffix as prepared and name the older hold. If the newest
operation doesn't match, prepare nothing: a deliberate human save of its
preimage is not permission to skip it and reverse an earlier operation.

Operation evidence uses the existing literal `file-history` backups, marked as
operation-proven in their snapshot entries. For both engines, Direct Chat also
captures the saved workspace at request admission and turn settlement. The
private Git store under Niwa's user state directory uses the project's index
and ignore rules only to list eligible paths. It never writes the project's
index or refs. Only the snapshot Git child receives the private index and
commit identity. Pipe writes and waits can dispatch unrelated commands that
must keep their own Git environment. Turn pairs are keyed by fork-point
identity, so reusing a turn number cannot inherit a discarded checkpoint.

Workspace differences are unselected candidates, not evidence that Bash,
Eval, or an agent authored them. Within a file, subtract a checked tool edit
from the candidate; hold the candidate if it cannot be separated or the tool
hunk no longer matches at the end of the turn. Snapshots
skip ignored files, Niwa session storage, dependency and cache directories,
links, and files over 1 MiB. Remote
workspaces, missing Git, and failed or timed-out captures fall back to exact
review. A capture timeout disables further captures for that live session.
Unsaved buffers, writes outside the workspace and network effects are
not covered. Note Apply and its explicit per-note revert keep their contracts.

## Rationale and evidence

A human save might race the pinned writer's rename after its last comparison.
The old transaction could not preserve that save. Rewind does not need to own
the write: preparing a review separates turn attribution from Emacs's normal
save and external-change checks. An exact chain also avoids attributing the
human text between tool operations to the tool. A turn's final snapshot alone
cannot distinguish those cases.

The rejection of a session per directive in
[ADR 0091](0091-render-directive-turns-in-the-shared-session-view.md) depended on
competing whole-file checkpoint restores. Checked reversal removes that
objection: a conversation may own a session without silently undoing another
session's unrelated work. Note conversations use those independent sessions.
Their applied changes belong to the preparing request's reserved turn, even
when the user applies them later. Rewinding before the first turn returns the
notes to unsent without deleting their text, anchors or session links. The
workspace store's existing Rewind intent settles that lifecycle change and
clears proposals from discarded turns, including after a crash. Sending an
unsent zero-turn note starts again in the same session. ADR 0132 later removes
directive-specific rendering; old saved directive turns are ordinary turns.
`note-write` suggestions retain their originating session/turn after application,
even without a note conversation link. Rewind clears waiting suggestions and
applied references owned by discarded turns before those turn numbers can be
reused. References do not pin ordinary chats; reverting after their deletion
or expiry refuses without touching source.

## Decision history

ADR 0072 originally restored whole captured files, including external edits.
The first revision of this ADR made conflict-checked reversals the default,
retained force as a separate snapshot restore, and later added a staged smerge
resolution. The conversation and checkout were still committed together.
A real local write could still race an external save at rename. The non-writing
review removes that transaction and both of its fallbacks. Note revert retains
its independent per-turn policy; this decision does not change it.

Removing directive records also removed the pipeline step that recorded
untracked effects, because it was gated on a directive. A note turn running
`sed -i` then rewound as "Checkpoint coverage: complete" and silently kept the
shell change. The step now records for every request, and the effects persist
per turn on the session rather than on a directive attempt.
