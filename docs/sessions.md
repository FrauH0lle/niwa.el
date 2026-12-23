# Sessions and persistence

Sessions retain conversation, request configuration, agent state, and captured
filesystem changes across saves and resumes. Project and file-workspace sessions
publish state through the same portable lease on their execution target.
Compaction, Rewind, and Fork each preserve different parts of that state.

## Note conversations

An explicit note send creates an independent session, not a fork of the active
chat. A batch of unsent notes shares one session. The workspace instruction
store links the conversation through each note's `niwa-note-session-id`; the normal session
transcript and file-change history own the conversation. Reopening a sent note
resumes that session. Closing its child frame or terminal side window leaves
the session and composer draft alive.

The base preset defaults to `niwa-standard` and can be changed normally.
The note's **Settings** transient selects the preset and opens the chat selector
for model and effort. Before send these choices persist on the workspace note;
after send they update its live session. For a new batch, outer notes must
agree on all three choices. Descendants inherit omitted choices. Selecting the
provider's default effort explicitly is different from leaving effort to the
preset. Conflicts stop the send before draft creation. A durable note
layer reapplies isolation, input recording and conversation keys after preset
changes and resume, without replacing the base preset's `:system` or tools.
It filters only the `journal`, `active-goal` and `goal-policy` prompt components.
The session uses ordinary editing tools, with bash targeted at the Note draft
and source patches prepared for Note Apply. Both built-ins select project
instructions, the memory index, environment and long-running work.
Standard also selects the compact skill catalog. Custom presets may select
tool, skill and resource observations.
The conversation excludes journal digests, another chat's history,
unrelated notes, the workspace-wide changed-file reminder, the active Goal and
Goal policy. Explicit note/ref mentions in the note text expand once at send time; the
captured code and attachments cannot expand further mentions after reload.
Other authored mentions use the ordinary request-time attachment path.
`C-c C-v` in the note view opens the
session's retained numbered JSON files under `note-input/`: every assembled API request, or the
native provider's system text and submitted content, in dispatch order as
separate JSON documents. This includes follow-ups, captured at
dispatch rather than regenerated from later source edits.

The hint above the composer shows `C-c C-z close`, adding
`C-c C-a apply · C-c C-g merge` while a prepared change waits. Closing preserves
the draft. Requests for revisions use the ordinary composer.

Ordinary filesystem and TRAMP source patches from apply-patch become prepared
changes, not writes or pending provider callbacks. Their preparation-time base
and proposal persist on the workspace note record. A batch proposal attaches only
to the notes whose code it changes; auxiliary files travel with that proposal.
If none of the session's noted code is touched, it attaches to all session notes
so work such as extraction into a new file remains available. The latest proposal
replaces those notes' waiting change; the ordinary tool transcript retains earlier proposals.
Resource-address patches keep the normal apply-patch path.

User apply and confirmed manual merge record the actual application-time pair
in the originating session's existing `:file-snapshots` history, keyed by the turn that
prepared the change, not whichever turn is current when it is applied. Each
path entry uses `:version`, `:backup-time`, `:pre-backup-name` and `:backup-name`;
the names address literal-byte SHA-256 backups under `file-history/`. Manual
merges use captured visiting text, including unsaved edits, as their pre-image.
Existing capture gaps remain gaps. Reusing a turn's earlier pre-image requires
the pre-apply bytes to match that turn's last captured result; intervening edits
instead leave a gap, so whole-turn reversal cannot claim the user's work.
A preparation that made no write does not
claim subsequent user edits as a note change. Confirming a partial detailed
review records only accepted paths and drops the rest of the waiting proposal.
Notes retain deduplicated session/turn references to their applied changes.
For suggestions prepared outside the note's own conversation, each reference
also names the literal-byte backups just before and after that application.
Note revert uses only those paths and copies, not the main chat's whole turn,
so its other edits, including earlier edits to the same file, survive.
Live and recently closed notes retain these backups across session saves.
If an existing workspace notes store has not loaded, session saves keep all
file-history backups until their note references can be checked. An absent
store has no such references and does not prevent cleanup.
The references survive closing and restoring a note, but do not extend session retention.
If the originating chat was deleted or expired, revert refuses clearly without
touching source files.

Rewind uses only this conversation's applied pairs. Rewinding before its first
turn leaves its notes unsent, preserving their current text, anchors and session
links. Sending again starts a new first turn in that same session. Waiting
proposals and applied-change references from discarded turns are cleared,
including main-chat `note-write` suggestions without a note conversation link.
These changes settle through the
workspace store's durable Rewind intent, including for unvisited and recently
closed notes; restoring a closed note then restores its unsent state.

`niwa-note-revert-change` reverses one selected applied turn using these actual
before/after pairs and the shared refuse-if-changed engine. It checks every path
before the ordinary patch transaction writes anything. Disjoint later edits
survive; overlaps report current file/line ranges and leave all files unchanged.
Uncaptured changes refuse rather than guessing. Apply and revert use visiting
buffer text, preserving disjoint unsaved edits in the result written to source.
The pinned writer moves an existing entry aside before comparing its bytes and
mode. It publishes only into a vacant name using a hard link, or leaves the name
vacant for a deletion. If the check fails, it restores the displaced entry only
if the name is still vacant. A newer save at the original name stays there, and
the conflict names any displaced file kept for recovery. Rollback checks the
published file's device and inode as well as its bytes and mode, so an editor
save that replaced it survives even when the saved content is identical.
Compare the two before retrying. If the helper stops mid-operation, look for
the original filename in a sibling `.niwa-displaced-*` directory. Do not
overwrite a newer save when recovering it. On a filesystem without hard links,
publication refuses rather than overwriting; recovery may require moving the
preserved file manually.
This is not atomic compare-and-replace and cannot exclude writes through a file
descriptor opened before the entry was moved.
If a visiting buffer has characters its file coding cannot write, both commands
refuse and ask the user to save with a suitable coding first.
Both commands first observe the workspace store and resolve the note's UUID
again, so another client's newer waiting, applied or closed state is used.
File history records bytes, not modes; existing modes survive and a restored
deleted file uses the default mode. Revert neither discards transcript turns nor
changes their history. Successful reversal restores a done note from recently
closed; a refused reversal leaves it closed. Deletion itself never undoes code.

Original note conversations are excluded from ordinary live and saved chat
selection. Cleanup and saved-session deletion preserve them while any live,
stashed or recently closed note references them. After the last note leaves the
store, its conversation becomes eligible for normal age-based cleanup, without
the newest ordinary-session retention floor. Note conversations never consume
that floor. Reference checks preserve dirty state and combine loaded records
with one local store read per sweep, bounded to 16 MiB. An unloaded workspace,
remote root, absent, oversized, unsupported or unreadable store retains its note
conversations rather than risking history loss; chooser filtering adds no store I/O.
Missing or malformed session metadata also requires a reference check, using
the session directory's stable ID rather than trusting a missing note marker.
Explicit Conversation and Worktree forks remain ordinary discoverable sessions
without the note layer, and follow ordinary cleanup rules.
The notes list's `s` action sends or
reopens its selected note, and its working state uses cached live session state.

## Historical directive turns

Old saved sessions may contain former directive turns. Resume shows them as
ordinary turns through the normal transcript/GPTEL_BOUNDS path, and ordinary
request assembly includes them in model context. There is no special directive
card, exclusion, frozen-history inspector, or capture-gap reader. Existing hidden
audit records use ordinary audit rendering, not decoded directive cards.

Every accepted request reserves its turn identity before tools run, and that
same identity keys pre-turn snapshots, transcript metadata, and the prompt/Rewind
index. Old reference/directive data is not converted into notes, either on
resume or by the standalone session migration script. Old instruction snapshots
are ignored on resume, not imported or deleted.

Sessions materialize lazily and save at turn settlement, including errors and
aborts. Compaction rotates segments rather than rewriting in place.

Transcript bounds are serialized without Lisp printer length or depth limits.
On restoration, sanitation of malformed bounds keeps the surviving ranges
anchored while rewriting the property drawer, so hidden metadata does not become
visible merely because the drawer changes size. Dotted or circular bounds lists
are discarded at the malformed level (the whole bounds list, an entry, or a
range), retaining valid sibling ranges. Entry property names must be symbols.
Missing ranges in an already truncated transcript cannot be recovered from the
bounds alone.

Request cancellation is terminal before cleanup callbacks run. Later canceller
registrations run immediately rather than reopening the request. Tool dispatch
rejects a cancelled request even if cancellation happened before any tool ran.
Public abort uses the same terminal cancellation boundary while preserving the
request reservation and file snapshots until pending durable settlement finishes.

Artifacts, whiteboards and documents live in the workspace
[artifact store](view.md#artifact-store), not in a session. A session persists
only the ids of the artifacts attached to it, so Resume, Save As, Fork and
Rewind neither copy nor roll them back. See
[shared editing](shared-editing.md) for item leases, pending browser drafts,
operation retries, and native exports.

Notes likewise live in the workspace's instruction store,
`<workspace>/.niwa/state/instructions.eld`
([ADR 0130](adr/0130-keep-instructions-in-a-workspace-store.md)). A session
writes no instruction snapshots; the `instructions/` files of sessions saved by
older versions are ignored.

Conversation compaction has its own doc in
[`compaction.md`](compaction.md). This page describes the session
persistence contract that compaction relies on.

A root data buffer owns one live session epoch. Fresh initialization emits
`SessionStart(startup)`, restoration emits `SessionStart(resume)`, and the
epoch ends with one `SessionEnd`: `kill-buffer` when the data buffer is killed,
or `exit` when Emacs exits with the buffer still live. Successful `/clear` and root compaction
start `clear` and `compact` context epochs inside that same live epoch; they do
not emit `SessionEnd`. Their hook context is appended as a new snapshot and is
consumed by the next accepted root input, except automatic compaction attaches
compact-start context to its already-pending request.

A failed fresh initialization retains neither the named data buffer nor its
companion view. Buffer-local cleanup hooks unwind any lifecycle state installed
before the failure, and retrying the same session name starts from a new buffer.
`niwa-chat-discard-buffers` owns this cleanup for both fresh initialization
and failed browser-requested session creation. It attempts every cleanup hook
despite individual errors, then forces remaining buffers closed without queries.

Plan Summary is a root compaction and follows this rotation and context
epoch contract, in the planning session for Here and in its Worktree fork for
Worktree.

## Session identity and display names

Every new root session has a stable ID before it is saved, in the form
`2026-07-19T09-47-bf87b5dd793a`. Creation checks saved and live identities;
materialization refuses to reuse an occupied directory. Explicit display names
are independent of that ID. Unnamed sessions initially display the ID, including
Conversation and Worktree forks. Chooser labels include IDs so repeated titles
remain distinguishable.

The sidecar records `:origin` as `user` or `auto`. Timers and workspace
schedules that create a session, Router workers and Delegate tasks start as
`auto`. Workspace chat starts as `user`, even when it handles Router mail.
Save As and user-created forks start as `user` even from an automatic source.
A user message in Emacs or the browser, including queued input or steering,
permanently promotes an automatic session to `user`. Opening a session,
receiving mail or waking on a timer does not change its origin. This affects
[cleanup](#auto-cleanup) and [lobby grouping](collaboration.md#the-lobby),
not permissions or task ownership.

First/latest user-message previews use the transcript prompt index in `niwa-prompt-index.el`
for both live saves and restore repair publications. Harness mailbox deliveries
(MAIL, RESULT, execution and monitor events) are structural transcript spans,
not authored prompts, even though providers receive them in the user role.
The chooser and collaboration lobby consume these sidecar previews; naming uses
the separately recorded authored input below.

The first accepted model-bound authored prompt starts one asynchronous title
request using the `naming` workload, which defaults to the `fast` tier. It runs
as an isolated text request in a private buffer (a short-lived native conversation
for Claude), with no tools, conversation history, skill/file/hook expansion, or
context injection. Local commands, rejected submissions, automatic continuations,
generated turns such as a note send, retained agents, and transient
conversations do not trigger naming.

Naming sends at most 2,000 input characters, requests a descriptive title in the
user's language (1–4 words), and enforces at most four whitespace-separated words
and a 60-character display limit. These limits do not apply to manual names.
The title request inherits the session's streaming choice and collects streamed
chunks until it completes, so a backend that rejects a non-streaming request can
still answer it.
The provider has 30 seconds to reply, counted from submission of the prompt.
Provider startup is bounded separately by its own lifecycle (30 seconds for a
Claude native conversation), so a slow start does not consume the reply time;
the deadline stops when the reply arrives, even if the title then waits for
publication. The sidecar's `:naming-state` is `pending`, `attempted`, or
`explicit`. An automatic attempt changes `pending` to `attempted` and records
its bounded, property-free authored input in `:naming-input` before inference;
a saved consumed attempt is not retried on resume. Only `attempted` may carry
input, and it may be `nil` when none was recorded, as in migrated sessions.
Explicit creation, manual rename, and Save As establish `explicit` ownership
and drop the input. Fork children start `pending` without input; compaction
keeps it.

When the configured `naming` provider is positively unavailable, the title
request falls back once to the root session's own backend and model, with the
session's reasoning effort when that model supports it. Unavailability is
established only by structured evidence: the provider's own readiness check
(stale Codex credentials, a missing Claude runtime), a Claude launch check
(missing subscription sign-in or an outdated executable), HTTP 401/403, the
provider codes `invalid_api_key` and `model_not_available`, or ACP's
authentication-required error during startup (its code is also JSON-RPC's
generic server error, so it does not count once the prompt was sent). A
timeout, cancellation, unusable reply, unknown model or other configuration
error, or publication failure never falls back, and nothing
falls back to an identical provider. The fallback changes neither the session's
provider nor its preset.

`M-x niwa-retry-session-naming` repeats a title request from a chat or view
buffer, using the recorded input. When no input was recorded it asks for a
description; a prefix argument always asks. It never substitutes the session
picker's first-message preview or conversation history. Retry replaces a title
request in flight, requires session mutation authority, and refuses explicit
names and transient conversations.

A successful `/clear` cancels the old segment's naming operation and persists
`pending` for automatically managed names with the new segment. The existing
title remains visible until the next accepted authored prompt supplies its
replacement; old history is not naming input. Explicit names survive clear.

A `/clear` also closes a *chat*: the run of segments between two clears, while
compaction rotates segments within one chat. The sidecar's `:chapters` records,
in the same commit, the closing chat's last segment, its title at that moment
(nil under an explicit name, which titles every chat alike) and when it closed;
a failed clear records nothing. An untitled chat is labelled by its first
prompt. Fork and Rewind keep only the chats closed before their target
segment, so a later clear appends in order; Save As keeps all, and restoring
an earlier published head restores the record with the rest of its sidecar. The resume
picker counts chats rather than segments, from the sidecar alone; it reads no
segment files. Resuming, taking over or switching to a session with several
chats then asks which chat to open, newest first. `Continue` on the current
chat, the default, resumes as before. `Fork` on an earlier chat opens the
session at that chat's last segment and arms a Conversation Fork from its last
assistant response, so the next prompt starts a new session and the original
stays unchanged; cancelling the fork arms nothing further. A read-only join is
not asked.
The collaboration viewer uses these same chat descriptors to group lazy
archived-segment disclosures and mark the live conversation. Owner links can
rename through Session settings or the lobby; both use the native naming writer,
preserve the session ID, and update room titles and connected lobby listings.
Compaction does not rearm naming. A failed clear leaves naming eligibility
unchanged; failures after a committed transition do not roll it back.
Keyboard quit is deferred during clear publication and recovery so it cannot
separate a durable commit from its bookkeeping; target I/O can delay cancellation.
An explicit name, manual rename, or root-buffer teardown also cancels pending naming.
Every terminal attempt is one `session-naming` telemetry event: `renamed` on
success, otherwise the failure outcome with a categorical `:error-class`
(`provider`, `unavailable`, `aborted`, `validation`, `timeout`, `cancelled`, or
the local error symbol). The event covers the whole operation, including a
fallback: `:fallback t` marks one, and the outcome is the last provider's.
`:trigger` is `automatic` or `retry`, and a failure adds its `:stage` (`start`,
`startup`, or `response`). `cancelled` reports an attempt dropped before
dispatch because the transport was unavailable; an attempt the user ends by
renaming the session, retrying, or closing its root buffer records nothing.
Provider failures add the provider's status, structured error type, and error
code; provider message text is never recorded. Failures keep the previous title
(initially the ID) without interrupting the conversation and leave a
`session-naming` recovery notice. For the host and owners it names each
attempted provider, the stage, a bounded cause, and the retry command; an HTTP
provider's message text is never shown, as it can echo credentials. Other
collaboration readers see only "Automatic session naming failed". A successful
title, manual rename, or Save As name clears the notice.
Transport and publication scheduling defer metadata work until it can run safely.

`niwa-rename-session` accepts readable Unicode names and normalizes whitespace.
It updates the persisted name and buffer/view presentation, without moving files.
Save As creates a new identity with the explicitly supplied display name.

The closed sidecar schema is `v0.14.0`, including recovery issues, retained input
and pause state, naming input, closed chats (`:chapters`),
the ids of attached [store artifacts](view.md#artifact-store) (`:attached-artifacts`),
for an artifact's own conversation, that artifact's id (`:dedicated-artifact`),
its [wake-ups and their recent outcomes](tools.md#schedule) (`:schedules`),
and its latest late wake-up receipt (`:latest-late-delivery`), independent of
unread mail. The runtime rejects other versions; use the
[standalone migration command](#explicit-session-migration) to upgrade. Recovery records
contain issue messages, never credentials.

`:source-index manifest` identifies the transcript index in the same committed
publication. Each root segment, retained child and child archive has a `:range`
beside its published path and SHA-256. A range names `:conversation` (`"root"`
or the child's active logical filename), `:segment`, and half-open `:begin`
and `:end` offsets. The current whole-file ranges start at zero and count
decoded characters after the leading properties drawer, including hidden
records. A child archive uses its compact number; the active child follows
the highest archive, starting at one. Replay verifies the identity and extent
against the manifest and transcript bytes. Bare inspection of an incompatible
session verifies its bytes without replaying it.

Every retained-agent registry entry includes `:working-directory`: `nil` means
no override, while an absolute target-native directory string retains that
agent's own working directory without a client-specific TRAMP prefix. Resume
qualifies the stored path through the current execution target before rebuilding
the live record and its lazy conversation invocation. It does not infer an
override from a transcript file's location. Save As copies the override with the retained registry. Conversation
and Worktree forks still discard retained-agent identities under
[ADR 0062](adr/0062-do-not-clone-live-agents-into-session-forks.md).
Queued follow-ups retain text, bound mentions and attribution. Live
submission objects are excluded. Steering that still belongs to a request
reloads as requiring review, with automatic delivery paused; a restart never
resurrects a submitted request. Ordinary steering deliberately detached by an
interrupt remains pending, and its interrupt pause survives restore. The host
can resume it with `C-c C-r` instead of converting it in the cockpit.

Wake-ups are owned by the session that created them. The sidecar is their
source of truth: creating or cancelling one commits it before the tool returns,
and a firing removes it in the same commit that adds its `WAKE_UP` mailbox
record, so a crash after that commit cannot fire it again. Resuming a session
with this client holding its lease, or regaining the lease through a control
transfer, arms its pending wake-ups; a read-only buffer does not, and a buffer
that becomes a read-only follower after control moves elsewhere stops firing
them. Save As first commits the original and its index entry without them, and
only then writes the new session carrying them; if that clear fails, Save As
stops with an error before creating anything. If Save As fails before the new
session commits, the original commits its wake-ups back. After that commit,
only the new session owns them, even if the live buffer cannot adopt it.
A crash between the two commits can lose a wake-up but never
fire it twice. Conversation and Worktree forks start with none, so one wake-up
never fires in two conversations. Rewind and Restore
keep the session's current wake-ups: a restored head brings back neither a
fired nor a cancelled one.

Wake-ups also fire for sessions that are not open. An Emacs-wide index under
`niwa-user-dir` (`wake-ups/`, one file per session naming its directory)
lists every saved session holding a pending wake-up; it is a cache of the
sidecars. Closing such a session keeps its wake-ups scheduled. After startup,
`niwa-install` runs `niwa-schedule-restore` once Emacs is first idle;
it reads each indexed session's committed sidecar. Only an entry proven stale is removed: a malformed
entry file, a session directory missing below an ancestor this Emacs can
search, or a readable sidecar holding no pending wake-up. An entry file or
session that cannot be read now (permissions, an unreachable host) keeps its
entry with a warning and is retried at the next start. When a closed session's
wake-up is due, the sidecar is read again and the
session is resumed headlessly through the ordinary restore, without a window and
without interaction; a notice in the echo area names it, and the resumed buffer
delivers through the mailbox as above. A session that cannot be reopened is
retried after a minute with a warning. Exactly one Emacs fires: when another
client holds the lease, the reopened read-only buffer is closed again and that
holder fires; a later restore finds the firing recorded and does nothing.

[Workspace schedules](tools.md#workspace-schedules) are not stored with any
session. Each run creates an ordinary session in the workspace, named after the
schedule and the run's scheduled local time (`Triage 2026-11-23 07:00`), saved
before its first message is submitted and never displayed; when an open
session already has that name, as for a same-named schedule due at the same
time, a ` (2)`-style suffix keeps the run in a new session. Automatic cleanup
treats it like any other session. A second index under `niwa-user-dir`
(`workspace-schedules/`, one file per workspace naming its root) lists the
workspaces holding an active workspace schedule, kept apart from `wake-ups/`
because that restore drops entries it cannot read. `niwa-schedule-restore`
also reads it and arms the same timer, by the same proven-stale rule: an entry
goes only when its workspace is provably gone, or when its readable store holds
no active schedule on a re-read made after the entry is deleted; an
unreachable workspace keeps its entry. While Emacs runs, entries are only
added.


## Persistence flow

Project-session publication has one authoritative commit point: the published
head. Preparing a generation does not make it visible to readers. A failure
before head publication leaves the prior head authoritative; a committed head
remains published even if later lease normalization needs recovery.

```mermaid
flowchart TD
    A[Writable owner prepares a generation] --> B[Write immutable artifacts and manifest]
    B --> C{Ownership and candidate valid?}
    C -- No --> D[Refuse publication and retain prior head]
    C -- Yes --> E[Commit new published head]
    E --> F[Readers validate referenced manifest and bytes]
    F --> G[Restore data and render the view]
```

File-backed sessions use the same portable lease as project sessions. File
snapshots are captured at mutation boundaries; saving persists that evidence.
[Compaction](compaction.md), [Rewind](#rewind), and [Fork](#fork)
use the persistence contracts described in their sections.

## Session persistence

Persistence is split by ownership. `niwa-session-codec.el` owns the closed
sidecar schema and validation; `niwa-session-checkpoint.el` owns the committed
root projection and per-conversation mailbox consumption. `niwa-session-artifacts.el` owns paths,
artifacts, snapshots, and segment writes; `niwa-session-rewind.el` owns
restore plans and the Rewind transaction; and `niwa-session-fork.el` owns
Fork/Worktree projection and publication. `niwa-session-naming.el` owns
display names and background title requests. `niwa-session-collection.el`
owns idle publication scans and their session lifetime.
`niwa-session-persistence.el` owns lifecycle, resume, and locking.
`niwa-session-catalog.el` owns listing, the chooser, and stale-session cleanup.
`niwa-session-diagnostics.el` owns diagnostic appends.

Sessions auto-save lazily and at turn settlement under
`<workspace-root>/.niwa/sessions/<timestamp>-<12-hex-suffix>/`.
Ordinary model turns and awaited fork-skill turns share one
successful-turn transaction.  It advances the turn, records the token
baseline, saves before request teardown, runs `Stop`, ends request-local
policy scope and the request, and schedules queued follow-up delivery.
Error and abort settlement also save before request teardown, preserving partial
responses and request-local file checkpoints. `niwa-abort` additionally saves
from cleanup that runs even if cancellation signals an error or quit.
Deferred root-turn settlement on a materialized local session uses the same
publication queue as mid-turn checkpoints. It keeps admission held until
publication succeeds or fails definitively. A journal checkpoint requires
success; on failure terminal hooks still run, with
the save-failed cue and any frozen recovery batch retained. If takeover retires
an uncertain publication without acknowledgement, it cancels the deferred
settlement and releases admission without running the old turn's terminal hooks.
Opening, auto-saving, aborting, or closing a fresh zero-byte conversation does
not materialize it. Partial first-turn text and already materialized sessions
remain eligible for saving, including a previously saved session rewound empty.

When transport or event-loop breaks defer final-patch generation or settlement, the data buffer
remains busy until that terminal continuation completes or is cancelled. Abort
stops the provider but preserves the request reservation and file snapshots
needed by already pending settlement. The pending holds nest and release on
failure as well as success. Repeated or obsolete callbacks cannot tear down a
replacement request; captured patch evidence belongs to
the old request, not the new request's active presentation.

Emacs's native `auto-save-hook` checkpoints modified root and retained-agent data
buffers through their respective persistence writers. It follows Emacs's normal
auto-save scheduling, queues one coalesced opportunity per buffer, and allows
input between saves. Emacs auto-saves only after keyboard input, so while any
root or agent request is in flight a repeating timer runs the same checkpoint
every `niwa-session-checkpoint-interval` seconds (default 30); request
admission starts it, and it stops on the first tick that finds no request in
flight. Unattended Goal and agent turns therefore checkpoint mid-turn too; `nil`
leaves mid-turn checkpoints to Emacs auto-save alone. Each opportunity waits for transport availability and
pending input; settlement or an explicit save can absorb a queued checkpoint.
Exit cancels queued opportunities and flushes synchronously. Failed
writes remain eligible for retry even when the transcript write succeeded and
only the sidecar failed. Views and read-only inspection buffers do not write.
Project-agent checkpoints commit the sidecar along with retained transcript
writes in one publication so resume can see them; root auto-save also commits
outstanding batches
even when its text is unmodified.
These checkpoints preserve unfinished text without marking a turn completed.

The 30-second timer is not a minimum interval between all saves: native Emacs
auto-save adds opportunities according to its own input/idle settings. Retained
agents also debounce saves after tool-result cycles by
`niwa-agent-conversation-save-debounce` (default 2 seconds of idleness),
cancelling an earlier pending timer. These sources share modified-state
rechecks, and the warm-local checkpoint path permits at most one accepted job
per buffer; there is no fixed global maximum checkpoint frequency. The timer
and debounce values above are defaults, not a measurement of a running session.

Checkpoint preparation retains derived transcript structure, response bounds,
prompt units and audit spans per data buffer. Each consumer owns a change
frontier established by paired modification hooks; unchanged prefixes are reused,
and known leading metadata writes rebase body-relative coordinates. An
unobserved edit, changed source or restriction, reordered hooks, or an overlay
with modification hooks invalidates the relevant proof rather than trusting
cached text. Cloned buffers do not share proof ownership. Incomplete controls
and block-depth lookahead also prevent reuse across their unresolved dependency.
These are disposable computation caches, not durable state or lease authority.
Generated transcript storage disables font-lock and JIT fontification: the
rendered view owns normal presentation, and JIT's silent `fontified` writes
would invalidate otherwise valid change proofs after each edit. Raw transcript
inspection (`niwa-view-toggle-transcript` or switching buffers) and the
temporary data-buffer display behind `gptel-menu` remain unfontified. Enabling
gptel on storage also unregisters its Org JIT annotator and disables JIT again,
because that registration otherwise turns JIT back on during restore/activation.
The stream bridge
announces gptel's silent string insertions and finishes their proof before
post-stream observers run. An arbitrary transformer or observer that edits
the source still invalidates the proof; no hook allowlist exempts foreign edits.
Foreign code that redirects point or the current buffer also invalidates the
proof, since gptel inserts at the location its transformer leaves behind.
The writer still freezes the complete transcript, sidecar and checkpoint
candidate together, with the same success-only adoption and modified-tick check.
Synchronous saves freeze encoded bytes; automatic warm-local root checkpoints
capture native characters and encode in the later staging phase described below.
Large lines, unresolved controls, full payload encoding and garbage collection
can still make a phase exceed an event-loop budget; asynchronous target
publication does not itself bound this main-thread work.

### Committed conversation checkpoints

Live session state may advance before its corresponding transcript is durable.
Ordinary sidecar-only writes therefore use the last committed root projection
for `:current-segment`, `:total-turn-count`, `:prompt-index`, `:file-snapshots`,
`:untracked-effects`, `:chapters`, `:first-user-message`, and
`:latest-user-message`. Agent activity,
mail arrival, or another metadata update cannot publish a newer root turn or
segment without its matching transcript. The committed first-message preview
is owned by this same projection, not a second cache or a sidecar readback.

Mailbox records have durable identities, independent of their payload text.
Delivery removes records from the live root or retained-agent mailbox, but the
checkpoint owner retains them for that receiving conversation until its
transcript commits. Ordinary sidecars merge those pending records back into
the persisted mailbox. Consumption itself does not synchronously save the
transcript or add an acknowledgement publication. Canonical hidden delivery
receipts let restore suppress an already represented record without confusing
two different messages with identical text.

Root coordination `REQUEST` and `REPORT` mail also retain their consumed IDs
in the committed session sidecar. The receiving checkpoint retires the unread
record and records its ID together. Replay and mailbox admission check these
IDs, so a lost sender acknowledgement cannot cause a second delivery after
autosave, compaction, or reopen. These IDs last for the session; they hold no
message body and do not wake the recipient or pin a session against expiry.

A writer freezes transcript bytes together with an opaque checkpoint candidate:
the matching root projection and that conversation's captured consumption IDs.
Only that candidate's IDs may be
excluded from its sidecar. Mail delivered after the freeze remains pending for
a later checkpoint. Candidates travel with staged sidecar artifacts through
queueing, failure, and retry; serialization or a queued save's return does not
install them. Project and file-workspace sessions install the candidate only
when its actual published head commits. Restore and committed-state adoption seed
a new checkpoint epoch, invalidating candidates from the previous owner state.

Before a queued sidecar commits, its frozen data is projected against the
current committed root, without rereading advanced live fields. This prevents
an older metadata-only or agent save from rolling back a predecessor's root
checkpoint. During outstanding publication work, bounded retirement proofs also
prevent stale queued sidecars from restoring consumed mail
after a rotation has archived its receipts. Proofs survive failed
publication and retry, and are released when no active, queued, staged, or
recoverable publication remains; they are not session-lifetime identity history.

Root, ordinary retained-agent, and terminal retained-agent writers mark a buffer
clean only if its full modification tick still matches the freeze. Text, mail
or property-only gptel changes made during publication stay modified, so the
next save cannot retire a mailbox record without persisting its transcript or
silently omit newly changed response bounds.

Terminal retained-agent state and its RESULT remain tentative while the final
checkpoint is prepared. Mail delivery and native continuation paths cannot
consume or inject that provisional result. A pre-commit failure keeps the prior
agent activity and transcript authoritative, without leaking the tentative
result into a later root checkpoint.

Closing a root data buffer saves it before releasing session ownership. On Emacs
exit, retained-agent transcripts (including pending debounced saves) flush before
root session state and before ownership is released. A failed save or background
cleanup does not skip other buffers; failed saves produce a warning. A forced
process kill or power loss cannot run exit hooks: recovery is limited to the last
successful checkpoint. Unavailable or unwritable storage can still prevent saving.

Layout:

```
.niwa/workspace-id                 ; project-owned portable workspace identity
.niwa/sessions/2026-04-23T14-30-a9f23d74c019/
  session.meta.eld                    ; non-authoritative current sidecar cache
  .lease/                            ; project-session portable lease generations
    00000000000000000001.eld        ; current renewable ownership record
  .publications/
    generation-a1b2c3/
      000001.data                   ; immutable artifact bytes
      manifest.eld                  ; logical path -> bytes + SHA-256
  .recovery/                       ; target-side project recovery only
    recovery-a1b2c3...eld           ; marker, written after recovery bytes
    a1b2c3.../                      ; manual repair material
  segment-0001.chat.org              ; logical name: finalized at compact #1
  segment-0002.chat.org              ; logical name: finalized at compact #2
  segment-0003.chat.org              ; logical name: current/live
  segment-0003.p0001.sealed.org      ; logical name: sealed prefix of segment 3
  segment-0003.p0001.index.eld       ; logical name: proofs and facts for p0001
  hook-log.eld                        ; one hook execution plist per line
  repair-log.eld                      ; redacted tool-input validation telemetry
  segment-repair-backups.eld          ; closed-segment text before a resume repair
  telemetry-log.eld                   ; correlated lifecycle events, one plist/line
  diagnostics/run-*/                 ; resource reports; local sessions only
  file-history/                      ; optional materialized backup cache
    <sha256-of-raw-file-contents>
  local/                              ; lazy session-owned shared resources
    plans/draft.md                   ; editable draft, not a proposal
    plans/current.md                 ; managed Plan snapshot
    plans/accepted-*.md              ; immutable accepted plans
  tool-results/                      ; retained oversized tool output and media
    logs/*.log[.gz]                  ; logical execution output, raw or gzip
  agents/                            ; logical agent transcripts; physical
                                     ; numbered compaction recovery archives
```

Project sessions use the portable authority profile on both local and TRAMP
targets: `.lease/` and immutable `.publications/` are authoritative, while
the fixed sidecar is a discovery cache. Root and canonical agent transcripts,
and file history exist as logical manifest entries
without an additional fixed copy. Old fixed
transcripts are ignored, including their modification times; this change does
not delete them. Numbered agent compaction archives still receive a physical
recovery copy before the live buffer is rewritten. File-workspace
sessions use the same lease and publication tree.  A session directory
containing both a `.lock` and a lease, or a persisted authority profile that
disagrees with its workspace category, is rejected rather than guessed.
A `.lock` or plain sidecar without a lease is not supported.

### Sealed transcript parts

A segment ends with compaction or `/clear`, never with a seal. Within a segment, seals move finished turns into
read-only parts, and the live tail follows the last part. Parts and tail together are the segment's transcript,
so sealing changes nothing the model sees.

When a successful root turn is saved and its request has ended, and the root
buffer body exceeds 512 KiB of encoded text, the settled prefix before the turns that compaction keeps verbatim
(`niwa-compact-evidence-tail-turns`, at least the newest) moves into an immutable sealed
part and its index ([ADR 0119](adr/0119-keep-views-reconstructable-and-rendering-bounded.md#seal-source-without-summarizing-it)).
The segment keeps its number; the data buffer and every later save hold only
the tail. Manifest ranges tile the segment in logical characters: each part
and the tail record their `:begin`, and the tail's `:begin` is the base of the
buffer body. Selection addresses, receipts and page addresses count from the
segment body start, so they stay valid across a seal.

The part, its index, the rebased tail and the sidecar publish in one batch
under the guarded head. Before commit the removed prefix is restored to the
buffer; a committed or pending publication keeps the tail installed. Once no
publication is pending, after a retry or `niwa-session-publication-abandon`,
a seal whose part is not in the published head returns its prefix, frame,
prompt index and modified flag. Every root tail save records its `:begin`, so
a tail that disagrees with the head fails validation instead of publishing. Each index carries cumulative facts so that
mail deduplication, guidance versions, acknowledged current state, execution
completions and the transcript size estimate need no part. The state is the
reminder records since each conversation's last native reset or gptel state
prefix, so a seal neither resends unchanged state nor loses a clear. The estimate
counts the model-visible body only, so it no longer includes the leading
property drawer, sealed or not. Prompt-index
entries before the cut gain `:part`, and their `:pos` and `:transcript-cutoff`
then count in that part's file; turn numbers continue in the tail. Reopen
reads the manifest, the tail and the newest index only. The view pages sealed turns in
from their parts on demand; see [ADR 0119](adr/0119-keep-views-reconstructable-and-rendering-bounded.md#move-the-rendered-window-not-the-reader). Parts are decoded on
demand into a cache bounded at 8 MiB of decoded text. A seal that would change the
tail's sources or model projection is skipped and recorded as
`transcript-seal-skipped` telemetry; a new reason appears once in the
diagnostics (a chat too short to seal only when that repeats), and the next save that may seal tries again.
After a seal the view redraws once and keeps every window on the same text;
a cold reopen renders the sealed segment exactly like the uncut transcript.
Readers of an archived root segment, such as shared-item history, delivered-question checks and
room history, read it through `niwa-session-seal-segment-buffer`, which joins its parts with its tail.
Lookups of an execution's row, evidence, history and owning breadcrumb go through
`niwa-session-artifacts-find-in-transcript`, which visits each segment's tail and then its parts,
newest first. A hit in a part names it as `:part`, and its position counts in that part's file.
Breadcrumb deduplication uses the index and reads no part.
A native history's `:input-boundary` also counts from the segment or child epoch start, so it
stays valid across a seal. Queued follow-ups and steering hold no transcript positions, so they do not
delay a seal.

A running execution does, also one started by an eval call. Its row is rewritten or gets a completion
record when it finishes, and a restart marks it lost, so its turn and every later one stay in
the tail until then. Migration follows the same rule. The row of a call that polled an execution keeps the
state it saw, so an execution counts as running only while no row, completion record or breadcrumb, sealed
ones included, says it ended. The repair on reopen reads the same evidence. In a child, a command named
before its own task is its parent's; its copied row never changes, so it neither holds the cut nor stays live
in a compaction. The same goes for a child's own command that this Emacs no longer runs: a restart ended it, and
reopening repairs lost commands in the root transcript only, so nothing would ever settle that row. A poll row that is already sealed keeps `running`
where a reopen marks an unsealed one `archived`; only its label differs, and compaction archives both alike. While one execution leaves no cut at all, later settled turns skip the
search until it finishes. Sealing the row anyway would save little, because commands rarely outlast a few turns,
and a restart would then have to repair a lost command inside a sealed part. A running agent does not
delay a seal. Its start row is sealed as it is and never rewritten there; the Emacs view and the browser
take the status of every `agent-start` row, direct or started from Lisp, from the session's saved
`:agent-transcripts` entry. A row whose agent has no entry any more is never shown as running.

A collaboration room projects the whole logical transcript. Each sealed part is read and projected once per room and
cached by its SHA-256; entries whose part leaves the frame are dropped. Occurrence numbering, execution
deduplication, scopes, attribution and activity groups carry across parts, so record identities do not
change when a seal commits. A publish rechecks live inputs, such as artifact files and late completions,
without reading a part, and rereads a part only when such a change needs its text. A sealed child's
transcript is cached the same way for each room. Explicit result and source lookups may read parts.

A retained child seals the same way after a settled turn, with the same
threshold, cut, verification, skip reporting and one-batch publication. It also
seals while its turn runs, because one task can grow far past the threshold: a
deferred save, due after two idle seconds, seals right after writing. When the
cut before a prompt would leave the tail over the threshold, the cut moves on to
the end of a tool batch: the newest one that leaves 128 KiB live, else the newest
before the last batch. Compaction keeps the same turns as without a seal, because it reads
its [preserved tail](compaction.md#tail-preservation) from the parts too. A gptel batch with all its results and signed reasoning is one unit;
each Claude tool row is its own. A running execution limits this cut too, and so does the place
where Claude's row about a context edit will be inserted.

The seal waits while the turn runs a tool, a pending Eval included, or holds a staged
context edit, and checks both again before it commits. A held seal is silent and never
fails the tool or the edit; a later save tries again. Streaming text, open reasoning and a
gptel retry do not hold it, since they lie after the last batch. When several children's
saves come due together, or while another one's save waits, one of them seals and the others wait
for their next save, so the pauses do not add up. When a turn ends on tool calls and its latest response
is sealed, its result is read from the parts, back to the turn's own prompt; so is the partial
response that recovery reports after a crash. A turn without a response has none, sealed or not. An Agent Task heading quoted in mail does not bound it. In the view, a turn that a cut splits continues
without a second heading; a run of tool calls folds on each side of the cut by itself.

A child's parts belong to the child's conversation epoch:
`agents/STEM.eEEEEpKKKK.sealed.org` and `agents/STEM.eEEEEpKKKK.index.eld`,
also publication artifacts only. Addresses count characters from the epoch's
start. The first part always holds the child's task heading and any summary
after it. Compaction carries the latest assignment over from a part as from the tail. The frame records the heading's logical offset, so the working
selection, inherited history and Claude history checks read the task anchor
from that part; the sidecar's `:task-offset` stays empty while the heading
is sealed. Each child tail save records its `:begin`. Compacting a sealed
child archives its tail as `agents/STEM.compact-NNNN.chat.org` after that
epoch's parts. The same batch publishes the compacted transcript as the
start of the next epoch, which begins unsealed; the old parts stay with their
epoch. While that batch is pending the child keeps the compacted transcript;
abandoning it restores the sealed tail before any later turns. Published
archives alone number the epochs, and the archive takes the live epoch's number;
a file left there by an abandoned batch is overwritten. Reopening a child, its history projection, archived-epoch reads, the
agent view, Fork and Rewind read parts with the tail. Rewind keeps a
surviving child's archives, parts and indexes, and drops those of a pruned
child. That includes an unsealed child's archives: they hold its earlier
epochs and number the live one, so dropping them would lose that history
and shift every address into the child. Reconciling a seal left pending
covers retained children too.

Rewinding to a prompt in a sealed part turns that part and every later part
back into the live tail and keeps the earlier parts sealed; a Rewind within
the tail reads no part. Redo republishes the earlier head with its parts
unchanged. A Conversation or Worktree Fork copies the parts before its cutoff
unchanged, so the child keeps the whole conversation up to the cutoff and
stays sealed; a cutoff inside a part moves that part's remaining text into
the child's tail. Save As copies every part and index, so the copy reopens
with the same sealed state. Parts are publication artifacts only, never
fixed files, and are retained and collected with the head that references
them.

Resume marks stale running executions in the restored and all older segments as
lost or archived and republishes those segments; Fork applies the same repair to its copy. An
execution that a later segment records, that any segment holds sealed, or that
any row or record says ended, is archived, not lost, also as a nested call; `queued` and `stopping` count as
stale like `running`. Rows already saved as `lost` are not corrected. Repair
still reads the segment text, but skips restoring transcript properties when
the text contains neither an execution ID or live-execution field nor the
encoded start of a hidden execution record. A match is only a reason to parse,
not evidence that an execution belongs to the segment. Publication cleanup
keeps only the newest generations, so the replaced text would disappear within
a few saves; resume first appends it to `segment-repair-backups.eld` as one
plist per line with `:time`, `:segment` and `:content`, rotating into one `.1`
archive above 64 MiB. A failed backup is reported and does not block the
repair.

Saving a transcript decodes raw UTF-8 byte runs, which a unibyte string
inserted into the buffer leaves behind, before computing `GPTEL_BOUNDS`; the
file is read back decoded, so bounds counted over the bytes would drift. The
first such repair in a buffer emits one diagnostic warning naming its position.

The standalone v0.9.0 migration keeps transcript bytes and message bodies
unchanged. It binds structured execution evidence to the original session,
transcript, call and output digest. Only corroborated execution mailbox
metadata gets a new link. A copied transcript, bare notice or matching
workspace filename is not proof; an unresolved reference is not a link.

Retired local execution output may use lossless gzip storage behind stable
`sessions://SID/executions/output/logs/*.log` handles. Compression runs outside the editor and
does not rewrite old sessions. Save As copies retained gzip evidence just like
raw evidence; Fork continues to exclude execution history, and cooperative
ownership transfer leaves the same stored evidence in place. A receiving TRAMP
client reads compressed output through the same resource-storage seam, not
through a persistent inflated cache. This representation is retained output,
not a replacement authority for portable session state or published artifacts.
See [execution output storage](tools/execution.md) and
[session output](address-to-resource.md#live-executions-and-retained-output).

The data buffer is locked to bare `org-mode` so `gptel-org--save-state` can
round-trip text-property bounds via `GPTEL_BOUNDS`. Entering the mode suppresses
all major-mode hooks, Org startup UI, global-minor-mode attachment, and Local
Variables processing. The transcript is generated authoritative storage rather
than a normal Org editing surface, and model output must not activate project
or user configuration. The companion view owns presentation. The sidecar holds
session-wide state that doesn't live in the buffer text: tasks, prompt-index
(driving the rewind picker and latest resume preview), `:file-snapshots`
(pre-turn checkpoints of tracked files, including absent markers and known
capture gaps; post-turn copies remain alongside them for historical Fork), optional
`:untracked-effects` (per-turn tools whose file effects bypass those
checkpoints, reported by Rewind as gaps), workspace identity,
`:working-directory`, fork lineage (`:fork-type`, `:forked-from-session-id`,
`:forked-from-turn`, and `:forked-from-fork-point-id`), `:ancestor-checkout-roots`, Worktree Fork
origin (`:worktree-source-root`, `:worktree-directory`, `:worktree-branch`, and
`:worktree-base-commit`), and `:agent-transcripts` presentation metadata and
the explicit `:agent-registry` containing retained paths, frozen
configurations, activity, mailboxes, and conversation locations. It records
only the selected `:preset-name`; resume rebuilds niwa variables from that
currently registered trusted preset, so sidecar data cannot name or populate
buffer locals. It also records the session's baseline `:model-provider` and
explicit `:reasoning-effort`, independently of implementation overrides.
Legacy mode and grant fields are ignored.

`:ancestor-checkout-roots` lists prior target-native checkout directories,
oldest first. A Worktree or Conversation Fork inherits the list and adds the
parent's working directory if it differs from the child's and is not already
listed. Paths copied from these roots map to the child's own working directory.
The list grants no access and does not make a clone a Worktree Fork.

Other gptel buffer-local settings are request-time state only; niwa does not
persist them as Org properties. An agent-start `summary` selection is persisted only
in the child transcript as a labelled `<task-background>` block before the
authoritative Agent Task. The parent sidecar and tool result retain only
provider/model/effort metadata, not the generated summary text.

Selecting a session model clears retained root model-unavailable failures,
including failures reported by request dispatch or native readiness. The next
send validates the selected provider normally. Other recovery holds and the
pending-input failure pause remain until their own recovery actions resolve them.

## External conversation references

Every Claude launch checks the ACP client, Node.js, Python, CLI and adapter
versions and the subscription login while the adapter starts; the connection is
admitted, and its prompt sent, only after both succeed (overlapping them took a
warm launch from about 500 to 380 ms);
`M-x niwa-claude-code-setup` runs the same check, plus the packaged MCP
bridge, without a model request. Installation, maintenance and user steps are
in the [README](https://github.com/FrauH0lle/niwa.el/blob/master/README.md#claude-promax-subscriptions). Status commands run
asynchronously, each with a ten-second timeout, and are cancelled with their
owning request. Successful version checks are reused while the resolved
executable and its enclosing package metadata stay unchanged. Every launch
still checks the login through `claude auth status --json` with inherited API
billing routes removed, and accepts only a first-party claude.ai Pro, Max, Team
or Enterprise subscription; authentication is never cached. A logged-out status
exits nonzero with valid JSON and still reports the login action.

Composer sends check provider readiness before the prompt enters the transcript.
Codex credentials are checked directly. Claude readiness is learned from root
turn startup and never refuses a send: its own launch is the check, and the
next send is the retry. A startup that failed before its prompt shows the
cause in the echo area and as an informational recovery issue; a browser retry
checks without a prompt and reports when Claude is ready. Changing the
executable, adapter, directory, model or `CLAUDE_CONFIG_DIR`, and login or
runtime changes, forget the result.

Failures after request admission but before ACP startup, including an invalid
tool roster, use the ordinary failed-turn settlement. They record the cause,
release the busy state and sleep inhibitor, and leave the next send available
as an explicit retry; they do not launch the provider or replay the prompt.

The Claude Code provider routes root submissions, including note conversations,
through ACP. The
session's `:external-conversations` metadata maps conversation scopes to the
engine, native conversation ID, local installation directory, machine name and
last known state. The installed Claude agent retains model history; niwa
retains the canonical transcript and tool effects. No credentials or process
handles are stored in the sidecar.
A prompt the Claude CLI refuses because another process holds its credential
refresh lock is re-sent once after 30 seconds, provided it reported no tool call;
every other prompt failure ends the turn.

Sonnet, Opus, Fable and Haiku aliases remain available and resolve through Claude's
current catalog. Each ACP session initialization refreshes an in-memory model
list from the adapter's `configOptions`, before any prompt is sent. Additional
reported models appear in the normal picker. The selected model's effort menu
uses the reported levels. Before connection, Sonnet, Opus, Fable and Haiku offer
`low`, `medium`, `high`, `xhigh` and `max` from Claude's documented alias
capabilities. Other configured or persisted model IDs resolve with staged
effort symbols without joining the catalog;
dispatch rejects any ID the session's catalog omits. Collaborators can pick
only offered model labels.
Startup applies the selected level through `session/set_config_option` and
waits for acknowledgement before prompt dispatch. The adapter reads the
user's Claude settings for its initial permission mode regardless of the
isolated setting sources; startup resets any other reported mode to `default`
the same way first. This is an adapter setting, not a Niwa session mode:
ACP `session/request_permission` requests are cancelled, and the adapter uses
Niwa's MCP tools for execution. Unsupported effort falls back to Claude's
native `default`, with a visible notice and a reset of the still-matching
session selection.
An unavailable saved model can recover to a configured fallback for ordinary
chat. Delegated assignments use the task's launch model until the owner
explicitly selects a task model. Recovery and effort edits do not approve a
fallback for later assignments. If the receiving turn uses a different model
than the assignment requested, the requester gets a private report explaining
how to retry. An adapter that does not acknowledge the selected model or effort
fails before the prompt.
Model capabilities belong to the Claude backend and do not overwrite gptel API
model metadata. A compatible model change resumes the same native history with
the newly selected model.

Claude submissions use the shared mention and resource resolver. PNG, JPEG,
GIF and WebP attachments become native ACP image blocks;
selected gptel media contexts use the same path. Repeated references to the same
image in one submission send its bytes once. PDF and audio input are not
advertised by this provider. An ACP peer without image capability rejects image
submission before dispatch.

Selected text files and buffer regions use gptel's context collector and
`gptel-context-string-function`, including its asynchronous callback form.
`gptel-use-context` keeps its system/user placement meaning. System placement
joins the native system baseline; user placement is delivered and restored as
described in [native context delivery](#native-context-delivery). The authored
system prompt is evaluated before asynchronous formatting so later
editor configuration changes cannot alter that submitted prompt.

The admitted ACP turn owns the preparation wait. Interruption during this wait
settles it before any native process starts. Late or repeated callbacks cannot start
another process or change the next composer draft. A formatter returning a value
other than text or nil fails the turn before launch.

An admitted first root turn records native ownership as `unstarted` until the
agent returns a real conversation ID. This state has no installed history.
Aborted preparation or failed startup can therefore be retried,
including after save/reopen, by starting a fresh native conversation.

Attachment deduplication is committed only at the prompt receipt described in
[native context delivery](#native-context-delivery). Canonical transcripts keep
the submitted references and delivery reminders, without base64 blobs. Child
inputs expand independently of root mention history; a child follow-up
can attach the image again without marking it as delivered to the root.

Before dispatch, the native ID and `in-flight` state are published while the
session transport is idle. If preparation fails before prompt submission, the
turn restores the previous history. After submission, a successful terminal
response records `ready`; failure or interruption records `uncertain`. Restore also converts a saved
`in-flight` record to `uncertain`. Opening a session does not start its external
process. The next root submission creates a process and resumes the stored root
ID.

An uncertain conversation receives the same current-state reconciliation guidance
as an interrupted native request, plus an explicit no-replay instruction, in its
next prompt. For the root it is a shared pending event, so enabled configured
reminders do not add a second copy. Like other prompt deliveries it must be
acknowledged before further tools or successful settlement. It establishes
delivery of recovery guidance, not proof that every prior effect has been
inspected or undone.

Editing earlier response or prompt text in a raw root or retained child
transcript marks its native history as `diverged`. This state survives saving and
reopening; sending another Claude turn refuses before prompt dispatch and names
`niwa-claude-code-recover-history` as the next action. Explicit recovery
detaches the native history and rebuilds from verified transcript evidence.
Excerpt recovery includes the effective compaction summary once, read from its
authoritative root or child bounds. Editing summary text cannot hide it behind
the wrapper's incidental gptel properties; replaced older archives remain
available for inspection rather than being replayed as current context.
A persisted submitted-input boundary also protects prompts interrupted before
any model output. Editing the unsent draft after that boundary and any later
response does not mark divergence. Each child stores this boundary relative to
its private transcript body, with segment identity zero; native child compaction
rebases it to the retained summary and tail. Root boundaries use the numbered
root segment. Editing a child does not mark the root or another child divergent.

A native call identity is admitted once per turn; a repeated identity in the
same turn is rejected before the pipeline. Call identities are not persisted.
Matching tool arguments or text alone is not evidence that two calls are the
same event. No pending interaction or process is resurrected by these records.

Native root and child turns offer the same Plan and Goal tool visibility as
gptel requests; the fixed native roster's Goal tools are described under
[Goal tools](goals.md#goal-tools). Native calls use the same request and workflow checks.

Public abort retains the existing settlement reservation until ACP acknowledges
cancellation or its timeout ends the connection. This preserves the partial
transcript, terminal accounting and uncertain history marker before admission is
released for another request.

Root history guards consult root references and completed ordinary prompt
entries, including former directive turns in old sessions.
Missing native history prevents continuation while leaving the transcript
readable. A history another machine or installation holds cannot resume
either. The next admitted root send or child follow-up detaches it and
continues from that conversation's transcript automatically. A native
answer-boundary fork detaches only the foreign scopes in its candidate;
`/btw` uses the same evidence without changing the parent. Edited histories
still require explicit recovery.

At startup, Claude Code deletes native transcripts under `~/.claude/projects/`
older than `cleanupPeriodDays` (30 days by default). Raise this setting to
keep native histories longer. Niwa keeps its own transcript and never prunes
Claude conversations. If Claude Code deleted the native history, run
`M-x niwa-claude-code-recover-history` before continuing the session.

`M-x niwa-claude-code-recover-history` explicitly detaches an unavailable
root or retained-child native reference. It requires mutation authority, a
writable session, no active root or child turns, and no active Goal. It
persists the detachment before returning. If the save fails before publication
and no recovery is pending, Niwa restores the previous reference and context
acknowledgements. A committed detachment survives interruption during cleanup.
Uncertain publication requires recovery before new work. Transcripts, tool
effects and chronology remain intact. This command starts no native process or
Goal continuation. The next normal root send or child follow-up starts a new native
conversation from labelled current-transcript evidence, never an exact resume.
Until the replacement native identity is published, a failed startup keeps
that continuation for the retry.
Child recovery uses only that child's private conversation. Failed native
startup retains the original diagnosis and names this
command as an option when history is unavailable.

Same-machine editor restart preserves the root provider and each retained
child's native identity, frozen configuration and transcript. Opening the restored session starts no native process; root submission
and explicit child follow-up resume their respective histories. The ordinary
Goal restore rule still applies: a saved active Goal becomes paused.
Learned path-instruction scopes survive reopening for native conversations.
Each prompt re-sends only instructions whose current contents differ from their
acknowledged hash, including explicit withdrawals of removed files; retained
native history holds the rest. Opening the session acknowledges nothing.

The ordinary model picker can change root engines. Selection alone keeps the
native reference intact. Sending through gptel detaches and persists that
reference before dispatch; gptel reconstructs the current segment through its
normal transcript serializer. Native reasoning remains readable in the
transcript but is not replayed as signed API thinking. Archived segments are
not flattened back into the request.

Sending through Claude after local history starts a new native conversation.
When there is a [working selection](compaction.md#working-selection-on-claude-code),
it replaces the excerpt on every rebuild, including recovery and `/btw`.
The native edit publishes its receipt digest on the detached answer boundary;
subsequent answer boundaries carry it forward. A missing or mismatched receipt
stops the send, even after a failed restart or explicit history recovery.
Without an edit Niwa sends a labelled excerpt. The excerpt uses current-segment evidence,
excludes shared-item turns, and marks shortened tool
output. Historical calls are evidence, not a replay queue. Subsequent Claude
turns resume the new native ID. This also applies when a request-only workload
policy changes engines while the saved selection remains different.

Engine transitions invalidate root mention deduplication and path-instruction
acknowledgements once. Later gptel turns keep their own receipts even when
the session retains a native detachment checkpoint. Known paths keep a nil hash
until their complete current content reaches the new engine's receipt boundary. This keeps
nested instructions available across startup failure and reopen. Child
acknowledgements remain independent. Current guidance and memory use the normal
gptel payload rule or Claude system/prompt receipt, not the previous engine's
acknowledgements.

A session retaining a native identity in its root or any child conversation
rejects Save As. Conversation and Worktree Fork check each surviving native
answer at the selected turn before arming, not just the current installation
of the latest answer. A local answer or edited history blocks the fork.
If the root retains a native identity, the selected reply needs its own
recorded message ID. An earlier answer or a takeover checkpoint cannot
stand in for it.
After takeover, both forks detach unedited foreign answers in the child only.
Its next Claude request continues from the fork’s transcript
through the selected response, not the source's native session.

Rewind and Redo prepare
native forks at recorded settled answer boundaries for each surviving root or
child scope before publishing their replacement head. The source native
sessions remain intact so Redo can return to them. Failed preparation or a
pre-publication failure deletes only newly created forks; a committed head
retains its new native references even if local buffer refresh fails. Root and
child sends refuse while native history preparation is pending. Mail waking an
idle child remains unread with its wake request intact and is offered again
when preparation ends. Missing native
history or answer coordinates refuse with a named reason before publication;
older session files without coordinates still load and resume normally.
Their failed-turn Retry reuses the same native session, with an explicit notice
that partial native context may remain; Rewind and Redo still require recorded
answer coordinates and refuse before changing history when those are missing.

Each native history's optional `:boundaries` stores the settled assistant
`messageId`, native source identity and installation, cumulative root turn and
submitted-input boundary. Root and retained child histories keep independent lists. Native
compaction preserves these coordinates: the adapter resolves exact ids through
its full persisted history when they are absent from its active chain. Engine
release and explicit transcript recovery record detachment checkpoints, so a
Rewind to an intervening gptel turn cannot resume an older native answer.
Edits after detachment invalidate the retained native coordinates, so Rewind
cannot resurrect a pre-edit native history.

Manual
transcript compaction considers only the root conversation, and is also
unavailable with the external provider selected. The ephemeral `/btw` command
instead forks settled native root history through ACP; see
[side conversations](view.md#ephemeral-btw-side-conversations).
Unstarted and released markers hold no active native identity and restrict nothing. These commands cannot
treat a copied transcript as an equivalent native model history. The adapter's
native fork extension uses the recorded message boundaries for Rewind and Redo.
Unlike those durable operations, `/btw` forks only the root, pinning the last
settled answer while a turn runs. It stores no native identity in session
metadata and deletes the side conversation when it ends.
Direct commands and menu actions report the external-history restriction before
arming a fork or changing state. Save As refuses before asking for a name or
saving the parent.
Control transfer preserves native identities just as ordinary resume does,
whether it acquires an unheld or expired lease, takes over a live holder, or
completes a cooperative request the owner granted after draining its work. The
next send checks the native installation and history: on the same machine and
installation it resumes, and history another machine or installation holds
continues from the transcript (see above). Recovery
after an Emacs crash therefore does not require copying or discarding native
history. Read-only following remains available.
For adapter crashes, diagnostic logs default to `~/.niwa/claude-agent-logs`
on the Emacs host, controlled by `niwa-claude-code-agent-log-directory`;
an inherited `CLAUDE_AGENT_LOGS` value takes precedence. See
[Claude subscription setup](https://github.com/FrauH0lle/niwa.el/blob/master/README.md#claude-promax-subscriptions) for configuration.

The gptel HTTP request-controls menu is unavailable for a selected external
provider, including direct `gptel-menu`, prefixed send and niwa's bridge menu.
It refuses before opening the transient or changing bridge return state, and
points to niwa's model and tools menus. Model and reported effort choices
remain supported there. Temperature and output-limit controls in gptel's HTTP
menu do not configure Claude's native loop. Sending from a busy Claude composer
queues steering for the running turn, as on HTTP providers; explicit queued
follow-ups and interruption remain available. Steering reaches the native turn
at its next tool batch, or as a further prompt in the same turn when the native
prompt ends first (see [Native context delivery](#native-context-delivery)). A
native turn cannot wait at a held boundary: steering still held by the Pending
Inputs cockpit or an unresolved interaction when the turn succeeds becomes the
first follow-ups, in submission order. A failed turn marks it `Needs review`,
as on HTTP. A deliberate interrupt keeps it ordinary pending steering and holds
delivery until Resume or another explicit user action.

### Native context delivery

At Roland's request for cache stability and engine parity, Claude uses the same
static system instructions and system-placement selected context as gptel.
Workspace configuration, environment, Goal facts and policy, tools, skills,
memory, journal and resources reach the conversation as reminders from the
first prompt, before any history and the user's input on a fresh native ID.
Resuming an existing ID does not rebuild its history. Later prompts and tool boundaries deliver
only changed observations, using gptel's shared context renderer and trusted
[injection records](reminders.md#the-injection-record). Records tagged with the
native conversation ID establish what that conversation received; isolated and
other native conversations cannot suppress its observations. No observation
change rebuilds the system prompt across adapter starts. Authored system
instructions or system-placement selected context can still change that prompt,
as on gptel. The SDK's first-prompt snapshot remains disabled.
Context reaches native history through one of two receipt boundaries.
Transmission, ACP send completion, a hook preview or an offloaded file never
counts as delivery.

- **Prompt.** A submitted prompt carries the user's text and images, changed
  observations, configured reminders collected once with pending root hook
  context, the initial
  direct-child roster, queued mail in full, recovery guidance for an uncertain
  history, path instructions whose current contents differ from their
  acknowledged hash, and user-placement selected context. User-placement text
  and its selected images are sent once per native conversation and content
  hash; a changed selection or new conversation sends them again. A block is
  received only when the SDK's top-level user-message echo for that
  conversation contains every submitted text part exactly and the total number
  of echoed images equals the submitted count. All required parts must be in
  that same echo, including steering captured during initial preparation.
  Claude Code resizes and may re-encode an image beyond its dimension or size
  limits before echoing it, so an echoed image is matched by presence, not by
  bytes or MIME type. Text receipts alone do not establish image delivery.
- **Tool-batch hook.** After each native tool batch, a `PostToolBatch` hook
  carries selected observations changed since the last accepted snapshot,
  queued turn events, changed active direct children and mail, but never
  authored steering. It is received only by a successful SDK
  `hook_response` for that event whose output matches exactly. A receipt can trail the next tool boundary; that boundary leaves its
  updates queued.

Receipt runs the captured commits, such as reminder firing marks, mention
deduplication and roster marks, and consumes only the captured events and mail;
items queued or replaced meanwhile stay pending. A unique correlation marker
exists only on the wire. The recipient's transcript records the accepted batch
once, as the shared [injection record](reminders.md#the-injection-record)
followed by any delivered mail blocks. Receipt establishes SDK acceptance into
conversation context, not model understanding or retention through later
compaction. Unreceived mail stays unread; consumed mail remains in the persisted
mailbox until a matching receiving-transcript checkpoint commits its removal,
so process loss before that commit can redeliver mail without losing its only
copy. Except for a
mail-only hook batch, an unreceived delivery fails the next tool call and turns
a successful terminal response into an error.

Root steering joins a delivery only while it is not held; a turn that ends at a
boundary takes none. Each entry is expanded like an HTTP steering prompt and
delivered through an ordinary native user prompt. At a tool boundary, even
short text-only steering stops the native prompt and takes the continuation
below, after the current batch has completed. Machine context and mail retain
their typed wrappers in a separate text part before one authored steering part
in FIFO order, followed by its images. There is no authority-restoration header
or instruction to continue the old task ahead of a redirect or stop request.
Only a complete top-level user echo of the submitted prompt consumes the entry,
commits its mention, skill and prompt-submission effects, and records its
transcript text and hook audits as user input. A successful stop-hook receipt
cannot consume steering. Steering left when a native prompt ends successfully,
with no continuation pending, becomes a further prompt in the same turn. The
turn settles once; repeated identical steering still requires each delivery's
unique marker. An outstanding hook receipt keeps its existing delivery slot;
new steering waits for a later boundary or the normal follow-up conversion.

Claude's inline hook output limit is 10,000 UTF-16 code units. A hook update
beyond it, including a single mail message, or any delivery containing steering,
stops the native prompt at that boundary. The same admitted turn then sends a
continuation prompt containing the complete captured parts and requires their
complete user echo before more tools. Concurrent restoration and context batches
each require that same complete prompt, so unrelated images cannot substitute
for an omitted steering image. The hook's stop reason, which the model reads
beside that prompt, says the turn has not ended; an earlier "will deliver …
before further work" made a model wait and end the turn after steering. Native
compaction's `SessionStart` hook cannot stop the prompt, so while a continuation
is pending a `PreToolUse` hook denies any attempted call and stops the prompt; a
stop alone does not prevent the call. The conversation, MCP endpoint, transcript and per-turn call identities stay the
same; usage accumulates across prompts ([Goals](goals.md#token-budget)) and the
turn settles once. Pause, a user boundary stop and cancellation take precedence:
they discard the unsent continuation while its underlying events stay queued. A
failed native prompt is not retried.

Native compaction keeps the static system prompt. A `SessionStart(compact)` hook
restores, through the hook receipt, all current observations (including
unchanged ones whose reminders compaction may have retired), user-placement
selected text, the active direct-child roster, a child's current sample-limit
guidance, active root Plan guidance, eligible accepted-plan references and the
current contents of path instructions already learned by that conversation,
broad to narrow with local overrides last. Removed files explicitly withdraw
their guidance. Compaction clears the selected-context mark, so the next prompt
re-sends selected images. Root, retained children and isolated
shared-item turns keep separate path-instruction acknowledgements; a child
never imports sibling or root scopes. Isolated shared-item turns
also expand mentions independently of the root's delivery history and do not
acknowledge mention delivery for the root. An oversized restoration takes the
continuation prompt above.
Isolated shared-item turns leave root mailbox messages queued for the next root
turn rather than consuming them into an unrelated item conversation.
Retained-agent sample accounting at these boundaries is described under
[agent turn limits](agents.md).

## Session-owned local state

`local/` is created lazily on the first durable write under
`sessions://current/work/` or `sessions://current/plans/`.
It is shared by the root and its retained-agent tree, survives save, resume,
and rename, and is removed when its owning session is cleaned up. A Conversation
or Worktree Fork copies it into independent child state; Rewind leaves it
unchanged. Local files are not workspace snapshots, touched files, instruction
discovery, LSP inputs, note prepared changes, or Git summary inputs. An
ephemeral request without durable session ownership cannot create or mutate it.

`local/plans/` is the shared durable plan namespace. The parent and retained
agents use `sessions://current/plans/...` for current and accepted plans. Working
notes, findings, contracts, and handoffs default to workspace-owned
`workspace://work/`, outside session persistence. These shared files survive session
cleanup and are not copied by Fork; sessions in the same workspace use the same
files. Separate workspace roots have separate shared areas. Shared files are
temporary: memory consolidation removes them once their knowledge is
extracted. Accepted archives use canonical `accepted-TIMESTAMP.md` names, so every
managed plan is addressable.

`local/plans/` is the one exception to plain Fork copying, because it is managed
plan state rather than free-form local content. A Fork drops the copied
`local/plans/` subtree and re-adds only the accepted artifact that was already
accepted at the fork point, after re-verifying its recorded hash. The child
therefore starts without an inherited current-plan draft.

Session-owned working files and plans, `sessions://SID/executions/output/`, retained results and live `sessions://current/history/` addresses
belong to the session's execution target. Client-local skill and memory roots
retain their origin, while MCP addresses use the current configured connection;
no resource address changes a session's target. See
[`address-to-resource.md`](address-to-resource.md#working-files-and-plans).

The workspace identity is one opaque 64-character lowercase hexadecimal value
stored in `.niwa/workspace-id` when the first session is materialized.  The
sidecar's nested `:workspace` record stores that `:workspace-id` together with
`:target-native-root`; the top-level and per-agent `:working-directory` fields
are target-native as well. None stores a client-specific TRAMP prefix or the
process-local workspace registry id. Resume binds the record to the currently opened
workspace, verifies its project-owned identity, maps saved target-native paths
to the current target root, and constructs a fresh immutable execution target.
A missing identity is an error.  An identity mismatch requires explicit
confirmation; declining aborts resume, while accepting binds the conversation
to the opened workspace and discards copied additional roots. The next save
records the opened workspace's identity. Resume rejects superseded sidecar shapes.

The package release is `0.14.0` and the persisted session format is `v0.14.0`:
the format is named after the package release that last changed it. The top-level `:authority-mode` and
execution-target incarnation are
required by that session format:
project and file-workspace sessions persist `portable`.  Portable sessions
always persist a non-empty
`:target-incarnation`, including local sessions; the local and TRAMP probes use
one canonical boot-id, machine-id, PID-1 start, and hostname payload, without
client-specific TRAMP spelling or Emacs build details.  Resume restores the
persisted baseline and compares it with the fresh observation before readiness
and authority admission. A replacement probe stages the observation without
changing that durable baseline. For a published session, the fence commits the
new incarnation to the sidecar before acknowledging it. Resume with an acquired
lease runs the fence immediately; request admission runs it for replacements
observed later. Publication failure leaves admission blocked and retryable.
This fence protects session ownership and persistence; it does not confine
[tool execution](permissions.md).

Admission observes the fingerprint with one target command rather than a full
readiness probe. Environment and capabilities are fixed for
the life of a connection, so they are probed when the session opens, when the
connection is replaced, and on `niwa-retry-target-readiness`.  A failed
observation falls back to the full probe, which settles the blocked readiness
that admission reports.

The full probe also reports the target's container, VM or WSL kind from
`/.dockerenv`, `/run/.containerenv`, `/proc/version` and, when installed,
`systemd-detect-virt`. It is one extra shell command per probe, cached with
readiness, so the Environment observation's `<env>` block shows a `Virtualization:`
line for local and remote targets without probing per request. A failed or
unexpected answer omits the line and never blocks readiness.

A lost settlement records the target process-group identity, so a mutating
request re-proves that group against the target before it is refused: an
affirmative `dead` clears the block with no user action, while live,
unreachable, or ambiguous keeps it. If the transport is already active, the
request stays blocked rather than nesting a target probe; the next mutation
attempt retries the proof. The durable latch restored across a restart carries
no process identity and still needs
`niwa-retry-target-readiness`, which every refusal names.

The unsettled-mutation latch is
[`ADR 0098`](adr/0098-store-unsettled-mutation-in-the-session-lease.md); the
one portable authority profile is
[`ADR 0100`](adr/0100-portable-project-session-authority.md).

Portable control roots are physical target directories, not ordinary
pathname-checked caches. Lease generations, transfer requests and fences, and
specialized recovery markers are read and mutated through a pinned target-side
parent descriptor; symlinked roots or final entries fail closed. Each control
operation opens its parent directory, proves the opened directory is the
requested physical path, and then works only through that descriptor.

One target process carries a *program* of such operations rather than a single
one. Every operation in a program opens and re-proves its own parent, so a
program is exactly as pinned as the same operations run one at a time, while
costing one round trip instead of one per operation. A program stops at the
first operation that does not succeed and reports the rest as skipped, which is
what lets a caller state a precondition as a `verify` operation its writes
depend on: the proof and the write it guards share one process, which narrows
the window between them to two adjacent syscall sequences rather than a
network round trip. It does not remove the window -- another client can
exclusively create the next generation in between -- so a lease commit
decides who won from what it observes after its write, and exclusive
creation is the generation-election primitive. Callers that need a guarded
critical section can supply a physical lock directory; target-side `flock` then
serializes that program against other users of the same lock. Journal and memory
mutation use this separate boundary. Each operation reports `ok`, `conflict`,
`absent`, `mismatch`, `failed` or `skipped`, so a caller reproduces the
per-operation nil-versus-signal contract of the single-operation wrappers.
A synchronous remote program's command line crosses TRAMP's pty, where the
shell-quoted program script alone is about 17 KB. When `gzip` is available
both locally and on the target, the script travels gzip-compressed and
base64-wrapped, about 4 KB, behind a short bootstrap that decodes it and
runs it in place, failing the whole
program if decoding fails. Measured on a local mock target, this cut a
one-operation program from about 37 ms to 12 ms. If local compression is
unavailable or the target lacks `gzip`, the script travels inline, as it does
for every local program; pipe carriers already send it on stdin.
For two to 32 independent unbounded reads, the same control program can carry
regular files together in a GNU tar stream. It keeps every proved parent
descriptor open, refuses symlink leaves, and disables inherited `TAR_OPTIONS`.
Emacs decodes the stream without extracting files and requires the expected
ordered regular members, valid header checksums and successful transfer status.
The target streams encoded bytes without buffering the archive in a shell
variable. Unavailable or unsuccessful transfer and rejected archives are
discarded and retried with fresh ordinary reads in a second target process;
it never supplies partial success to the caller. Bounded reads and mutations
retain their ordinary execution path. Source byte/hash checks still belong to
their existing callers.
Content payloads and listings travel base64-encoded inside a NUL-framed request
and response, because filenames and content both contain bytes a shell cannot pass
through a command substitution literally. Numeric request fields travel as digit
strings and are validated on the target without a decoding subprocess.
Oversized stdin requests include each encoded field's byte length. Required
writes that use a temporary destination stream large payloads through `dd` and
`base64`, then require the trailing framing byte before rename or link commits
them. Client framing joins the encoded fields once, without first copying each
large payload into a separate operation string. Optional operations and plain
append decode their field before execution.
The operation decoder owns its shell variables, avoiding repeated large copies
through shell function argument lists. Parent proofs, per-operation results,
and failed-precondition ordering remain the same for both request carriers.
An operation marked optional does not end its program, which is how ensuring
a directory that may already exist
shares a round trip with the write that needs it. Target diagnostics are
encoded through a separate pipe, so a tool writing to stderr cannot
present itself as a result.

Control programs combine related proofs, reads, and mutations in one dispatch.
Interpreter paths are cached per target; whole-process failure invalidates them
for a later lookup, while an operation-level refusal does not. ASCII request
fields travel as arguments when shell-quoted physical lines fit 3 KiB, individual
fields fit 96 KiB, and the total fits 512 KiB. Synchronous one-shot programs
lower the total to 24 KiB where a private channel is available, even in
quit-inhibited callbacks. Wrapped payloads can occupy several short lines.
Fields whose raw byte length already exceeds the individual bound
select a stdin carrier before ASCII classification or shell quoting; quoting
cannot make them fit. Larger requests or non-ASCII fields travel as UTF-8 bytes on
stdin. On targets that support direct-async spawns (single-hop ssh and scp, with
`niwa-transport-remote-direct-async` enabled), a private channel receives the
script and then the request, costing no command on the shared connection.
Elsewhere, an input file carries the request, and TRAMP copies it to the target
at about twenty commands. The carrier changes without splitting the program. See [ADR 0101](adr/0101-carry-control-operations-as-one-pinned-program.md)
for these bounds and their transport rationale.
Reads never create control directories:
an absent transfer mailbox holds no requests, so a polling observer performs no
target mutation. Publication proves lease ownership immediately before every
artifact write and once after the last one; those proofs may share a control program.
A proof counts for the next write only while no target write came between:
the reservation that opens a publication proves ownership for its first fixed
write, and a batch that commits proves it after its last write through the head
commit's exact-generation check, with only the immutable generation written in
between.
Those adjacent steps share one program. The reservation's program continues
with the batch's first fixed write, behind a `verify-latest` that stops it when
a newer lease generation exists; the publisher then decides from the listing
and writes in its own program, as before. The head commit's program opens with
the immutable generation and its manifest, so a taken generation name stops it
before the lease record is touched and another name is tried. A committing
sidecar is read back from its private local staging copy, not through a target
program, and the local target's hostname comes from `/proc`. A local sidecar
publication thereby takes three programs instead of six.
Enumerating a workspace's sessions obeys the same budget. Every candidate
directory's control artifacts are probed in one program and every lease
directory is listed in one more, and both observations are then shared with
the reads they feed: discovery rejects legacy controls from the batch, and
each listing replaces the publication read's own listing round trip.
Lease records, manifests, and sidecars are then read in batches rather than
separate programs for each session. Over TRAMP, each read stage uses one
program even when its request needs the input-file or direct-pipe carrier.
An opening picker shares one directory and publication scan with its
automatic age sweep and omits any sessions the sweep actually deletes. The
picker separately batches the lease, pin, and release-fence probes needed to
label its rows. These observations do not authorize an action:
restore, takeover, and deletion still check current authority for the
selected or expired session.
Capturing a manifest canonicalizes its session root once and qualifies each
validated relative artifact name beneath it. It does not repeatedly canonicalize
the shared directories for every artifact. Actual reads still prove physical
containment on the target and verify the required artifact digests.
Scalar, batched and asynchronous lease readers refresh once when a nonempty
listing yields no head and a fresh generation-name set differs. Unchanged
unreadable records are not reread. If the changed, nonempty set still yields
no head, the reader reports instability rather than inferring absent ownership.
Portable lease expiry and transfer deadlines use the target filesystem clock at
whole-second resolution, so clients with skewed wall clocks cannot change one
another's authority and lease durations are configured in whole seconds.  A
lease observation reads that clock in the same process as the records it
inspects, and one durable transaction may answer from a reading it already took
for that control directory for at most one second before taking another.
Nested transactions keep separate readings for different control directories,
so one target's clock never supplies another target's deadline. Local elapsed
time only decides when to read the target again and never becomes a time value,
so no deadline is ever derived from a client clock. A client reclaims its own
expired lease without a prompt, because renewal cannot
run inside blocking target I/O and confirming a takeover from oneself is
meaningless; the exclusive creation of the next generation still refuses the
reclaim when another client claimed the lease meanwhile.  Taking over another
client's expired lease still requires explicit confirmation, with one
exception: every lease record names its holder by host identity (boot ID,
machine ID and PID namespace), user ID, PID and Linux process start ticks,
computed by the writing process itself, and a client of the same user on
that same host reclaims an `active` or `claiming` lease at once, expired or
not, when that PID is gone or reused.  This assumes the process list is
complete for one's own user; `hidepid` and `ProtectProc` hide only other
users' processes, so another user's holder never qualifies.  A record from
another host, an unavailable process list or missing holder evidence is
uncertain liveness and ordinary acquisition waits for expiry. Explicit forced
takeover is available from the read-only follower as described below.
A `publishing` lease never
qualifies, because the dead
holder's child writer may still run.  Journal recovery and cleanup assessment
treat such a lease as abandoned and expired respectively.  The renewal
heartbeat performs that reclaim itself: a machine that suspends longer than
the lease duration stops its timer but not the target clock, so it wakes with
its own record already expired and nobody else claiming it.  Reporting a lost
lease there would cancel the heartbeat for a condition the next mutation
heals anyway, so renewal retakes the record instead and the session keeps its
authority across standby.

The renewal timer uses one asynchronous heartbeat job per session, including
own-expiry reclaim. Local targets and remote targets with a direct asynchronous
carrier and already-resolved interpreter paths run their pinned control programs
without waiting in the timer callback. Each job has fresh transaction state and
never borrows another publisher's pending writes, clock observations or child
process owner, including when its continuations interrupt that publisher.
Ticks skip busy transports, active publications, teardown, an existing job and
carriers that would fall back to synchronous execution. Explicit renewal and
mutation APIs remain synchronous; they drain an earlier heartbeat before changing
lease state. Publication preparations wait behind it too, as do control-transfer
decisions, release and staged adoption; staging excludes new heartbeat ticks
until its runtime state is installed. Unsupported remote carriers rely on explicit
renewal or mutation for renewal and own-expiry reclaim, not a blocking timer.

The heartbeat updates a private lease binding and verifies the final target head
and clock before adoption. Its head is the newest valid, non-aborted
generation, and an unreadable generation newer than that head leaves the lease
unproved, as in admission. Acquisition, renewal, the unsettled-mutation latch,
abandoned-lease recovery, transfer release and artifact leases select their
head the same way, as does an owner's transfer decision, so no path re-owns a
lease past such a generation. The refusal names the file, its age and when
it becomes eligible for recovery. An existing generation only changes through
a write that verifies valid expected bytes, so nothing renews through an
unreadable one: once its target modification time is older than twice the
longer of the lease and publication periods, and never less than a day
because the writer's periods may exceed this machine's, it counts as an
expired claim that never activated. Election skips it, the next
claim fences it, that claim's activation deletes it, and a warning names it
once. Read-only status and publication discovery still skip such a
generation at any age. Changed job identity, lease binding, save path or root
buffer, or cancelled renewal, fences later phases and prevents a stale callback
from rebinding the live session or restarting its timer. An already-running
program remains part of the mutation drain until its outcome arrives; ignoring a
callback alone does not serialize target writes. This changes scheduling, not the
lease format, election protocol or target-clock authority.

### Portable project durability publication

Portable project session state remains authoritative under the target
workspace's `.niwa/` directory.  Before the first target-side state write in a live
Emacs client, niwa discloses the exact state directory, the stored data
categories, and that niwa does not encrypt them.  Acceptance is remembered
once per execution target for that Emacs process; another client or restart
discloses again.

Completed-turn saves and segment transitions stage their complete critical
artifact batch locally before target I/O. Root and canonical agent transcripts
skip duplicate fixed writes and are stored in immutable publications. Remaining
fixed files use nearby target temporary files plus atomic rename; these caches
are not the durable snapshot boundary. Numbered compaction archives retain their
physical recovery copy.
A successful session-local batch without a sidecar marker retains its staged
source locally.  A later batch with exactly one `session.meta.eld` artifact
marked `:commit-marker t` merges those retained artifacts with the current
batch in order; duplicate logical paths use the last write.  Artifacts outside
the session directory remain ordinary fenced writes and never enter the
session snapshot.

A save whose durable state is byte for byte the committed snapshot performs no
target transaction at all: the candidate artifacts are hashed against the
committed manifest, and when every one matches, the save records nothing and
`updated-at` is not even stamped, because stamping it first would make the
sidecar differ on every call and defeat the comparison.  When some artifacts
differ, only those are published. Payload comparison runs once per save and
its selection is reused for publication, avoiding a second encoding/hash of a
changed transcript. Synchronous root saves freeze the encoded bytes after save
hooks, using the buffer's file coding system. Automatic warm-local root saves
instead freeze native characters and encode once while staging; asynchronous
digests and comparison then use the staged bytes. Both paths preserve the
captured coding system and original line endings.
An omitted artifact keeps its existing
manifest entry, so the logical snapshot is unchanged while whole per-artifact
ownership proofs are avoided.  The commit marker always publishes, because it is
the transaction's commit point rather than a payload.  `niwa-save-session`
publishes regardless, for a user who wants a snapshot rather than a record of a
change.

Repeated captures within a turn reuse that file's checkpoint version and
timestamp. Backup names are the full SHA-256 of raw file contents, so identical
pre/post images share bytes across files and turns. Checkpoint records retain
their individual paths and versions. New bytes receive immutable publication
storage; previous heads keep their original bytes. Portable saves remove logical
`file-history/` entries no longer named by the checkpoint index, including
files changed and then restored to their pre-turn contents.
Portable saves write these snapshots only into immutable publications, without
an additional fixed copy. Rewind and WorktreeFork read the committed artifact;
fork staging can still materialize a fixed cache. Existing caches are not pruned
by this change.
Snapshot contents remain raw and owner-only. Readers resolve the names in the
checkpoint index; saving does not rewrite existing archived history.

Sessions do not publish `artifacts/...` logical entries. Artifact contents
reside in the [workspace artifact store](view.md#artifact-store).

Retained idle agents remain registry entries until their first conversation access;
resume eagerly hydrates only active abandoned turns needed for partial-response
recovery. See [agent persistence](agents.md#transcript-persistence-and-views).

The artifact resolver verifies immutable bytes without requiring a live lease.
It checks lease ownership only when a newer staged candidate exists, immediately
before using those local bytes. Losing ownership excludes staged content and
leaves the captured publication as the read source.

The marker transaction copies the merged logical artifacts into a unique,
never-overwritten directory below `.publications/`, records each target-native
session-relative logical and published path plus its SHA-256, and creates the
immutable `manifest.eld` last.  That directory, its artifacts and its manifest
are one target program, so the whole generation costs one round trip and the
manifest is still the last byte written inside it.  Updating the exact current
lease generation's `:publication-head` to that manifest is the only commit
point.  Every fixed
cache write precedes this commit, and no fixed or shared state is written
after a failed one.  Consequently, a reader sees either
the complete old manifest or the complete new one even if newer fixed caches
already exist.  A lifecycle replacement such as Rewind may put `:replace t`
only on the marker, which starts from an empty manifest rather than overlaying
the preceding snapshot.

An uncached read validates the manifest and all logical/control paths, returns
qualified immutable paths, and verifies the selected sidecar bytes eagerly.
Other artifact digests are verified only when those bytes are consumed, so
session listing costs one manifest plus one sidecar rather than the whole
conversation.  A nil head means the session is unpublished or incomplete.
The live owning session may resolve its newest retained local staged source
before falling back to its captured committed manifest; readers never treat
the fixed caches as authority.

Cooperative control transfer uses immutable generation-specific request and
decision records below `.lease/requests/`. Resolving request, decision, and
release-fence paths does not create their directories. Only protocol writes
create mailboxes or fence directories; inspecting a released lease or an absent
decision leaves those control directories absent. Each lease records its open
transfer generation. Ordinary rotations preserve it, so every contender uses the same
exclusive request path even when a lease rotation lands between lookup and
creation. A successful rejection rotation opens the next transfer generation;
the decision alone does not. The owner pairs a decision with that request's
generation, and the pending request remains the only requester across ordinary
lease rotations. A request must still name the
current lease's client as its owner, so one left over from an earlier
ownership cannot cross a release. Granting a request does not move
authority: the owner drains existing work, commits one final publication, and
releases with a short requester-only fence. New mutation admission is refused
while draining; the named requester acquires only after observing the released
successor, then reloads the committed sidecar and transcript before its buffer
becomes writable. The requester also reads its exact immutable decision, so a
rejection ends the pending state and exposes a fresh request action. The fence
records the later generation actually released, while retaining the request's
identity; retries therefore remain idempotent after the owner's normal
generation drift. A failed refresh releases the new lease and leaves the
requester read-only. Sidecar, transcript, target, and instruction restoration
are staged before the live session or buffer advances, so a failed follower
refresh remains retryable. View-owned drain predicates survive committed-state
adoption. Transfer state is transient session state and is not serialized in
the sidecar. A view polls that state every
`niwa-view-control-transfer-poll-seconds`, or every
`niwa-view-control-transfer-remote-poll-seconds` when the session lives on a
target; each poll reads the lease head, the target clock, and the mailbox, so
the interval trades handoff latency against time on the one target connection
the user's own work also needs. A local owner with no transfer in flight
first compares a native stamp of its request mailbox with the one its last
empty poll saw, and skips the target program while it is unchanged: a
requester adds a file to that flat directory, and lease renewal, not this
poll, detects a lost lease. Before that check, each open local view spawned a
shell every five seconds. The remote default is much longer because that
cost is real only there, and because a command in flight is also a window in
which a foreign process sentinel can issue its own remote operation on the same
connection — see [Transport reentrancy](#transport-reentrancy).

New mutation admission, including guest prompt delivery, observes transfer
state without draining or releasing the session. When that observation needs
a target program, its lease, clock and mailbox reads carry the recovery-root
and mixed-authority probes too. The ordinary authority gate consumes those
observations within the same admission transaction; it still checks recovery,
lease expiry and target incarnation. Thus an uncontested cold local or remote
admission with an owned lease needs one control program, as does a warm local
admission whose mailbox poll is skipped. A live request, recovery or acquisition
may need more. If the lease directory does not yet exist and the program skips
the added probes, the ordinary gate performs them before first acquisition;
skipped probes are never treated as evidence of absence.
No authority observation is cached across admissions. A newer grant or release
handled during a yielding read cannot be overwritten by the older poll. A
durable timeout decision still supersedes a nested refresh of that same
undecided request. Admission rechecks the local transfer fence and live lease
binding after its authority checks return, including a manual release without
transfer state.

When a request enters the ordinary mutation gate directly, the recovery-root
probe also reads the target clock for both lease checks. Before a remote
mutating child starts, its latch observation carries that probe alongside
the lease listing and record. Admission still runs before the claim. If it
or the publication barrier changes the binding, the claim observes the lease
again rather than using the earlier record.

While a transfer is in flight — a request outstanding on either side — both
sides poll at `niwa-view-control-transfer-active-poll-seconds` instead.
The idle cadence is chosen for a connection nobody is waiting on, and a
handoff composes three separate waits: the owner noticing the request, the
grant deadline, and the requester noticing the release fence. Paying the idle
interval for each turns a thirty-second handoff into minutes. Both sides
return to the idle cadence as soon as the transfer settles, so the timer is
re-armed per tick rather than fixed when the view is set up.

An unanswered request is granted by the owner's own poll once
`niwa-session-transfer-prompt-timeout` passes, so control can be taken
from a machine nobody is sitting at. That window runs from the moment the
owner could first *see* the request, not from when the requester wrote it: a
poll interval can be longer than the timeout, and measuring from the
requester's clock granted requests the owner had never displayed. Worst-case
latency is therefore one poll interval plus the timeout, and the person at
the owner always gets the full timeout to press Keep. That requires the owner's Emacs to be
alive and polling; an owner that has died instead lets its lease expire, and
the successor takes over through the expired-lease path. Grant is not
release: the owner still drains, publishes, and releases, so a request
against a busy owner sits in `quiescing` until the work it is waiting on
finishes. If Monitors are the only blockers, the owner sees one question:
“Stop N monitors and hand over?” Grant (`g`) or the same unanswered-request
timeout stops them; Keep (`k`) leaves them running. A grant never stops
other executions. If other work is outstanding, the owner waits until it
settles before stopping any remaining Monitors and publishing the final
state. The requester sees that it is waiting for the owner, not a count of
processes it cannot inspect.

A live monitor holds the handoff open even when it has no events. To hand
over before it exits or its timeout expires (up to one hour), open `/ps` on
the owning machine and press `k` on the monitor row named in the banner.
The monitor does not restart on the new owner.

`niwa-take-control`, also bound to the read-only interaction's `r` key,
routes
on lease state: an unheld or expired lease is acquired directly, because
there is no owner to ask and the lease layer's own confirmation is the whole
negotiation; a held one is requested. `niwa-release-control` is the
reverse, saving and publishing before the lease goes and leaving the buffer
read-only and following.

Ordinary acquisition replaces an expired, unactivated `claiming` generation
without confirmation. An unexpired foreign claim still protects activation;
the ordinary expired `active` and `publishing` takeover confirmations are
unchanged. Heartbeats renew or reclaim only their own client's lease.

The read-only interaction's `b` key, including while a request is waiting,
offers **take over** through `niwa-view-control-transfer-take-over`. It can
replace a live, unexpired holder that is frozen or not answering. The full
yes/no confirmation names the holder's host, buffer, last renewal and status,
and warns that its unpublished work will not be kept. Displayed host and buffer
labels omit text properties, control characters and Unicode format characters
(including bidi controls), and are capped at 80 characters.
A publishing holder
requires the stronger confirmation that the prior client is stopped, since a
critical write may still be in flight. Declining leaves ownership unchanged;
concurrent claims elect only one winner. No chooser row changes are needed:
opening held state remains read-only, closing it aborts, and `b` is the break.

The successor generation fences old commits, renewals and releases immediately.
When the old holder next observes that generation, it becomes read-only, stops
its request, agent turns and executions once its publication gate is clear, and
discards unpublished state so it can follow the new owner. Stop work is derived
again on the existing view poll or retained session heartbeat, never queued behind
a publication that could drop the interrupt. The heartbeat retries stopping even
with no view open, does not renew lost authority and ends once producers stop.
Project-file edits already performed remain; an old holder can still run until
it observes ownership loss and the publication gate permits stopping. If its
async publication reconciles against the successor's newer head, it drops its
pending local batches without rollback, acknowledgement or
retry, then releases its publication gate. Unexplained head changes still keep
unresolved recovery rather than guessing whether execution mail was committed.
Queued preparations that never published instead receive a takeover failure;
new publication submissions fail immediately after confirmed takeover rather than
keeping the stop behind a replenished queue. Renewal failure or this client's
own expiry alone does not discard queued preparations as though taken over.
Fenced retained-agent settlement retires the local runtime
without publishing terminal state or changing its retained transcript buffer.
Each provider turn records its admitted local ownership epoch: a late terminal callback
from that epoch cannot publish transcript or RESULT mail after the parent takes
control back in a later ownership epoch. A new turn in the newly owned epoch
publishes normally. Same-owner generation rotations, including remote mutation
latch changes and reclaiming this client's own expired record, preserve the
epoch and do not discard an agent's settlement. Ordinary loss remains recoverable.
Taking control back first completes the old epoch's cancellation step, but does
not wait for deferred provider cancellation acknowledgements. If publication still
blocks stopping, acquisition refuses with "Still stopping this session's previous
work; try again in a moment" rather than adopting over running work.
If reconciliation itself errors after a newer foreign generation was already
validated and bound, that irreversible fence lets the next retry tick retire the
unresolved job without another target read. Ordinary same-client uncertainty
still stays unresolved.

Entering read-only mode reports itself as a message rather than a warning.
The buffer states its own authority in the interaction zone and the cockpit
header for as long as it holds, so a warning window would repeat durably
visible state and take the frame at the moment the user is watching the
handoff. A renewal failure still warns; an observed takeover names the new host
and time and says that unpublished changes here were not kept. Neither side is
privileged: the machine that just
handed control away is a non-owner like any other and can ask for it back.

### Following a session owned elsewhere

A buffer whose session is being written somewhere else — a joined client, or
a host that has handed control away — advances through the owner's committed
publications while `niwa-session-follow-published` is non-nil, which is
the default and is read per buffer so one session can opt out through
`niwa-toggle-follow`. `niwa-refresh-session` performs the same read on
demand.

Updates are per publication, which means whole turns rather than streaming
tokens: a non-owner sees what the owner has committed, never work in
progress. The publication head in the lease record names the owner's current
generation, so an owner that has published nothing new costs one lease
observation and no artifact reads. When it has advanced, the follower reloads
the committed sidecar and segment through the same path a granted transfer
ends with, minus the lease and the write enable. A locally modified buffer is
never advanced: those edits are exactly what the transfer path refuses to
discard, except for unpublished old-holder state explicitly superseded by a
confirmed takeover.
Like lease renewal, that poll performs no target I/O while another TRAMP
operation is in progress or while a publication owns the bounded window: Emacs
runs timers and process filters wherever the main loop waits, including inside
a TRAMP operation, and the owner poll may itself publish. The next tick
observes the same durable state once the transport is free.

### Transport reentrancy

Target I/O started while another remote operation is already in flight does not
merely fail. TRAMP refuses the reentrant call, or the nested command consumes
the running command's pending output and returns an answer belonging to
something else — an absent lock reads as present, and durable state derived
from that is wrong. Every caller reachable from a timer, a process filter, or
redisplay therefore asks `niwa-transport-busy-p` first and defers through
`niwa-transport-run-when-idle`.

That predicate combines two signals with complementary blind spots. Advice on
`tramp-file-name-handler` maintains a dynamic depth counter spanning the whole
of any operation this Emacs started through a file name, including operations
belonging to other packages: a mode line that stats a remote file during
redisplay opens exactly this window. When the outermost handler returns, the
same advice re-arms package-owned deferral timers created while TRAMP had
`timer-list` temporarily bound away; otherwise the pending entry would retain
a timer that can never fire. TRAMP's own
per-connection lock property covers callers that reach the connection without
a handler frame, but only for the instants it is held — TRAMP releases it and
runs timers between the send and the read, which is the window the depth
counter exists to see. TRAMP has no global in-operation flag, so a plain
variable check silently never fires.

Neither signal sees a remote process on a separate connection, so the predicate
is necessary rather than sufficient. `niwa-session-control-fs` therefore also
refuses outright, with `niwa-session-control-fs-busy`, any control operation
issued while the transport is busy: a visible failure is recoverable, a
fabricated answer is not.

Transport integration follows both package and TRAMP lifecycle. Unloading TRAMP
cancels deferred work and detaches the handler advice; reloading TRAMP restores
it while niwa remains active. `niwa-uninstall` cancels the same work and
keeps later TRAMP reloads detached until `niwa-install` runs again; deferred
producer callbacks arriving in that interval are dropped.

The predicate only governs this package. It cannot stop the reverse case, which
is just as destructive: an idle timer belonging to a syntax checker or a mode
line does not consult it, and TRAMP's wait loop yields to timers with a command
in flight, so that timer sends its own command on the same connection and
consumes the reply this session was waiting for — our lease records arrive at
its parser, and the record we read belongs to it. Control operations, and the
whole save transaction around them, therefore run inside
`niwa-transport-with-exclusive-connection`, which suspends timers for the
duration, exactly as TRAMP does around its own critical sections. A timer the
body arms is re-armed on exit rather than lost, and a `with-timeout` opened
inside it still fires, because the bound lists are the ones Emacs consults
while the body runs; only timers that existed beforehand are held. Restoring
an idle timer preserves whether it may run in the current idle period, so
incremental cleanup continues without requiring a new user command.

Suspension stops timers, not process sentinels. `accept-process-output` with
JUST-THIS-ONE suppresses other processes' output but still dispatches their
status changes. A package performing remote I/O from a sentinel can therefore
nest inside a niwa command and receive TRAMP's reentrancy refusal. The remote
control-transfer poll limits how often a command is in flight. See
[ADR 0101](adr/0101-carry-control-operations-as-one-pinned-program.md#decision-history)
for the failure that motivated this boundary.

For packages such as projectile that advise temporary-file deletion with remote
project discovery, the following configuration suppresses that discovery while
TRAMP is already active. `niwa-transport--depth` is non-zero while a TRAMP
operation is on the stack:

```elisp
(with-eval-after-load 'projectile
  (define-advice delete-file-projectile-remove-from-cache
      (:around (fn filename &optional trash) skip-inside-remote-operation)
    (if (and (bound-and-true-p niwa-transport--depth)
             (> niwa-transport--depth 0))
        nil
      (funcall fn filename trash))))
```

The cache update is skipped only inside that window; a delete outside one
maintains the cache as before, and the entry skipped is stale until the next
`projectile-invalidate-cache`.

Note what the test is *not*. Whether FILENAME looks remote decides nothing:
the file a sentinel deletes is typically a local temporary, and it is
projectile's *project root* that is remote, so the truename crosses the
connection however the argument is spelled. The same mistake is available
inside this package, and the transport's own state is the only reliable
answer to "will this reach the target".

Turn settlement waits for transport ownership for the same reason. gptel drives it
from a process sentinel, which Emacs may dispatch from inside an unrelated
remote operation. Only the turn commit — the single-use reservation fence,
which touches no target — runs synchronously there; the publishing steps wait
for an idle transport. Cheap steps share a five-millisecond callback budget;
expensive steps return to the event loop before the next step. Durable saving
and journal checkpointing are separate steps. One admission hold covers the
entire ordered chain, so ending the request still follows saving and checkpointing
and a new request cannot overtake either. Transport cancellation and source-buffer
death retire the continuation and release its hold. Individual publication
transactions and checkpoint operations remain synchronous.

Without a prefix, `M-x niwa` lists persisted workspace sessions before
creating a buffer, after sweeping expired sessions and locks left behind by
dead Emacsen. Each candidate carries the action its authority produces,
alongside `Start new session`:

| Lease state | Label | Outcome |
|---|---|---|
| already open in this Emacs | `Switch` | switch to the live buffer |
| `available` | `Resume` | acquire the lease, writable |
| `foreign` | `Join` | read-only, following the owner |
| `expired` | `Take over` | confirmed takeover |
| unowned, with recovery blockers | `Recover` | choose Recover, Discard, or Cancel |

Ordinary verbs come from the lease; recovery blockers add a separate decision.
Whether the workspace is local or
reached over TRAMP is a property of the client's vantage point, not of the
session: two machines see one session directory through different path
spellings, and what decides the outcome is whether anybody is writing it.
The row's annotation names the machine involved — `held by desktop`,
`lease expired, was laptop` — from the lease record's `:host`, since the
client id is opaque and per-process and can only answer "is this me, now".
A lease without diagnostic host metadata displays `unknown`.

Joining an active writer opens only its last committed publication and exposes
`Request control` in the view. Expired takeover still requires the ordinary
explicit confirmation. Starting an independent session while another one is
*held* — joined or open here, not merely resumable or expired — warns that both
share project files and points to a Worktree Fork for isolation. Accepting this
general advisory suppresses it for the rest of the Emacs process, across
workspaces; refusing or quitting still cancels the start and leaves the advisory
unacknowledged. Lease takeover and destructive-action confirmations remain
per action. An expired ordinary lease does not trigger the shared-files advisory:
it no longer grants writing authority. Expiry does not prove that the former
client or a child process has stopped.

An unowned portable session retained for interrupted publication, unresolved
mutation, recovery data, or journal pins shows `cleanup blocked: REASON`.
These are distinct from ordinary age and newest-session retention exemptions.
`Recover` uses normal restore/takeover without clearing recovery evidence; manual
recovery names its retained directory. A session blocked only by journal pins
opens the workspace's journal jobs inspector. `Discard` requires a fresh,
per-action confirmation of permanent transcript/recovery loss and that the prior
client and its child writers have stopped. Project-file effects remain.
The command validates the selected session, committed publication, workspace
identity, and target incarnation without restoring conversation buffers. A live
owner, reserved transfer, pending local control program, changed target, or
unreadable authority prevents discard. So does a file below the session directory
with unsaved changes in this Emacs: discard names it before asking or settling
captures. Niwa's own conversation buffers do not count, and another Emacs's
unsaved changes are not seen. Capture settlement uses journal ownership;
unready, orphaned, malformed, or foreign-owned captures can still prevent deletion.
Approved capture omissions or recovery abandonment may survive a later failure;
the session remains and the error reports that partial progress. Discard refreshes
the chooser, even after removing its last session; it never implicitly creates a
replacement. Cancel and declining confirmation do not mutate session storage.

A failure before the manifest-head compare-and-set retains the current and
previously retained staged sources as one transient local recovery, surfaces
`Publication pending` in session status, and blocks request and mutation
admission until `niwa-session-publication-retry` succeeds or the
user explicitly runs
`niwa-session-publication-abandon`.  Mutation admission runs that retry itself
for retained batches without a job or manual recovery, at most once a minute,
never nested in a running retry and not while the transport is busy, so tools
in the session tree recover from a transient failure instead of refusing
until someone intervenes.  A retry takes one recovery claim before anything
that can yield; while it is held, mutation admission, direct publication, new
asynchronous submissions and preparations, session-buffer closure, Emacs exit
and every other retry refuse, since the retry clears the pending record before
it drains; asynchronous work accepted before the claim still drains in its
barrier, including a deferred save, which carries its gate token.  Admission
that ran a recovery admits only after observing the lease generation, holder,
expiry and head afresh, because adopting a landed head writes no lease.  That
observation is strict: generations are read newest first up to the first
valid, non-aborted one, an unreadable generation before it leaves ownership
unknown, and one after it is superseded and does not matter.  An inconclusive
proof keeps refusing later admissions until one such observation succeeds.
Admission's last step that can yield reads the target clock; one final check
without target I/O follows: a lease binding or control state that changed
since the reads began, pending work or a recovery that appeared meanwhile, a
lapsed lease or, for a new mutation, a quiescing transfer refuses.  Binding an
observation refuses one that is superseded and never restores ownership after
an observed takeover.  Every retry, explicit or
automatic, and before an unresolved asynchronous job can release queued
work, requires the execution target's
incarnation acknowledged before the failure: a probe without that baseline
proves nothing.  Replaying onto a replaced target is a separate request,
`niwa-session-publication-retry` with a prefix argument.  The retry then
renews the lease and observes the target lease head once, target clock first,
binding what it saw, so a client whose lease was taken over stops reporting
ownership.  That one observation decides.  Each transaction records its
candidate head before
the compare-and-set, so a head that landed without local adoption, for
example after a quit, is adopted and its batches consumed rather than
republished, owned or not: committed bytes grant no mutation authority.  The
remaining batches replay only over the session's own prior head while the
observed lease is this client's, and the reservation's renewal is a
compare-and-set on that observed generation; any other head refuses.
Cleanup keys on each batch's committed mark, never on a changed head, so a
quit or error anywhere in a recovery retains exactly the batches no committed
marker covers.  The mark follows local adoption: an interrupted adoption keeps
its transaction pending, and the next retry adopts its landed head, so no later
publication builds on the predecessor head.  After control loss nothing is
retained or reinstalled, since the takeover's discard of unpublished work is
final.  Each retained batch warns once per cause, however often
causes alternate, and an asynchronous checkpoint's acknowledgement receives
the already reported pending refusal, so auto-save keeps its failure mark
without warning again; a synchronous auto-save whose publication retained its
failure, as that publication reports to it, does not warn again either, though
another failure with the same text or condition data does.
Once the compare-and-set
succeeds, the transaction is durable even if the final `publishing` to
`active` lease normalization fails: the client fails closed with visible lease
loss, consumes the transaction sources, and does not create recovery or
republish the committed bytes; batches staged after it stay pending.  Normal
session-buffer closure and Emacs exit
are refused while recovery is pending, so releasing a lease cannot silently
turn the only local recovery into an unreachable temporary directory.
If publication is queued reentrantly while a live publisher is being released,
lease release converts the queued and preceding uncommitted batches into the
same pending-recovery state instead of deleting their staged sources.

`niwa-session-publication-retry` also schedules pending agent settlements.
If an agent's save hook failed before publication, fix the hook and run the
command again in the live session. It retries the staged terminal response
without sending another prompt, even when no publication batch remains.

An incomplete portable-project Rewind rollback has a stronger recovery boundary. Before
the failure is reported, its local repair directory is copied into a unique
directory below the session's target-side `.recovery/` control tree and a
`recovery-*.el` marker is atomically written last. The marker makes manual
recovery durable across client loss: restore, lease takeover, and every later
mutation admission refresh it and remain blocked until the user explicitly
abandons the recovery. Any client that can inspect the session can therefore
find the named target-side bytes. The client-local directory is removed only
after the marker is installed; if target installation fails, it is retained
and the warning reports both the failed target install and its exact local
path. Target recovery is not a publication artifact: `.recovery/` is excluded
from immutable publications, Rewind materialization, forks, and Save As
clones. Explicit abandonment is destructive and removes the target marker and
bytes (or the retained local fallback) while holding the session lease. A
successful rollback leaves no recovery tree. Abandonment records the approved
deletion in the marker before removing bytes. If cleanup stops partway through,
the marker still blocks mutation and explicit abandonment can retry, even after
the payload directory is gone. Missing bytes without that recorded intent remain
an invalid recovery marker.

Critical publication changes the owned generation to `publishing` and reserves
a one-hour ownership window before each fixed artifact write. The head commit
that ends a drain, with nothing remaining or queued, returns the generation
to `active` with its ordinary expiry in the same write, so the window closes
without a separate finishing write; work queued after it reserves again
before writing. Timer callbacks perform no
target I/O while publication is active, avoiding reentrant TRAMP calls; the
serialized publisher renews before each such write that no fresher proof
precedes, and after the final write of a batch that does not commit. An owned
lease is reserved directly; a separate renewal first runs only for a lease that
needs reclaiming. A batch that writes no fixed file and carries no marker --
agent and segment transcripts, file history, tombstones -- only stages its
bytes for the next commit and reserves nothing.
When a renewal would reproduce identical lease bytes, it verifies the target
bytes and observes the generation listing without rewriting the record. A fresh
transaction clock reading also avoids another target clock marker; reuse never
extends that reading's one-second lifetime. Ownership proof cadence, takeover
checks and the authoritative manifest commit are unchanged.
The publication entry point shares this transaction scope across admission,
reservation and commit, including direct agent publications. Its clock and
recovery observations expire with the call; nested root saves retain their
existing scope, and clocks remain keyed by target directory.
Tombstones and immutable-only file-history artifacts do not cause fixed writes
or per-entry renewals. The final proof and the immutable manifest commit still
check ownership. If one uninterrupted target filesystem operation exceeds that
window, the next ownership check fails closed and preserves local recovery.
Another client may take over an expired publishing generation only after an
explicit prompt warns that a critical write may still be in flight and asks
the user to confirm that the prior client is stopped.

The same bounded reservation wrapper covers long synchronous lifecycle I/O,
such as target-side copy, restore, and rename.  It suppresses timer target I/O
and checks final ownership but does not itself publish, commit, or drain queued
artifacts.

### Warm-local asynchronous mailbox publication

Delivering a background command's completion or monitor batch to its owner's
mailbox and automatic root or agent transcript checkpoints do not block the
editor on target programs. Only a materialized local portable session qualifies: its
save path is local, its authority is portable, a committed publication with a
sidecar exists, its root buffer is live, and it is not stopping. Local file
workspaces qualify on the same terms as local project workspaces. Remote
background deliveries instead coalesce arrivals for
the next transport-safe timer opportunity and commit them together through the
synchronous writer above. They use the same mutation preparation gate, without
changing their storage authority or format. Before that opportunity, arrivals
are producer-owned, not visible mailbox records. During the commit they remain
tentative; success acknowledgements and delivery run only after commit. Failure removes
only the batch's tentative records and leaves producers holding their output.
New arrivals during a commit wait for the next batch. Explicit saves and orderly
close drain accepted batches; a forced process kill can lose unacknowledged
producer output, never mail from a completed acknowledgement. Cold background
delivery uses this path when a save location and live root already exist;
otherwise it retains the immediate synchronous path. Every other acknowledged mutation is
synchronous too; agent mail, spawn, RESULT and settlement drain the gate first
(below) and then commit as before.

The warm-local mailbox append is one session-owned publication job that holds
`publication-active-p` from acceptance to acknowledgement, so renewal timers
stay quiet and cooperative transfer stays blocked. Its phases are admission,
freeze, reservation, generation, head commit, adoption, acknowledgement and
cleanup. Finalization keeps a separate dispatch/notification exclusion until
acknowledgement and cleanup return, even though authoritative adoption has
already released ordinary publication ownership. This lets an acknowledgement
stage an artifact without admitting a successor or running a mailbox wake
inside a yielding finalizer. The next gate-open opportunity offers notifications
before starting the successor. Each target phase is a pinned control program launched without
waiting; its result is stored by the sentinel and the next phase is scheduled
from a timer through the idle transport, never from the sentinel. The
job keeps one durability transaction context
(`niwa-session-durability-fresh-context`), entered only while that job
advances (`niwa-session-durability-call-in-context`). Its clock,
asserted-directory and recovery cells are the job's own, never joined to a
surrounding transaction, so the bounded clock freshness check applies across
event-loop turns instead of becoming an authority cache; the job's own bounded
lease proofs run between phases and fail closed after expiry or ownership loss.
The context carries no commit riders: a phase advanced from a timer inside
another publisher's rider binding commits only riders it binds itself, never
that publisher's pending writes.
The acknowledgement runs outside every transaction
(`niwa-session-durability-call-outside-transaction`), with no inherited
cells, riders, final commit or process owner.

Local control-program jobs retain their staged payload files until their
delivery timer cleans up, before invoking the callback. The sentinel performs
no file deletion or buffer teardown. A stopped-early program's unused payloads
are removed too; cleanup failure reports a diagnostic without losing the stored
outcome. Emacs exit also cleans up jobs whose delivery never ran and retries
failed staged-file deletions. A hard process kill cannot run exit cleanup.

Admission is one program carrying the clock, the lease listing and the bound
generation's record, the transfer-request listing, and the recovery-root
probe. It admits only the warm case: an owned, newest
generation whose target record proves this client's live ownership, no recovery
marker, no live transfer request naming this client, and no quiescing or released
state. Remembered lease bytes must match when present; absent remembered bytes
require the same target proof, not a local refusal or an ownership assumption.
Admission and reservation both require the target publication head to match
the session's cached snapshot, so re-observation cannot publish over unseen
artifacts. Anything else fails the job and leaves the producer holding its
output; the acknowledgement's
error is a `user-error` naming the first cause the program observed, such as
an unobserved lease directory, a newer generation or a recovery marker.
The lease updates that follow, reserve, head commit and finish, name their
declines the same way: a `user-error` naming the first unmet condition in the
order observed, such as an invalid lease record, a lease state the update does
not accept, a lease held by another client, a newer generation, a changed
publication head, an expired lease, or a lease that changed before the update
committed. Only
a failed program or an unavailable clock keeps its own error and leaves the lease
binding unchanged. Messages name the condition, never paths or lease bytes.
Freeze runs only after
admission, under the gate: it identifies the records (a record already present
is dropped), marks the new ones `:uncommitted`, prepends them to the live
queue and captures the fresh sidecar. The
reservation program carries the first fixed write, the head-commit program
carries the immutable generation ahead of the lease update, and that update
returns the lease to `active`. The commit point is the lease head, as for
synchronous publication.

An automatic root checkpoint, whose payload is the whole transcript, splits
its freeze from the work that used to run inside it. Freeze runs under the
gate and only captures: it takes the transcript's native characters as one
string with the buffer's coding system recorded, the sidecar, a copy
of the committed manifest entries, the comparability flag, the forced-save flag
and the timestamp. For multibyte transcripts it defers encoding as well as
hashing; unusual unibyte buffers retain their explicit-encoding contract. The
next idle turn stages: each artifact is written once, directly from its string
through `write-region` in a fundamental temporary buffer with an explicit
coding system and annotation hooks disabled, so no live buffer state can
change the staged bytes. There is no eager encoded transcript payload retained
for comparison; `write-region` still encodes and allocates on the main thread.
Staging also
projects the staged sidecar through its checkpoint owner. A further turn runs
one asynchronous `file-hash` control program over every staged source that has
no digest yet, across the job's retained earlier batches as well; the digests
must be well-formed lowercase SHA-256 values or the job fails and rolls back.
No transcript digest is computed on the main thread, and the generation phase
refuses to hash for itself. Only then does the selector run, using the digests
and the frozen snapshot, never live fields: it keeps payloads whose digest
differs from the frozen manifest, stamps and rewrites the small staged
sidecar -- the checkpoint-projected local file, which is the frozen
authoritative snapshot, not a fresh live projection -- computing that
sidecar's own digest, and returns the batch to publish. A nil selection is an
exact no-op and completes the job without a
reservation; it is refused while earlier retained batches are pending. Every
staged batch, including pruned ones, belongs to the job until acknowledgement
or failure, and a pruned original is not kept as recovery.

A save first runs its save hooks, serializing property-derived metadata such
as `GPTEL_BOUNDS` into characters. It may then skip transcript capture,
staging and hashing only when an acknowledged proof says nothing differs:
the buffer, owner epoch, file name, character
modification tick, coding system, multibyte state, restriction, and the digest
of the transcript's manifest entry must all equal those recorded when an
earlier save was acknowledged, and no publication is queued or pending. Because
it compares the post-hook character tick, only changes that leave the saved
characters alone can be skipped over; a parser frontier that
advanced before a failed save proves nothing. The proof is recorded only after
adoption, and only if the buffer's ticks and identity still equal the frozen
state, so edits made after capture stay modified. The synchronous publication
path is unchanged.

The 2026-10-20 compiled-copy replay used the complete 95-file real session
copy (27,795,709 bytes), restoring a 1,069,346-byte root, plus a synthetic
3,504,146-byte scaling fixture that retains the original control/fork records.
Each row below has six samples; latency and phase instrumentation are separate
runs. Every sample checked authoritative saved bytes and successful
acknowledgement. Times are milliseconds, with a 5 ms heartbeat:

| Fixture/edit | Prepare median | Stage median | ACK median | Heartbeat gap median / max |
| --- | ---: | ---: | ---: | ---: |
| Natural response tail | 9.07 | 5.31 | 141.36 | 12.81 / 15.84 |
| Natural new turn | 10.13 | 4.98 | 143.34 | 14.51 / 61.05 |
| Synthetic response tail | 10.55 | 15.36 | 162.93 | 17.54 / 51.90 |
| Synthetic new turn | 11.89 | 14.52 | 159.65 | 16.87 / 57.19 |

Before the preparation changes, prepare medians were 34.77/34.85 ms natural
and 78.14/77.37 ms synthetic. All 20 non-GC latency samples now have heartbeat
gaps below 20 ms (largest 17.94 ms); four samples with 36.92-45.66 ms of
observed GC exceed it. The uninstrumented latency samples do not establish
the exact GC stacks. A separate phase run directly observes a 40.35 ms GC
inside preparation and a 51.40 ms freeze phase; its other phase maxima are
below 20 ms, with staging at most 17.78 ms. The unconditional 20 ms goal is
therefore still unmet, not explained away as unrelated rendering.

Acknowledgement is slower than with prefix reuse alone: medians increase by
32.33-37.16 ms (25-36%). Compared with the original baseline, natural ACK is
17.67-22.86 ms slower while synthetic ACK is 17.02-26.32 ms faster. Digest
phase dwell is 41.88-44.24 ms median, including worker execution and idle
handoff, while its main-thread submission is 0.83-0.90 ms. This trades earlier
durability for editor responsiveness; it does not improve both unconditionally.

GC settings remained 800000 / 1.0, without explicit collection. Allocation
does not show an overall improvement: cumulative string-character counters
increase roughly 0.75-0.77 million per checkpoint versus prefix reuse alone
(instrumentation contributes), and independent memory profiling reports about
13.08/13.38 MB natural and 33.25/33.40 MB synthetic allocated per checkpoint,
versus 10.47/10.70 MB and 32.91/33.09 MB respectively. These are allocated
amounts, not retained heap. Encoding still allocates inside `write-region`.
The remaining transcript-sized copies are the immutable native capture and
the staging write's C-side encoding. Synthetic freeze/stage/selector spans
allocate about 4.06-4.09 / 3.63 / 0.43 million Lisp string characters per
checkpoint (inclusive counters; nested spans overlap). A byte-checked region
write from a frozen temporary buffer still allocates the full encoding in this
runtime and showed no low-risk allocation advantage. No second main-thread
whole-transcript digest remains; async digest submission allocates about
12,000 string characters and hands over file paths, not transcript contents.
The replay proves neither a hard latency bound for arbitrary transcripts nor
graphical typing/scrolling latency; the running editor was not reloaded.

On success the records become readable, the job's batches are consumed, the
producer's acknowledgement runs (execution bookkeeping completes), and only
then, unless the session is stopping, the owner is woken. Cleanup failures
after the head committed warn but do not change the outcome. On a definitive
failure before the head committed, the job normalizes a reserved lease,
removes only its own record identities from the live queue, preserves
unrelated arrivals, discards its staged batch, and acknowledges the failure.
The producer keeps its unread output and may deliver again. An execution's
terminal result retries with a stable record identity, a hash of its owner and
execution id. monitor batches stay pending, with their lines retained, until
acknowledged, and are retried only after a definitive rollback; a retry builds
new records, so a monitor batch's mail identities are not guaranteed to repeat.
An uncertain outcome retains the job instead of retrying (below).
Acknowledgement happens exactly once, including after a
synchronous-fallback carrier.

An error or lost result at or after the head commit is not decided locally.
The job reads the authoritative lease head: the candidate head means adopt
and acknowledge success; the prior head means roll back as above; any other
head, or one that cannot be read, retains the job as unresolved, records the
frozen batches as pending publication and keeps the mail identities unchanged,
because a successor head may already contain them and rolling back could
acknowledge the same execution twice. `niwa-session-publication-retry`
repeats the reconciliation and `niwa-session-publication-abandon` ends the
job as failed. Both are refused while the job is still running.

While a job is accepted its session's mutation gate is held. Work that would
change acknowledged state or capture a sidecar queues as a preparation
continuation that runs, outside the current callback, before it mutates or
captures anything: acknowledged mailbox arrivals, deferred terminal
settlement, autosave and the observational registry save. Queued entries hold
no frozen snapshot, so a rolled-back job cannot be resurrected by a sidecar
frozen earlier, and a committed job cannot be erased by one frozen before it.
A failed deferral is reported to its owner and never silently dropped.
Explicitly synchronous operations -- manual and root saves, transcript and
segment writes, spawn registration and activation, settlement publication, and
a registry save that requires a commit -- drain the gate first, so none
reports queued work as committed; an unresolved job makes them fail with the
recovery instruction. Transcript streaming and composer edits are not gated.

Automatic checkpoints use that same job, not a separate writer. Their queued
preparation rechecks modified state, the save-failed cue and retained batches
under the gate, then runs the existing root or agent transcript capture. A
synchronous save ahead of the preparation can absorb it without freezing or
publishing anything. One accepted checkpoint per buffer coalesces repeated
requests until acknowledgement. The frozen batch contains its changed
transcript, instruction and file-history artifacts, and a sidecar marker last.
If an agent has no canonical transcript to prepare, acknowledgement releases
the gate and hands the save to its synchronous writer; it does not clear the
save-failed cue as though a transcript had been published.
The marker's checkpoint candidate is validated before publication and installed
only after authoritative head adoption, including reconciliation. This retires
only the consumption receipts covered by those frozen transcript
bytes. Ancillary fixed files share the asynchronous reservation program; the
transcript, instruction and file-history payloads remain immutable-only.

Checkpoint acknowledgement runs the same success-only finish as a synchronous
save. It clears the buffer's modified flag only if its character-change tick
still matches the frozen bytes; model output or user edits during publication
remain modified for the next checkpoint. A definitive pre-head checkpoint
failure retains the frozen batch as pending publication before reporting the
save-failed cue. When publication retains work for recovery, it warns once per
batch and cause and signals `niwa-session-publication-pending` for errors; a
retained quit still propagates as `quit`.
When Clear or Rename rolls back and discards the pending changes, it signals
`niwa-session-publication-rolled-back` with the cause instead of suggesting a retry.
Further checkpoints do not blindly retry it: retry, explicit
or from mutation admission, or abandonment resolves recovery first. Retry installs the frozen candidate
without repeating the failed acknowledgement. Unlike failed mailbox delivery,
checkpoint recovery does not discard its frozen bytes. Explicit manual saves,
cold and remote settlement, and close/exit remain synchronous and drain accepted
checkpoints before saving or releasing authority. A synchronous agent writer drains before
entering checkpoint exclusion or capturing its transcript. Pending recovery
blocks close/exit even when no job remains in flight, until explicit retry or
abandonment resolves it. Explicit abandonment deletes the discarded staging
files without retaining the failed job's checkpoint again. A canceled save hook
or continuation is handled as an asynchronous failure, not re-signalled from
its timer; acknowledgement and cleanup cannot strand the next preparation.
Before capture exists, cancellation leaves modified text and the save-failed
cue for a later checkpoint rather than inventing recovery bytes.

Retained-agent buffer kills run a local query that saves unpublished transcript
bytes first and refuses the kill if publication is failed or unresolved. The
existing session exit query likewise drains accepted jobs and refuses pending
recovery; there is no second agent exit query. If teardown bypasses the buffer
query and its final save still fails, the kill hook writes the unpublished
transcript to a temporary recovery file and warns with its path. Cold and remote
checkpoints keep their synchronous path.

Gate ownership is explicit. A queued preparation runs with a fresh token that
is held in a session slot only while it runs and is passed to the preparation
as an argument; only a call carrying that token may reenter the gate. No
dynamically bound exemption exists, so an unrelated timer or callback running
during a preparation inherits nothing. The drain fails fast, with an error
naming an active operation, when a nested transport frame is in flight, a
preparation is running on the stack, or a synchronous publication on this
stack owns the gate: waiting there could not let the work advance. Otherwise
it pumps events in 10 ms steps and signals after 30 seconds
(`niwa-session-publication--barrier-seconds`). That limit is checked between
pumps, so it is not a hard bound on a single blocking operation inside one.

A preparation therefore never runs arbitrary callbacks under its token.
Notifications -- waiter wakes, root and agent wake offers, and the reoffer after
a vetoed close -- never enter the mutation preparation queue. Each session owns
one coalesced first-in-first-out set of pending notifications and at most one
timer. A notification runs at once only when the publication gate is idle (no
job, preparation or active publication), the transport is idle and nothing is
already pending; otherwise it joins the set, so a later acknowledgement cannot
overtake an earlier one. The set flushes in order whenever no work is in
flight (no job, running preparation, active publication or transport
operation); queued preparations do not hold it back, since a callback's own
mutation queues behind them. Two triggers flush it: each time the gate opens
between queued preparations, before the next one starts
(`niwa-session-publication-gate-open-functions`), and a timer that starts
at 50 ms and doubles up to 500 ms while work stays in flight. Both run only
while the root buffer is live and the session is not stopping. The gate-open
turn exists because sustained producers keep the queue non-empty: ten
monitors each emitting one line every two seconds kept publication busy for
99% of samples, and the timer alone offered no root wake in 40 seconds. A
waiter
callback can resume tool code and gated operations, so it runs with no token
and outside every transaction (`niwa-session-durability-call-outside-transaction`),
and defers or drains like any other
caller. A failing notification warns and does not stop the rest. Temporary
stopping during a close query retains actual suppressed offers without a
timer. If the close is vetoed, reopening admissions re-arms that same FIFO
once; an idle close creates no timer. A close that proceeds cancels the timer
and discards the queue during session teardown, without running callbacks.

After the checkpoint preparation changes, the original mailbox workload was
rerun with compiled code: a synthetic 6000-turn local portable session, one
4000-character result per sample, six samples per mode and a 5 ms heartbeat.
Asynchronous submission returned in 0.196-0.460 ms and acknowledgement arrived
105.028-115.540 ms later, with a maximum heartbeat gap of 6.533-7.159 ms,
against 63.907-70.177 ms of synchronous blocking (heartbeat 63.977-70.228 ms).
The earlier async ranges were 8.2-10.2 ms heartbeat and 75.4-120.1 ms ACK;
the rerun shows no blocking regression on this workload, not universally faster
acknowledgement. A separate phase-instrumented pass measured at most 1.674 ms
per async advance and 1.704 ms per containing timer; these are not added to
the uninstrumented latency values.

An immediate explicit drain waited 111.696-119.674 ms. A deliberately stalled
admission with a 0.25-second drain limit signalled at 250.244 ms without
acknowledging or discarding the job; releasing the callback completed it, with
ACK at 355.000 ms from submission. Composer text and point survived all 38
samples across latency and phase passes. This original recipe explicitly
collects garbage before each sample; no sample contained GC, unlike the
streaming-checkpoint replay above. Possible independent verifier load was not
excluded. One synthetic batch fixture, small samples, no live or graphical
measurement; this is not a hard bound on arbitrary filesystem latency,
sidecar size or GC.

The automatic-checkpoint follow-up was measured separately with compiled code
on a `cp -a` copy of a real session (95 files, 27,795,709 bytes), never the live
session itself. The restored root held 1,069,346 bytes and the selected agent
about 1.34 MB. After draining pending view-batch and coalesced-render timers
before each edit (not every observer queue), six samples per mode compared the
same frozen code's synchronous writer with its async
checkpoint entry. A 5 ms heartbeat covered submission, the acknowledgement wait
and 12 ms afterwards; no observer was suppressed. Ranges in milliseconds:

| Checkpoint | Synchronous heartbeat gap | Async submission | Async acknowledgement | Async heartbeat gap |
| --- | ---: | ---: | ---: | ---: |
| Root | 94.42-104.04 | 0.08-0.11 | 105.45-118.50 | 40.35-46.18 |
| Agent | 81.11-122.33 | 0.07-0.30 | 89.42-210.48 | 21.67-57.44 |

The largest synchronous agent sample included 41.35 ms of GC; the paired
asynchronous samples had none. Async publication removes target-program waits,
not main-thread transcript capture: a separate profile measured root preparation
at 37.61 ms (prompt indexing 15.57 ms, gptel state saving 13.20 ms including
10.43 ms of property normalization), and agent preparation at 14.06 ms. These
inclusive components must not be summed. The root therefore does not meet a
20 ms responsiveness target. A repeated agent run also reproduced a 116.90 ms
gap without GC: a restored-view batch callback took 113.55 ms, including a
74.79 ms full-rerender reset resolving an archived continuation prompt on a cold
cache. This is a restore/first-render cost, not checkpoint publication; a warm
live-editor probe took 0.5-0.9 ms. The delayed cold render can overlap the
acknowledgement wait or follow it, so the smaller paired gaps do not bound all
visible stalls.
These are copied-session timer measurements, not graphical input latency.
They precede the cancellation, abandonment and buffer-kill guard corrections;
those lifecycle corrections were validated separately, not remeasured here.

Closing the root buffer stops new admissions and drains accepted jobs before
its final save and lease release; Emacs exit does the same for every live
session before execution teardown, then waits for control programs still in
flight. A buffer-close query drains an owned root before teardown begins, and a
query that vetoes the close reopens admissions. A job that stays unresolved
refuses the close or exit for that session: it is neither saved nor
released, so explicit recovery or abandonment remains possible. A lease
release requested while a job runs is performed when the job completes.

Every committed publication, turn settlement, and lease-acquiring restore schedule publication collection
without scanning history on the foreground path. The coalesced job reads at
most 64 generations per idle slice, yielding after 50 ms between reads;
summaries cached at publication cost almost nothing, and eight a slice took
six minutes over 2,000 of them.
Publication scheduling also covers a long first root turn: agent checkpoints
must not accumulate until that root turn finally settles. Existing sessions
use the same full scan on their next publication or lease-acquiring restore.
Slices run one idle second apart: each is a wakeup, and at 0.2 s a job that
deleted a few files woke the editor three or four times a second for fifteen
seconds after every turn. A wait armed while the editor is already idle is
counted from then, and input during it restarts the count at the next idle
period. Counting it on top of the idleness so far meant a slice armed during a
long absence needed that much idle time again once the user returned.
A single target read can exceed that budget. For local Linux sessions with more
than sixteen uncached generations, batch Emacs children prepare compact
immutable generation and sidecar observations, up to 256 generations at a time.
If a reply exceeds 8 MiB, collection splits that batch and retries it. A single
oversized observation is reported as an error. The editor caches accepted
answers and resumes its ordinary scan; subsequent scans reuse them. A child performs
no deletion and needs no session lease. Cancellation stops it, and late replies
cannot revive a cancelled job. Finishing the scan yields before
marking retained files. Pending input prevents all collection target I/O,
including ownership checks and deletion after a completed scan. Busy
transport and pending, queued or active publications defer work, retrying
after twice the previous wait, up to eight seconds; an active
request does not, since a Goal keeps one active for hours and deferring to it
once left a 25-hour Goal session with 3,067 unreclaimed generations (4.9 GB).
Closing the root or losing its lease cancels the job. A job scans the
generations listed when it starts; later publications are not candidates and
do not join the scan. Admitting each one relisted the whole history per moved
head, and a session publishing faster than the scan summarized never planned:
a 50-minute run with twenty agents left 3,800 generations (3.5 GB) until the
load stopped. The plan records the head its listing reflected. Whenever the
current head differs, including at the first step after planning, every
manifest the plan has not seen joins the retained set before any further
listing or deletion, and pending deletion batches are filtered against the
grown retained set. A generation directory examined once is not statted again:
its name is fresh, its manifest is the last write of the program that creates
it, and steps run only while no publication is in flight. Only the lease owner
publishes and each new generation carries its manifest, so nothing new is ever
a deletion candidate. Each job ends with a `publication-collection` telemetry
event.
The initial history listing gets generation names and manifest modification
times in one target program, avoiding a TRAMP round trip per generation.
After a complete scan, retained manifests are read up to 64 per program,
validated, and mark their exact referenced files. All obsolete manifests are
retired before any unreferenced payloads are removed, so interruption cannot
leave discoverable heads whose bytes have been collected. Each deletion batch
contains at most 64 operations. Wholly unreferenced generation directories need
no listing and share a batch. Up to 64 partially retained generations share one
listing program, avoiding a separate target process for each directory. A
generation costs about three of these entries, and twenty agents published
about three generations a second while steps ran about once a second; at one
manifest and eight deletions per step, marking alone fell behind and nothing
was deleted until the load stopped.
Up to eight
marking, enumeration, or synchronous deletion steps share the same 50 ms
slice budget; an asynchronous deletion ends the slice immediately.
Steps that read manifests or list generations check local state and cost
only their own read. On local and direct-async targets, retained manifest
reads and retained directory listings run in the background. A cancelled
job lets its read drain without scheduling more work. Otherwise the next
step checks for input, publication activity and a moved head again, without
another full idle wait when the editor stayed idle. Each deleting program
holds the lease election lock from proof through deletion. It checks this
client's exact lease bytes **and** that no newer generation exists, since
a takeover can leave predecessor bytes behind. It also checks the target
clock before lease expiry and the planned journal pin directory's exact
entries and pin bytes. On targets that support direct-async
spawns that program runs in the background; the job waits for it, and its
report continues the job from a timer outside any remote command. A failed
proof deletes nothing, ends the plan, and reports `proof-failed`. A journal
capture pinning a session as its turns settle is the usual cause, and a quiet
session may not publish again for a long time, so one fresh job plans again
at once; a job that itself followed a failed proof leaves the next attempt to
the next publication. Other failures warn without breaking settlement or
restore.

Collection follows references rather than age: manifests can retain unchanged
bytes in older generations. It reads every published sidecar, using cached
immutable generation/sidecar facts, and retains the current head, settled-turn
representatives, journal capture pins, the newest
`niwa-session-publication-keep-recent-generations` (default 3), and their
referenced artifact files. Referencing one file in an older generation does not
retain its obsolete manifest, sidecar, or unrelated files. Artifact-only
directories remain eligible for later collection when their last reference
disappears. Superseded mid-turn heads are collectible even before their turn settles unless
selected by the grace window or pinned. An unreadable journal pin or retained
manifest blocks collection before any deletion.

Generation assembly compares staged artifact digests with the preceding
manifest after merging queued writes. Equal payloads, including sidecars, reuse
their immutable files rather than copying them again. Replacement snapshots
use only their supplied artifacts; they do not inherit dropped entries.

The generation cache retains only referenced generation names, the sidecar
locator, and first-transcript size. Full artifact indexes are discarded after
validation and extraction; caching every generation's repeated index would keep
hundreds of megabytes of redundant Lisp objects alive. Retention receives its
own copies of the compact reference lists so destructive list operations cannot
change later observations. Authority reads still verify the actual publication.

Ordinary transcript readers have no read pins. The recent-generation grace
window protects typical following, but a reader of an older non-boundary head
can lose its bytes and receive an absence or hash failure. It never silently
falls back to mutable caches. [ADR 0072](adr/0072-make-rewind-in-place-undo.md#decision-history)
records the retention tradeoffs and measurements.

Terminal retained-agent state in an already-materialized portable project session uses
the same seam: finalization first updates the in-memory transcript metadata and
registry, then publishes the agent transcript followed by the session sidecar
as one batch.  A mid-batch failure therefore leaves one retryable recovery and
blocks later mutation.  Transcript allocation may shallowly create the session
directory before the first root turn settles, but the first acknowledged agent
registry or mailbox mutation forces a full non-fork-point root snapshot.  The
sidecar therefore exists before niwa reports the child publication or wakes
a mailbox consumer; the root turn's later DONE publication still establishes
its first stable fork point.

After that first snapshot, acknowledged registry and mailbox changes publish
the sidecar with any retained transcript/artifact batches, without copying the
root transcript. The checkpoint owner supplies the committed root fields even
when live turn metadata has advanced before its deferred settlement save. The
acknowledged mutation is therefore reachable without pairing newer root state
with older transcript bytes.

An acknowledged agent mutation refuses reentrant publication queueing: its
caller returns only after that batch changes the immutable head.  Once the head
has changed, later lease normalization or buffer save-hook failures are
diagnostic cleanup failures rather than grounds to roll live agent state back.

Strict metadata and archived-transcript updates use the publisher's same
required-commit contract. Reentrant calls fail before staging or queueing any
bytes, leaving the caller free to retry after the active publication. A
post-commit cleanup failure remains diagnostic because the new head is already
authoritative.

Mailbox delivery consumes records after inserting their transcript blocks
successfully. Acknowledgement itself performs no publication: the owner retains
the removed records and merges them into ordinary persisted mailboxes until the
receiving root or retained-agent transcript commits. A failed checkpoint leaves
that pending consumption intact, without removing newer arrivals. A crash may
redeliver mail but cannot leave a committed removal without its delivered text.
Empty acknowledgements do no work.

Transcript-checkpoint preparation excludes nested transcript writers for the
same session, including segment rotations and fresh chapters. Ordinary
sidecar-only mutations remain admissible through committed projection.
Terminal checkpoint preparation additionally excludes other writers,
including observational sidecar writes from save hooks. Only the owning writer's
final prepared publication is admitted, so tentative terminal activity and
RESULT state cannot escape through another sidecar. Other sessions remain
independent; the exclusion unwinds on failure. Ordinary consumption needs no
such exclusion: committed root projection and pending records keep sidecar-only
writes coherent while the live conversation advances.

Observational agent persists are not acknowledged mutations.  Activity
transitions (blocked/waiting flavors and their release) and explicit mailbox
discards debounce into one sidecar-only registry save
(`niwa-session-persistence-save-agent-state-soon`, landing as
`niwa-session-artifacts-save-agent-registry`): the sidecar carries the
agent registry the persist is about, and the transcript segment is committed
at settlement, so the observational path never saves the segment or scans
snapshots. A portable session publishes the
sidecar alone as a one-artifact commit and the manifest overlay keeps every
other committed entry; a portable session whose sidecar is not yet committed
skips the save until the next critical commit.  A synchronous acknowledged
commit absorbs a pending one, and
Emacs exit flushes the rest.  Recovery treats every active activity
identically, so a crash inside the debounce window costs at most a stale
activity flavor or a repeated explicit discard. See ADR 0112.

Diagnostic streams (telemetry, hook, and repair logs) reach a
remote target as one pinned `append` operation carrying only the delta.  The
append works in place, so a crash mid-operation can tear one trailing line of
a stream nothing reads at resume.  A flush admits once -- recovery refresh and
lease check -- and each append then runs in a program that first verifies the
exact lease bytes this client last committed and lists the lease directory; a
failed proof retains the content for the next flush, and a newer live
generation ends the client's assumption.  No lease record is rewritten for
diagnostics.  Publication is held active meanwhile, so a critical publisher
reached from a sentinel queues and is published through the ordinary reserved
path afterwards.

Project and file-workspace lifecycle commits use the immutable publication
head. A fork acquires one fresh child
lease in hidden staging,
publishes a complete `:replace t` child snapshot, then moves the staged tree
with its `.lease/` and `.publications/` control state while the bounded lease is
reserved.  The child's save path changes immediately and restore retains that
same generation; it is never released and reacquired at a discoverable path.
The replacement manifest contains the selected transcript, accepted-plan
evidence, retained agent transcripts, file-history artifacts, and any other
logical entries of the Source's committed manifest, never its fixed caches.

Rewind does not rename or exchange the session directory. It
materializes only logical committed artifacts, excludes `.lease/` and
`.publications/` by construction, restores project files under a bounded lease
reservation, then commits the complete rewound snapshot with one `:replace t`
sidecar marker against the current generation and head.  A pre-commit failure
revalidates the same authority before rolling project files back.  Incomplete
rollback fails closed visibly and retains recovery bytes; the control trees
and current lease generation are never copied, moved, or replaced.

Rename commits only the display-name metadata against the
current publication head. The session ID, directory, lease generation, and
artifact paths stay fixed. A failure before commit restores the in-memory name;
a failure after commit retains the committed name and reports the failure.

Save As captures the parent's current committed publication
through the `niwa-session-save-as.el` transaction while holding its lease.
That module materializes only the manifest's logical artifacts in hidden child
staging, acquires a fresh child lease before writing them, commits one complete
replacement publication, and moves the staged child into discoverability
before releasing the parent.  Adoption target-verifies that already-owned
child lease, transfers its exact path, generation, and renewal responsibility
into the live session, and only then releases the old parent path; it never
reacquires child authority after live mutation.  The child therefore starts
with one publication and no copied lease, publication-history, recovery, lock,
or staging controls; work is proportional to current logical state rather
than the parent's retained history.  Its in-memory session is built by the same
explicit slot policy as every Save As path: logical containers are deep-copied,
the workspace and immutable execution-target identity are shared, and all
request, queue, publication, transfer, and lease runtime is reset.  Pre-commit
failure, including cancellation or another nonlocal exit, removes staging and
releases any child lease while leaving the parent unchanged. Once the marker
commits, later finalization failure
retains the independently resumable child and reports the failure instead of
rolling it back. If the final staging-directory rename itself fails, session
listing recognizes that hidden committed child by its verified publication;
the live buffers and lease stay attached to that recoverable path.

Pending input, its delivery pause and failure pause, and recovery issues live in
the sidecar. Queue and pause changes are written by the coalesced sidecar-only
save, never a transcript save. Queued follow-up delivery writes one durable
`dispatching` mark before dispatch and nothing after it; the turn's own saves
record the delivered prompt. A restart reloads a `dispatching` entry as
interrupted input requiring review, so a submitted prompt is never replayed.
Live submission objects and edit state are not persisted. There is no
queue-size cap.

A failed root turn marks leftover steering for review and sets the failure
pause; uncertain queued dispatch likewise requires explicit retry. An aborted
root turn instead detaches ordinary leftover steering and sets the user delivery
pause whenever either pending category remains, without setting a failure latch.
The hold prevents automatic follow-up, background-event and Goal turns.
`C-c C-r` clears both holds and dispatches leftover steering first. Adjacent
host entries combine; each browser entry retains its own grant and attribution.
Subsequent queued follow-ups drain as usual. A new explicit root send
rebinds only ordinary detached steering to the new request and releases the
interrupt hold. A genuine failure's review entries are not implicitly rebound.
The pause banner shows only while entries remain.

A saved model selection that no longer resolves uses
`niwa-model-fallback-provider`, or the host default when that option is nil,
with a notice; without either, history stays readable while requests wait for a
model choice.

That fallback is for the ordinary session baseline only. An accepted
implementation policy resolves its exact provider/model and effort without
fallback; a failure leaves Direct retryable or pauses active Goal work.

Recovery issues are informational unless an owner that re-checks them reports
them as blocking: Codex login, a missing preset (cleared by applying any
preset) and a saved model with no available fallback (cleared by selecting a
model). Blocking issues refuse root requests. Provider failures, failed agents,
naming, effort and fallback notices are informational; the next root request
clears them, because that request is the retry. Informational notices also have
a **Dismiss** control in the local view, and successful retained-agent dispatch
clears only that agent's previous notice. Dismissal checks current session
mutation authority and uses the coalesced sidecar save; it does not erase the
retained terminal result or transcript. Blocking issues cannot be dismissed.
Only a structured
model-not-found signal (provider code or HTTP 404) moves a session to
`niwa-model-fallback-provider` or the host default, with a visible notice.

Standalone Plan metadata and its implementation retry record live in the
sidecar; draft and accepted artifacts live under `local/plans/`. The retry
record identifies completed preparation steps, cached Summary evidence, the
Worktree fork point, reservation and published fork, the accepted
implementation selection, and any reserved Goal construction. It allows retry
without repeating an accepted rotation, summary, fork, or Goal.
See [Plan execution](plan-mode.md) for the Here/Worktree, Fresh/Summary, and
Direct/Goal workflows and their failure handling.

Direct implementation captures the accepted model and effort on one request; retry reuses
that selection. Goal construction persists them on
the Goal before clearing source recovery. Both Here and Worktree leave ordinary
session policy untouched; a Worktree fork copies the planning session's
defaults and preset. The accepted
budget sets the Goal slot only, never `niwa-goal-token-budget`. There is no
baseline snapshot/restore scheme, so concurrent user setting changes survive
settlement. Effective views, logs, and reminders do not become saved defaults.

The telemetry stream and diagnostics directory are observational artifacts,
not resumable state. They are append-only within a run and are never consulted
to restore a session. Because nothing restores from them, a session saved on a
target keeps its profiler run directory on the client instead — in a per-run
temporary directory, not `diagnostics/` — so a multi-megabyte profile never
crosses the connection. Diagnostics for such a run are consequently not
portable. See [`telemetry.md`](telemetry.md) for the event schema, redaction
boundary, and profiler procedure.

The Goal remains in the session sidecar as a strict record: identity,
objective, status/reason, token/time/turn accounting, optional budget, optional
accepted-plan reference and implementation policy, and timestamps. The required
`:implementation-policy` value is either `nil` or exactly
`(:model-provider STRING :reasoning-effort SYMBOL-or-nil)`;
the provider label is `BACKEND:MODEL`.
`niwa-implementation-policy.el` owns validation, exact model resolution, and
current root-policy selection. Active ordinary root Goal turns and resume use
that record; new ordinary chat with an inactive Goal uses the baseline.
Already-admitted turns retain their snapshot through settlement. Child work
does not inherit the root's model policy.

Older records without `:implementation-policy` and malformed policies load as
no Goal; transcript history stays readable. An implementation policy with the
retired `:permission-mode` key instead blocks loading to preserve the saved
Goal. Remove the key with the [offline migration command](#explicit-session-migration),
not by saving a replacement Goal.

The Goal's `:tokens-incomplete-p` flag preserves
missing native usage across save and reopen; the numeric count then records only
a lower bound. Provider usage is authoritative when available. The request
estimator supplies the fallback for gptel; native requests with missing counters
follow the [incomplete-usage budget policy](goals.md#token-budget).

Worktree sessions are ordinary sessions whose `:working-directory` is a
Git linked worktree under the same workspace, created by `/worktree
create`. Git availability, worktree-command support, and branch validity are
checked on the session execution target before any worktree state is created.
The linked checkout and its session remain on that same target, while
setup-context paths use the target-native spelling. The old session remains
live; the new session does not inherit active requests,
tasks, retained agents, or transcript history. Unless `--clean` is used, the
new data buffer starts with a visible setup-context user turn explaining the
source session, source directory, worktree directory, branch, purpose, and
warnings. That turn is not sent automatically.

When a saved session's working directory no longer exists, it remains visible
in the resume picker. Resume prompts for an existing replacement inside the
workspace and persists that directory after the session opens successfully.
For a Worktree Fork this does not recreate Git state: its original worktree
path, branch, base commit, and fork type remain origin metadata while its
current working directory changes. The picker labels the original path as
missing or the session as retargeted.

A live session whose local working directory disappears, such as a worktree
removed with `git worktree remove` outside niwa, moves to its workspace root
at the next durable mutation (save, publication, turn start, or execution arm)
or publication retry. Every live buffer whose `default-directory` still names
the missing directory moves with it, and one warning names both paths.
Otherwise processes started from those buffers fail, leaving publication
pending with no way to retry it. Remote directories are not probed on this
path; they rely on the resume-time prompt above.

The prompt-index is rebuilt from `niwa-transcript-segments`
over the live segment. Only shared `user` spans whose real prompt text
starts outside gptel-owned org tool/reasoning/summary scaffolding become
rewind entries, so property drawers, compaction summaries, tool glue, and
stale structural gaps are not offered as user turns. The rebuild is one
forward pass: the block-depth prefix each span needs is carried along
rather than recounted from the start of the buffer per turn, which matters
because the rebuild runs on every settled save and a live segment is
bounded only by the compaction threshold.

A saved root exchange is identified by its session and `:exchange-id` in
that index. Admission reserves an opaque ID, not a turn number. Retry keeps
it but retires the failed response's fork point. A fork keeps the retained
prefix under its **own** session ID. Rewind removes the discarded identities;
even a replacement with identical text gets a new one. See
[ADR 0073](adr/0073-identify-fork-points-stably.md).

A turn that auto-compaction carries into a new segment keeps its prompt entry
in the segment where it started, and that segment never sees the turn's final
response. When such a turn settles in a segment with no prompt of its own, the
save writes its fork point there and adds a `:continuation` plist (segment,
resume position after the inherited summary, fork-point ID, and transcript
cutoff) to the original entry. The entry itself is unchanged, so turn
numbering, rewind, and fork behave as before; journal capture reads the turn
from its continuation.

Saved evidence reads check the caller's workspace and Inbox audience anew.
They use one committed head without resuming the session. They restore and
classify the verified transcript before clipping from the indexed prompt to
the matching completion record. Across rotations, each successor starts
after its [verified inherited prefix](compaction.md#segment-integration).
An incomplete or unproved exchange cannot substitute a nearby answer.
The [conversation tools](address-to-resource.md#agent-activity-results-and-history)
use `sessions://SID/history/turns/ID` for this proof. A fork's metadata links
to the parent's exchange by the recorded fork point, not the display number.
Neither a copied prefix nor a link transfers access to a private tool result.

Submitted files use the same committed exchange boundary. Pending input
retains the exact bound token ranges and submission digests, not delivery
proof. After dispatch, the prompt index can carry an opaque attachment ID,
owner and exchange IDs, encoded media basename and display name, kind,
type, byte count and digests. No second media store is created. Existing
[workspace cleanup](architecture.md) still applies. The standalone 0.9 to
0.10 migration preserves queued file references but cannot establish past
delivery from a filename or transcript.

The evidence is the outbound message, not a claim about what the model saw.
gptel checks the admitted message on a successful response; Claude Code
checks the submitted ACP content after its SDK echo matches the text and
image count. The SDK can still re-encode images. Text recovery verifies both
the source and the bounded, formatted excerpt. A PDF sent only as converted
pages is identified as such; those temporary pages are not retained, and
the source PDF is not returned in their place.

Delivered reminders and completed tool-response fragments also persist as
trusted transcript records. The [history adapter](tools.md#retained-provider-history)
preserves reminder message boundaries and exact tool-call grouping across
follow-up and restore. Compaction discards records with removed history; edited,
filtered or incomplete fragments use normal backend serialization.

Tool IDs are established before persistence by the
[tool-result rendering adapter](tools.md#tool-call-identity-in-transcripts).
It renders each completed call from its own authoritative request record;
normalization and restoration preserve those IDs. No scan of result text guesses an original ID.

After niwa restores persisted bounds, session restoration calls
`niwa-transcript-normalize-properties`. The transcript module reapplies
properties from its canonical structural ranges; persistence does not parse
transcript control forms itself.

Hook execution logs are append-only diagnostics.  The in-memory
`hook-log` slot is transient and capped, while `hook-log.eld` keeps the
session's persisted hook entries as sanitized plists.  It is not read back
into live session state on resume.  Entries recorded before first
materialization are backfilled when the session directory is created.

Failed hook, repair, and telemetry appends stay queued and retry after the
next successful session save; they never block critical publication.
Portable project diagnostic appends are collected per session batch and sent
as their queued delta in one program after the batch body. On targets that
support direct-async spawns the program runs in the background: its callback
touches only in-memory state, and at most one runs per session. Appends
collected meanwhile, and appends the program did not write, wait in an 8 MiB
per-session backlog for the next batch; a failed append warns once per path.
Other targets, and the flush at Emacs exit, run the program synchronously. A
nested flush for another session proves that session's lease independently. A
crash may tear the final line.

For niwa chat buffers, save-time advice around `gptel--save-state`
strips every gptel request-config Org property (`GPTEL_BACKEND`,
`GPTEL_MODEL`, `GPTEL_PRESET`, `GPTEL_SYSTEM`, effort, tools, and the
rest), keeping only `GPTEL_BOUNDS`. The sidecar is the sole durable
source of session request configuration; a stale drawer copy would
otherwise override live buffer-locals through gptel's send advice
(`gptel-org--send-with-props`), silently undoing a mid-session model
change. The same strip runs at chat-buffer initialization and agent hydration,
preventing transcript properties from overriding sidecar request policy. Chat
initialization preserves the incoming buffer-modified flag around this derived
cleanup: stripping configuration must not turn a clean read-only follower into
a locally edited buffer that cannot follow or request control. Existing local
edits remain modified, and later setup hooks do not share this exemption. Restored
sessions rebuild model, effort, and preset from the sidecar
(`niwa-model-apply-session-policy`, `niwa-preset-restore-session`).

### Resume contract

On-disk state normally reflects a completed turn boundary. Pending tool calls
remain non-recoverable. Abort/error teardown is an explicit save boundary after
prompts, agents, and the current request have been cleared, so resumed sessions
do not resurrect aborted runtime state. Managed execution registries are
likewise transient: resume never reattaches an operating-system process. After
acquiring the session lock, resume queues a model-visible reconciliation
reminder: prior commands may still run or have partial effects, so the next
turn must inspect current state and prefer the newest user request. Aborting a
live root request queues the same reminder before the explicit save boundary.
Saved ToolCall rows remain readable, but eval expressions are not checkpointed
or replayed. Resume atomically repairs stale execution rows across the restored
segment and its archived predecessors before rendering the view;
[Committed conversation checkpoints](#committed-conversation-checkpoints) says
when a row becomes `archived` or `lost`. For each lost monitor, resume publishes
a non-waking root mailbox notice with the same repair, for the next model turn.
Reconciliation can change transcript length;
both fork staging and restored-buffer hydration reserialize `GPTEL_BOUNDS`
before saving or publishing repaired text. This keeps later tool and hidden-audit spans aligned after
reload, including staging buffers without gptel save hooks. These repair saves
rewrite only `GPTEL_BOUNDS`, not gptel's full save state: hydration precedes the
chat setup that keeps gptel's request configuration out of the drawer.

Project and file-workspace sessions restore the committed publication head;
unpublished segment files never advance their counter. Read-only inspection
repairs neither.

An active persisted Goal is restored `paused`, with an explicit session-resumed
reason; opening a session never dispatches Goal work. `/goal resume` is required
to continue. Rewind preserves session preset settings but clears Goal state.

Resume restores the workspace's instructions from its instruction store. It
first settles any Rewind intent the session left there (see [Rewind](#rewind)),
then merges the store into the workspace, so instructions created by other
sessions or Emacs instances stay. Old per-session instruction snapshots are not
restored on resume, even when no workspace store exists. New notes may create a
fresh current store; there is no old-data migration. Restored taken notes remain
taken but paused until the user takes them again or sets the workspace dial for
this Emacs session; restoration does not start Buddy or read the saved dial.
An unreadable store is reported;
resume continues without clearing the instructions already loaded. The session
then counts as owing a Rewind resolution, so request admission keeps trying to
settle and refuses while the store stays unreadable.

Resume is not the only time the store is read. The instructions are available
as soon as a workspace is first activated in an Emacs, before any session
resumes. Opening or refreshing the notes list observes the store again, costing one
target-side hash when nothing changed. Activation skips a remote root without
a live connection.

The store is written through the pinned control-file programs under
`.niwa/leases/instructions/`, each write naming the hash it was based on:

- a creation is written at once;
- other changes are written after the command, at each session save, and at
  exit;
- a stale write merges per instruction UUID and refuses an edit to an
  instruction another client changed, keeping its request text on the kill
  ring.

A first note in a recognized project creates `.niwa/` and its store. Outside
a project, automatic persistence requires existing workspace state; otherwise
notes stay in memory with a notice. Imports do not create workspace state in
arbitrary directories. While a minibuffer is active, writes wait until the
command that read it returns.
Edits held back by an unreadable store remain pending. Flush retries wait for
the checkpoint interval, except for a forced flush such as Emacs exit; the
unreadable-store warning is shown only once while the failure lasts.

### Explicit session migration

The standalone [migration script](https://github.com/FrauH0lle/niwa.el/blob/master/scripts/migrate-sessions.el)
accepts a session directory, a project root, or its `.niwa/sessions`
directory, and with `--user` the user-level state. The session chain is
`v0.6.0` → `v0.7.0` → `v0.8.0` → `v0.9.0` → `v0.10.0` → `v0.11.0` → `v0.12.0` → `v0.13.0` → `v0.14.0`.

The `v0.14.0` step seeds `:ancestor-checkout-roots` from the saved
`:worktree-source-root`, or leaves the list empty if none was recorded.
It records `:canonical-working-directory` only for a local session whose
directory lies inside the saved workspace root and whose checkout still
exists; otherwise the field stays absent. It drops `:sandbox-mode` and
`:ptc-checkpoints`, which nothing reads since child-process confinement and
ToolCall were removed; the backup keeps them.

The step also seals the authoritative head's current root segment when its file
exceeds `niwa-session-seal-threshold`, with the same cut and verification as a
live seal. It writes the part, index, tail and sidecar as new files and changes
only the head manifest, so older manifests keep the uncut segment. The files
are read back and compared with the uncut transcript first; on a refusal or
difference the session migrates unsealed and the report names the reason. The
report gives the sealing time per session and in total, and warns when the
turns kept in the tail still exceed the threshold. Sealing expires old
citations of the active segment, as a later save would. Retained children are
not sealed here; they seal at their next settled turn.

The step indexes each retained publication, verifies each old
working-context edit against that conversation's tool groups, merges native
and gptel choices in transcript order and converts the hidden records into
source selections. Before the verified task heading of a retained child,
migration replaces the copied prefix with the parent's selected evidence.
It omits deselected tools and, even if the parent never edited its context,
current-state deliveries; it keeps their events, preserves literal assistant
notes, and keeps the child's own selection independent. It does not modify
the parent through this copy. Historical edit-size rows stay intact.
It resets instruction acknowledgements and preserves native delivery IDs as
historical only; it creates no dispatch evidence or new grants. Missing or
ambiguous source proofs stop migration before installation.

A saved selection that no longer matches its transcript selects nothing, as in
`v0.13.0`: the full history is kept, and the report counts these selections.
An archive whose bytes no retained generation published as the child's own is
converted from the child's task heading at its recorded offset, or from its only
task heading. With neither, one that holds an edit or current state stops migration.

Each rewritten transcript has one coordinate map. The migration script
rebuilds gptel bounds, prompt and continuation positions and rewind cutoffs
from verified anchors. It maps retained task offsets, copied-prefix proofs
and both current and historical native submitted-input boundaries through
the same edits. A submitted-input boundary left behind by compaction or a
rewritten row can lie past the end or inside a receipt; it stays past the end
or moves to the receipt's end, so it protects no less than before. Generations
that share a sidecar but index different transcripts each get their own. Root inputs name a numbered segment; child inputs name the
active private transcript, not its archived copies. An unclassified field
in a coordinate record or an ambiguous mapping stops installation.

On a rewritten artifact `:migrated-from-sha256` binds the former
digest to the same immutable published path. An old citation still needs the
same session and path, and the new bytes must verify. A later replacement
expires that citation as usual. Exchange and fork-point identities stay intact.

The `v0.13.0` step assigns `:origin user` to existing sessions. A session
without a recorded origin counts as user-created; neither its name nor its
last turn establishes that it was created automatically.

The `v0.12.0` step changes the session's `:preset-name` from `niwa-implement`
or `niwa-lean` to `niwa-standard`, and from `niwa-bash` to `niwa-minimal`.
The old `niwa-note` marker becomes `niwa-standard` with `:note-conversation`
set on the original conversation, not its forks. Existing draft retirement
states are preserved. Resume and the session picker use the flag, not the
preset, to identify note conversations.

This step removes the retired `("niwa" "ToolCall")` path from frozen agent
roles and their `gptel-tools` lists. It also removes explicit `(:tool "ToolCall")`
selectors bound to that path, but preserves custom group selectors. Its
replacement, `niwa-call-tool` inside live `eval`, requires broader authority,
so migration never grants `eval`. Roles without `eval` or another call route
may lose access to deferred tools. If an earlier migrator already marked a
copy v0.12.0, migrate a fresh copy from the v0.11.0 backup instead.

**Run the project command**, not just the session command, to update the same
base preset names in schedules, note settings, Delegate launches and the
Router's saved Inbox assignments. `niwa-note` in note settings also becomes
`niwa-standard`. Custom preset names, model choices, other frozen role grants,
prompts, transcripts and run history are not rewritten by this step. Update
external configuration yourself, including launch menus and preset inheritance.
If you overrode a retired built-in under its exact name, the stored symbol
cannot distinguish your override; review those choices before resuming jobs.

The `v0.11.0` step updates frozen role snapshots: exact grants (including
deferred ones), inherited native provider paths and literal tool-event hook
matchers. It uses the original native binding or, if absent, a unique old
built-in match. Group and inspection grants and empty restrictions stay
distinct. A foreign `(:tool "read")` with a saved `("extra" "read")`
binding becomes `(:tool ("extra" "read"))`, not Niwa's new `read`.
Tool hooks match case-sensitively. Migration checks literal tool matchers
against native paths, qualified grants and built-in group members, including
deferred ones. It refuses ambiguous names (for example `extra/ApplyPatch`
alongside deferred `edit`), new-name collisions without a saved binding,
and tool regexps that matched an old name with case folding but miss its
replacement without folding. Non-tool regexps still inherit the buffer's
`case-fold-search`; migration leaves them alone. Review conflicting
roles on the old installation before retrying; use qualified selectors
and exact hook alternatives. Changing
a role definition alone does not update an already frozen agent.

The same step updates the `Bash` and `Eval` keys in untracked effects so
Rewind can warn about gaps in workspace snapshots. It preserves effect
reasons, recorded calls and expressions.

For **external configuration**, update presets, roles, skill bridge lists,
hook matchers (including case-sensitive regexps) and command checks yourself.
Use the following mapping for Niwa tools only. All targets belong to `niwa`;
the web group remains `web`. Use `(:tool ("niwa" "read"))` or
`(:tool ("niwa" "eval"))` for a single tool, not the broader `read` or `eval`
group. No old spelling is an execution alias.

| Former names | Current names, in order |
|---|---|
| `niwa-web/WebSearch`, `niwa-web/WebFetch` | `web-search`, `web-fetch` |
| `Read`, `Glob`, `Grep`, `ApplyPatch` | `read`, `glob`, `grep`, `apply-patch` |
| `Eval`, `Skill`, `Bash`, `Monitor` | `eval`, `skill`, `bash`, `monitor` |
| `WriteStdin`, `StopExecution` | `execution-io`, `execution-stop` |
| `EmacsFind`, `EmacsDescribe`, `Imenu`, `Treesitter` | `emacs-find`, `emacs-describe`, `imenu`, `tree-sitter` |
| `XrefDefinitions`, `XrefReferences` | `xref-definitions`, `xref-references` |
| `Agent`, `InterruptAgent`, `SendMessage`, `WaitAgent` | `agent-start`, `interrupt-turn`, `send-message`, `wait-for-mail` |
| `Ask`, `Notify`, `Schedule`, `TaskWrite` | `ask`, `notify`, `schedule`, `task-write` |
| `CreateGoal`, `UpdateGoal`, `NoteWrite` | `goal-create`, `goal-update`, `note-write` |
| `SharedCreate`, `SharedEdit`, `SharedSaveImage` | `artifact-create`, `artifact-edit`, `artifact-save-image` |
| `Inbox`, `Delegate`, `Outbox` | `inbox`, `delegate`, `outbox` |

Regenerate callable links from `tools://` for the receiving request. They are
not persisted grants. Existing-note operations take `note` addresses and use
`close` to mark complete. Board and document edits take `artifact`; known-thread
actions take `thread`, not a connection/ID pair. Event-backed replies still
need a receipt. The converter never runs or rewrites commands, expressions,
prompts, transcripts, file snapshots or historical receipts. Unidentified
bridge children stay private in shared history.

The `v0.10.0` step uses a unique settled fork point as the exchange ID only
when the published index and verified transcript agree on the prompt and
completion. Unknown turns remain readable in history without an exchange
ID. In particular, an old continuation lacks exact copied-tail bounds.
The same step drops the derived `:agent-types-snapshot` and the obsolete
`(agent-listing-delta)` reminder recipe from frozen agents. It preserves other
recipes, model settings, prompts, historical messages and tool results.

For each retained agent, the converter replaces named inspection tools in
the frozen role with `(:inspect FAMILY)` permissions. For example,
`(:discoverable (:tool "ListExecutions"))` becomes
`(:discoverable (:inspect executions))`. Group specs stay groups. A retired
tool's provider description override goes away with its schema.

| Former Niwa tool | Family | Former Niwa tool | Family |
|---|---|---|---|
| `ListSkills` | `skills` | `ToolSearch` | `tools` |
| `TaskList` | `tasks` | `GetGoal` | `goal` |
| `ListAgents` | `agents` | `ListExecutions` | `executions` |
| `SubscriptionUsage` | `quotas` | `InboxLookup` | `inbox` |
| `EmacsManual` | `info` | | |

A default child may have inherited a native tool only in its frozen
`gptel-tools` list. The converter moves each retired `("niwa" NAME)` path
to an active inspection permission on the role, without adding general
`read` or promoting unrelated tools. Other categories are unchanged.
An unqualified name in the table is assumed to mean the built-in unless
the saved native list binds that name only to another category. If a custom
tool shadowed a built-in without a saved binding, check the frozen roles on
a migrated copy before using them. The converter does not edit skill files.

Update custom presets and role definitions with the same mapping, preserving
`(:discoverable ...)`. In skill [bridge lists](skills.md#eval-bridge-tools),
replace each former inspection name with `inspect:FAMILY`, not `read`.
Use [inspection grants](tools.md#inspection-grants) for new configurations.

Migration never infers a `:history-copy-boundary` from lineage. A fork point
can survive a later Save As. Old copies without that field keep ordinary
history but cannot prove ownership of private delegation rows. New forks
and Save As copies record the new session ID, segment and exact copied
body length and SHA-256, excluding the mutable leading property drawer.
Only rows after that verified prefix belong to the new session. Later
segments need their own session ID and verified inherited prefix.

An old transcript citation is a separate question: one may include several
turns or only delivered mail. `niwa-migrate-session-history-range` requires
the recorded session, logical name, immutable artifact identity and checksum.
It returns private provenance for that exact filtered range, not a turn or
an address for the whole conversation. Missing or conflicting proof stops
link conversion. If the artifact is no longer in the authorized publication,
the range is unavailable. Migration never rewrites conversation prose.

The `v0.9.0` step removes the
retired `:permission-mode` from a stored Goal policy. It keeps the model,
reasoning effort and all other Goal state. Only the old `ask`, `edits` and
`full-auto` values are recognized; any other value blocks conversion.
The `v0.8.0` step adds
`:latest-late-delivery`. It preserves an already recorded receipt, otherwise
sets it to `nil`; it neither infers delivery from mail nor replays a wake-up.
Publication head names and journal pins stay unchanged in this step.

The `v0.7.0` step stores persisted Lisp data as `.eld` instead of
`.el`. It renames each session file family (`session.meta`, lease and
transfer records, publication `manifest`s, the per-session logs and
`tool-results/media` records) and rewrites the names a manifest or lease
records. Published `.data` files keep their names; only the published
sidecar's bytes change, and its checksum is recomputed. The migrator rejects
versions outside the chain and does not import per-session artifacts. Before
opening an older project with 0.13.0, stop Niwa on all clients, back up the
project state and run the project command locally, even for 0.12.0 projects.
Upgrades from before 0.7.0 also need the user command.

```bash
# Only for upgrades from before 0.7.0: rename the user-level state
# (~/.niwa and the XDG state directory).
# A batch run does not read your init file: for a customized
# niwa-user-dir, add --eval '(setq niwa-user-dir "...")' before -f; to try
# it on a copy first, run it with HOME and XDG_STATE_HOME pointing at the copy.
npx @emacs-eask/cli emacs --batch -L . -l scripts/migrate-sessions.el \
  -f niwa-migrate-session-main -- --user

# Migrate every session of a project and its workspace state:
npx @emacs-eask/cli emacs --batch -L . -l scripts/migrate-sessions.el \
  -f niwa-migrate-session-main -- /path/to/project

# Or migrate one session:
npx @emacs-eask/cli emacs --batch -L . -l scripts/migrate-sessions.el \
  -f niwa-migrate-session-main -- /path/to/project/.niwa/sessions/SESSION-ID
```

`--help` prints usage. The command reports each outcome and exits nonzero on
failure. A project run checks workspace changes before staging any sessions
and rechecks them under the workspace lock before applying them. Resolve
conflicting names or unreadable records before retrying. This is not a single
transaction: a project run continues past individual session validation
failures, but a live session or pending recovery aborts the whole run before staging. An
expired active lease counts as closed. A released lease with no publication
is renamed like any other v0.6.0 session and reported as empty on later runs;
a stale fixed sidecar in it is converted, or dropped when it cannot be.

A project root also renames its workspace state under `.niwa`, after
checking that every session is closed: the
`input-history` and `skills-state` files, any old
`permissions.el` file, artifact `meta` and version `index` files, schedules
and their runs,
the artifact and instruction lease records under `leases/`,
the diagnostics log, the shared-notes records, and the memory-review state
(passes, decision slots and write records). Memory-review expiry records name
those files and bind their own hash, so the pass rewrites each record, its
claim outcome and its completion receipt together. A pending journal capture
records its session's publication head and a source revision that hashes it;
nothing is published yet, so the pass respells the head and recomputes that
revision, and the session step respells the session's pin to match. It refuses
when both spellings of a file exist or a record is unreadable,
checking both before it writes anything, and does nothing for files already
renamed, so repeating a run is safe. Only the files it
names change: hooks, shared notes, artifact content and plugin Lisp keep `.el`.

With all Niwa processes for the project stopped, the same project command
moves `.niwa/instructions.eld` (or `.niwa/instructions.el`) to
`.niwa/state/instructions.eld`, rewriting it only for preset changes. It refuses to merge
multiple instruction stores: keep copies and reconcile them before retrying.
It also moves untracked `.niwa/plugins.eld` (or `.niwa/plugins.el`) to
`.niwa/state/plugins.eld` unchanged, refusing malformed or competing files.
Tracked `.niwa/plugins.eld` remains shared activation. If Git cannot determine
tracking, the command explains why it left the file in place. When local
activation exists, it removes the obsolete untracked merge baseline
`.niwa/state/plugins-legacy.eld`, never a symlink. Rename a tracked `.niwa/plugins.el` to
`.niwa/plugins.eld` in Git before migrating. Workspace files never grant
[plugin hook consent](skills.md).

For schedules that have fired but lack `:last-claimed-at`, it adds the overlap
index from the latest earlier claimed run or run with a session. It preserves
run files and refuses missing or invalid history before writing. The project
command also removes known retired permission modes from schedule policies,
preserving all other policy fields. Until migrated, Niwa refuses either old instruction
path. A workspace schedule with a missing overlap index is left untouched and
the others keep running, but one with an obsolete policy makes reading the
workspace's schedules fail, which pauses every schedule in that workspace until
the project is migrated.

Validation uses a private staging copy and checks metadata and publication
checksums. A v0.6.0 session is copied and renamed first, so the validation reads
the current layout. Each upgraded session's original stays in a hidden sibling
backup; project migration skips those backups. A successful install removes
that session's older backups, and the session sweep deletes backups older than
`niwa-session-migration-backup-max-age-days` (default 3) unless the sessions
directory holds a `.migration-lock`. The migrator refuses
PID locks, symlinks and special files. A `.migration-lock` serializes runs in the
same sessions directory (and in `.niwa` or the user directory for the other
passes); temporary staging parents are named `.migration-stage-*`.

**After an interruption**, a sessions lock blocks retry even if no session
directories are visible. The converter may have moved the original into a
backup but not yet installed the replacement.

1. Verify the converter has stopped and keep Niwa closed. Preserve a copy of
   the interrupted state, including hidden directories.
2. Compare the session list with your pre-migration backup. For a missing
   `SESSION-ID`, verify the file names and checksums of the original under
   `.niwa/sessions/.migration-backup-SESSION-ID-*/session/` against that backup.
   Copy the verified original back to `.niwa/sessions/SESSION-ID/`. Never
   overwrite a present session, guess among backups or install a leftover
   stage. If you cannot verify the original, stop and recover from a known
   good backup instead.
3. Only after verifying the restored files, remove the stale empty
   `.niwa/sessions/.migration-lock` directory. Rerun the project command and
   check the restored session is listed as `MIGRATED` or `CURRENT`. Repeat
   once more: the session should report `CURRENT` without further changes.

### Incompatible session inspection

Session discovery reuses control observations only within its current
enumeration. Failed probes and
contradictory controls still reject the entry; a later discovery probes again.
An activated successor can prune lease generations between the batch's listing
and record reads. If those observations yield no live record, discovery checks
whether the generation names changed and reads the replacement set once. A
nonempty replacement set that also yields no usable lease reports a discovery
error rather than silently claiming the session has no publication. Unchanged
records and manifest failures are not retried; lease, path and sidecar validation
still apply to the refreshed observation.

Only a sidecar whose format is exactly the current
`niwa-session-codec-format-version` and whose complete current shape
validates is resumable. The session chooser keeps surviving directories
with missing, unreadable, unsupported, or obsolete sidecars visible as
`Inspect` rows instead of silently omitting them. Each row reports the rejection
reason, age, whole-directory disk usage, and absolute path; all incompatible
directories are sized by one target-side program, and an independently failed
measurement is shown as `size unavailable`. Compatible-only listing APIs and
ordinary view redraws do not calculate disk usage. Restoring such a directory
directly signals an error; no minimal session is synthesized from its name.

Selecting `Inspect` branches before resume authority calculation. It never
deserializes or hydrates the sidecar, acquires a lock or lease, repairs or
migrates state, materializes a publication, or initializes a session, request,
composer, gptel mode, or Niwa view. It opens an unbacked, unmodified,
read-only bare Org buffer with saving, autosave, backups, and lockfiles disabled.
Persisted presets and `GPTEL_BOUNDS` are not restored.

For project and file-workspace sessions, inspection enumerates only the
canonical segment entries in the already validated immutable publication
manifest. It shows each sealed part in order before the tail, including their
property drawers, and verifies each recorded SHA-256 before display.
Mutable fixed portable caches are never fallback evidence. A
single authoritative segment opens directly; several prompt in chronological
order with the newest as default; zero authoritative segments fail closed.
A directory whose discovery itself fails -- contradictory control artifacts
or an unreadable publication -- is listed as `undiscoverable`: it remains
visible with its diagnostic but is never inspected, because no authoritative
transcript bytes can be resolved for it.

### Archived segment inspection

`niwa-view-segments.el` owns the ephemeral inspection buffer and switching
state; `niwa-session-artifacts.el` remains the sole owner of segment
descriptors and bytes. Source-backed expand/collapse state within either
projection remains owned by `niwa-view-disclosure.el`.

The session cockpit's Navigate submenu projects persisted segments in the
existing view: `[` shows the previous segment, `]` shows the next, and `g`
chooses one directly.
The picker lists the canonical range from segment 1 through the live segment,
including each segment's latest prompt preview and `readable`, `missing`, or
`unreadable` status. Adjacent navigation reports the exact broken path instead
of skipping it; the picker lets the user bypass that segment.
In a session that `/clear` divided, each row also names its chat, and `c`
(`M-x niwa-view-go-to-chat`) chooses a chat directly: an earlier chat opens
at its last segment, the current chat returns to the live segment. The live
view shows the earlier chats, newest first, on one line below its header;
`RET` or a click on it opens the chat picker. The line is header chrome, so
history begins after it.

Each archived projection renders exactly one segment and is read-only. It does
not merge earlier segments, modify the authoritative data buffer, or become a
resumable session state. The view remembers cursor, window, and fold state
ephemerally while moving among segments; the cursor and window start return to
the same rendered content by semantic render anchor, since a segment projected
again need not match its earlier length. The live composer draft remains
hidden and unchanged, and `[Latest]` returns to the live segment. Fresh resume
always starts at latest.

Finalizing an archive restores its transcript properties before inserting the
finalization timestamp, then stabilizes the saved absolute `GPTEL_BOUNDS` against
the updated drawer. This applies both to local segment files and portable
publication strings. Restoring the archive therefore preserves speaker roles
and ignored internal notes even though the metadata has moved the body.
The predecessor's prompt positions and completion cutoffs are refreshed against
that exact finalized text before the transition sidecar is prepared. Existing
continuation entries pointing into the predecessor are refreshed by fork-point
identity, including when later prompts share the segment. A missing indexed
completion fails preparation rather than silently removing completed evidence.
Project and file-workspace transitions publish the successor, frozen finalized
predecessor and matching sidecar together; instruction saving follows that
commit. An error or quit before commit restores the predecessor's original
bytes and index. After commit, or while a
portable publication remains pending, cleanup retains the new text/index pair.
Keyboard quit is deferred through publication bookkeeping and rollback.

Live work may continue while an archived segment is displayed. Status,
interaction, and request-progress chrome stays live, while streaming transcript
updates wait until the user returns to latest. Live-tip actions such as Send,
follow-up, Compact, Review, Verify, and slash commands are refused. Fork,
Rewind, and conversation-variant switching use the historical assistant
response at point. A successful Rewind returns to latest; cancellation and
no-op Rewind remain on the archived projection.

### Rewind

Rewind removes everything after a boundary, and each entry point places that
boundary on the side that matches what it names. `niwa-view-rewind-at-point`,
also available as `R` in the session cockpit, names the assistant response at
point: that turn is the last one **kept**. `niwa-rewind` picks one of the
user's own prompts across all segments and returns to just **before** it, so
the prompt and its answer are discarded and it can be asked again -- which is
the reason to select a prompt at all.

Coverage is complementary rather than duplicated: the point route reaches every
boundary that follows a response but cannot empty a session, since no response
precedes the first prompt, while the prompt picker reaches every boundary before
a prompt including the first, which is the empty state. Both routes show the
same impact, name the boundary and both sides of it, and require explicit
confirmation.

The Navigate submenu's `n`/`p` actions move through rendered displays for
inspection, while `C-n`/`C-p` move through user queries. These navigation actions change
neither transcript nor session state; Rewind remains a separate explicit
operation.

When discarded turns have captured file changes or workspace checkpoints, Emacs offers **Conversation
only**, **Conversation and file review**, or Cancel. The confirmation names the
boundary and turn counts. Conversation only does not read working files. The
owner browser action is always conversation-only. Both options leave working
files, unsaved visiting buffers, the composer draft, Git HEAD and the index
unchanged. Native histories use their recorded answer-boundary forks.

With file review, a successful Rewind opens or names a separate **Rewind
review** buffer. It distinguishes the committed conversation change from
prepared, unapplied file reversals and lists paths it couldn't prepare. Use
`RET` on a prepared file to compare the working buffer (A) with the non-visiting
proposal (B) in Ediff. Use `b` on a difference to copy it to A, then save A
with `C-x C-s` if you want to keep those edits. Opening
Rewind or its review does not modify A; if the file or its visiting buffer no
longer matches the reviewed source, opening that comparison refuses. Close the
review without saving A to leave the checkout as it was.

Review prepares only exact, operation-proven text updates to existing local
files. It starts at the newest discarded operation and stops at the first
postimage mismatch. A matching suffix can still be prepared, with the older
turns marked held. A live file matching the latest *preimage* does not let
Rewind step past that operation: a person may have deliberately saved that
version. Legacy snapshots, mixed or ambiguous paths, dirty buffers, links,
remote files, and creations, deletions and binary changes are not selected.
Separate, best-effort Git snapshots bookend supported local workspace turns,
not TRAMP or Plan/Note draft work. The unselected candidate section lists
saved differences they observed, including bash, eval and human saves, without
attributing the changes to any one actor. A candidate for the same
file leaves the checked tool edit in place or reports that it cannot separate
the changes. A candidate whose saved postimage no longer matches is held;
creations and deletions are listed but not reversible from this review. There
is no automatic file reversal. See
[ADR 0131](adr/0131-rewind-reverts-recorded-changes.md) for proof and coverage.

Rewind commits the conversation in place. Its candidate determines the
transcript cutoff, instruction pruning and staging prune. Project and
file-workspace sessions publish one replacement head under the owned lease;
a failure before commit leaves the old head authoritative. Rewind keeps the
session identity, name, directory and lineage, and creates no child. Existing
children and worktrees are kept; forks after the boundary become detached from
the Source's visible history.

Every settled model turn, including the first, owns a durable pre-turn
checkpoint. The review groups untracked bash, eval, agent-start and send-message effects
by tool and shows capture gaps separately. Gaps don't block conversation
Rewind. The superseded head stays published for conversation-only Redo.

Workspace-owned notes are not historical session state. Rewind keeps every
note's text, anchor and session link. It clears waiting prepared changes made by
discarded turns of that session, and a Rewind to before the first turn makes
that conversation's sent notes unsent (see
[note conversations](#note-conversations)). To reverse an applied Note using
its own recorded change, use the Note's Revert before rewinding away that turn.
In a workspace with an instruction store, the
store changes only after the commit point:

- Before its first irreversible step, Rewind records an intent in the store:
  session, turn count before, surviving turn count, and first discarded turn.
- After the commit point it applies those note changes to the fresh store
  record and to the notes in memory.
- A rollback drops the intent; the existing in-memory rollback restores the
  records, so nothing needs re-inserting.
- If the prune does not land, the session's committed turn count settles the
  intent at resume or at the next request admission in that session.
  Admission is refused until it does, including while the store is
  unreadable, so a new turn cannot reuse a discarded turn number. Equal to the
  surviving count, it prunes; equal to the count before, it drops the intent.
- Until the commit point Rewind holds back only its own workspace's store
  writes. Other workspaces keep writing, and changes in its own are written
  afterwards.

Another client re-reading the store in between still sees the discarded
note state. Actions that run in the session need its lease, whose acquisition
settles the intent first. Rewind does not roll back notes created by other
sessions or change their source files.

Only a committed Rewind emits `SessionStart(rewind)`; it does not emit
`SessionEnd`. Any context produced by that event belongs to the next accepted
prompt. Cancellation, rollback, and an empty impact emit no Rewind lifecycle
event. Selecting the first prompt in the picker discards that prompt and its
answer, which empties the session; selecting the latest response at point keeps
everything and reports an empty impact instead.

Current session settings survive. Tasks, Goal, retained agents and mailboxes,
pending Plan state and execution state are cleared because
they do not have a trustworthy per-turn journal. Session-owned `local/` is
deliberately not per-turn state and remains unchanged.

Rewind refuses while the session has live executions and points the user to
`/ps` and `/stop`; hiding a process behind older history would violate its
session ownership boundary.
It also requires aborting the current provider request, interrupting active
agent turns, and pausing an active Goal before changing the source conversation.

Rewind, `/clear` and Save As also refuse while either pending-input category is
nonempty, since a copied queue would be delivered from both sessions.
The user must resolve the entries in the Pending Inputs cockpit or explicitly
clear them with `C-c C-q` before a destructive transcript operation.

### Redo

`niwa-redo`, also available as `D` in the session cockpit beside
Rewind's `R`, restores a portable session's conversation to one of its
superseded published heads. Sessions without portable storage have no heads
to restore. Every committed head is immutable, so the state a
Rewind moved away from is still on disk as a complete, hash-verified
generation; redo is an exposure of that state rather than a new mechanism.

The picker lists turn states, not generations. A generation is written on every
committed save, so `niwa-session-rewind-published-heads` groups them by the
turn count and fork point their published sidecar records, offers the newest
generation of each state, drops the state the session is already in, and drops
heads captured mid-turn -- a head whose latest prompt is one turn ahead of its
turn count restores a half-arrived response, which is a recovery state rather
than a choice. Rows are labelled with segment, turn, and that turn's prompt
through `niwa-session-rewind--prompt-label`, the same label the Rewind
picker uses, so undo and redo read as one vocabulary over turns.

Restoring republishes the chosen generation as a **new** committed head under
the session's reserved lease: the artifacts are materialized into a temporary
staging root, the staged sidecar becomes the candidate logical state, and the
whole set is published exactly as a Rewind publishes its replacement. Because
the restore is an ordinary publication and not a rollback, the head it moves
away from stays published in turn, so redo composes in both directions instead
of consuming history. Where a session lives and what it talks to -- save path,
execution target, working directory -- stays live and is never adopted from the
snapshot.

Redo confirms the number of turns it will restore. It republishes the
transcript, sidecar state, retained agent transcripts and persisted tool
results. It also retains that head's `file-history` artifacts, but neither
reads nor restores checkout files or changes an open Rewind review. A saved
snapshot does not show which Ediff changes the user chose or saved. Redo does
not replay or reverse those choices, recover uncaptured effects, or recreate
note state cleared by Rewind.

Preparation reads the immutable head before reserving the lease. The reserved
operation rechecks the live head before committing the replacement. Declining
confirmation changes nothing. Redo refuses under the same stable-source
conditions as Rewind. A failed buffer install after commit reports a warning
and does not abandon the remaining refreshes.

### Fork

`f` in the session cockpit arms a Conversation Fork and `F` arms a Worktree
Fork from the settled assistant response at point. Both focus the existing
composer draft. The interaction row identifies the assistant turn and fork
type, and the turns after that response are dimmed; `[Cancel]` or `C-c C-k` disarms it without changing the draft. An empty
prompt, a local command, a failed syntax or mention preflight, or cancellation
creates no child.

The next preflight-valid model-bound submission publishes an ordinary child
session whose transcript ends at the selected response. Child then emits
`SessionStart(fork)` and owns skill expansion, `UserPromptSubmit`, and the
request. The draft transfers from Source at publication. A Child hook rejection
keeps it in the published child for revision without sending a request. The
Source transcript, sidecar, lock,
workflow state, and checkout remain live and unchanged. The child keeps the
Source working directory and restores no files, so Conversation Fork also
works outside Git. A sparse `fork-provenance` reminder regenerates the source
session, shared working directory, and current-file caveat from durable child
state; its complete injection record preserves the disclosure for both the
user and subsequent model requests until compaction retires it.

Worktree Fork requires Git, its worktree command, and a supported checkout on
the Source session's execution target. Dependency and repository preflight run
before a branch or directory is created. It creates a linked worktree at the
Source checkout's current `HEAD`, restores captured repository-local
files from the selected turn before the first prompt, and retargets valid
repository-local snapshot and mention paths to the child
checkout. An unavailable individual backup leaves that child file at `HEAD`
and does not block the fork; a one-shot restore report on the child's pending
reminder FIFO names every such file and every malformed copied path record
that was dropped. Invalid restoration
metadata, an unsafe target, or an unreadable required history store still
aborts. Uncaptured files retain their `HEAD` contents, uncommitted Source
changes are not copied, and captured external paths remain shared and
non-isolated. Sparse fork provenance records the worktree path, branch, base
commit, and uncaptured-file semantics; the one-shot report carries the
restored-file count and restoration exceptions. The FIFO is transient, so a
restart before the first child request can drop the report detail while the
durable provenance facts remain available for regeneration. Failure outside
Git never falls back to Conversation Fork.

When `niwa-worktree-setup-enabled` is on, the fork runs
`niwa-worktree-setup-command` in the new checkout before the child session
opens, as `/worktree create` does. A setup failure aborts the fork and creates
no child session. The new branch and directory are retained, and the error
names them with a cleanup command that removes both the worktree and the
branch.

An owner-link browser guest can also create a Conversation Fork from a settled
assistant response; see [browser collaboration](collaboration.md). It publishes
the child without a first prompt and opens a room for it.

`niwa-session-fork-create` owns admission, staging, publication, and cleanup
for both fork types. Worktree creation and restoration are conditional steps
inside that transaction, with failures retaining the created Git artifacts and
reporting their cleanup command.

The common fork projection copies current model, preset, effort,
skill, reminder, and hook configuration into independent
child-owned values. Prompt indexes, file snapshots, skill history, historical
agent transcripts, and accepted-plan evidence stop at the fork point. Tasks,
Goal, pending Plan/handoff state, addressable agents and mail, pending inputs,
requests, interactions, queues, executions, callbacks, logs, caches, and
one-shot prompt context start empty. Ordinary session-owned local content is
copied into independent child state rather than shared, but managed
`local/plans/` state is projected separately: the mutable current plan and
unrelated evidence are discarded, and only an accepted artifact that is valid
at the fork point is preserved.
A fork carries the Source's attached artifact ids, not artifact bytes: both
sessions work on the same store artifacts. **Duplicate** in the artifacts
cockpit or the browser's store list makes an independent copy.

Conversation and Worktree children receive independent session IDs and initially
use those IDs as display names. Each child's first new authored prompt generates
its own title; inherited history is not naming input. Their sidecars retain the
Source ID, cumulative fork turn, stable fork-point ID, and fork type. Worktree
branch and directory allocation continues to use the first unused Git/worktree
suffix, independently of session display names.

Once a Fork exists, `B` switches variants for the exact assistant response at
point. The shared assistant header also shows a text switch such as
`[⇆ Source · 2 variants]`, `[⇆ Conversation · 2 variants]`, or
`[⇆ Worktree · 2 variants]`.  It remains available when the turn is folded.
With one alternative, `RET` or `mouse-1` opens it directly through the normal
session restore path and positions its view at the same stable fork point.
With several alternatives, the same action opens a stable chooser ordered
Source first and then direct Forks oldest to newest. It marks the current
session without moving it and shows each session identity, working directory,
latest prompt, sharing status, and Worktree branch/recovery state. Switching
redraws only source-backed history; each owning view keeps its composer draft
and the sessions keep their working directories.

A fork-point group is a star discovered from persisted Source identity plus
stable fork-point identity; Source stores no child list. A Child cannot fork
its inherited response again and is directed back to Source, but a later Child
response can become the Source of a separate group. Deleted, expired, or
rewound-past variants disappear independently. If Source disappears or no
longer contains the exact stable point, surviving direct Children remain a
detached sibling group and Source is omitted. Reusing a descriptive turn number
cannot reconnect that group.

Arming `F` reserves that exact branch and directory. Forking from an existing
linked worktree creates a sibling under the workspace's `.worktrees/` directory
from that checkout's current `HEAD`. If a later staging or publication step
fails, the created branch and worktree remain intact and the error reports
their names plus an exact `git worktree remove`/`git branch -D` cleanup
command. The armed composer keeps the same reservation and draft;
retry reports the existing-artifact conflict instead of allocating another
suffix. Creation rejects symbolic links at the `.worktrees/` boundary and
revalidates resolved workspace containment immediately before Git mutation.

Renaming a materialized session preserves live execution ownership and every
artifact path. Existing working file and plan addresses and fork references
remain valid because rename changes neither the ID nor the directory.

### Agent transcripts

Retained-agent transcript files live under `agents/`. Rewind keeps every
file named after a surviving child's transcript, including its compaction
archives, which hold its earlier epochs and number the live one. The sidecar's
`:agent-transcripts` alist records presentation metadata for handles and
terminal transcript inspection: status, counts, timing, reason, and verdict.
Per-tool activity history is not persisted; it had no reader and made up a
third of a large session's sidecar, and loading a sidecar drops the retired
key. The separate `:agent-registry` is the addressability source of truth; it
persists canonical and parent paths, role and frozen configuration, activity,
unread mailbox, conversation location, and internal storage identity, plus
each retained agent's latest settled payload and terminal outcome when
present. Equal frozen configurations are one shared object, so the sidecar,
printed with `print-circle`, carries each agent type's configuration once and
references it from every other record; decoding copies each record's own. The `RESULT` mailbox remains a
bounded preview; history addresses use the retained transcript identity.

Before acquiring a lease or running session hooks, resume validates retained
identities, parent links and tool specs. One target-side batch verifies all
published transcript digests, including idle agents, without transferring
transcript contents. A failure prevents opening the session
rather than publishing an incomplete registry.
Resolve the reported problem, migrate the original session with the standalone
script, or restore from backup before retrying.

On normal resume, a persisted active turn has no surviving provider request.
Recovery settles it once as interrupted, releases its capacity slot, preserves
the retained identity, conversation, and unread mail, and queues a canonical
`RESULT` for its spawn parent. Read-only attach observes the on-disk state
without rewriting it.

Live transcript views render directly from the running agent buffer. They
do not restore or normalize saved `GPTEL_BOUNDS` while the agent is
streaming, because partial reasoning/tool/system blocks may not have their
closing marker yet. The session property normalizer treats such incomplete
structural blocks as unclassified text until a complete block is present.
When repairing persisted metadata, it only reclassifies tool-shaped org
blocks that already carry a tool `gptel` property or overlapping non-empty
`GPTEL_BOUNDS` tool id; pasted transcript text that happens to contain
`#+begin_tool` stays ordinary user/ignored text.

### Input history

The view input ring is persisted at
`<workspace-root>/.niwa/input-history.eld` when the session is
writable. Missing files are normal. Corrupt
files are warned about once, renamed aside, and replaced with an empty
in-memory ring. Accepting same-turn steering or a queued follow-up records its
text in this ring immediately, independently of the transient queue state.

### Generated state excludes

When niwa writes generated workspace state, it best-effort appends
exact entries to `.git/info/exclude` instead of ignoring the whole
`.niwa/` tree. In a linked worktree, Git resolves that file to the
repository's common exclude file. The generated entries are:

- `/.niwa/sessions/`
- `/.niwa/tool-results/`
- `/.niwa/input-history.eld`
- `/.niwa/leases/`
- `/.niwa/state/`

### Locking

Project and file-workspace sessions use the same portable `.lease/` generations
for concurrent-edit protection. They never create `.lock` files. PID-lock
sessions are unsupported.
There is no runtime PID-lock acquisition, release, cleanup, or transcript-reader
branch. Workspace-free sessions remain process-local and carry no durable authority.
Same-user, same-host proven dead or reused holders of `active` or `claiming`
leases are reclaimed immediately, including through
[lobby opens](collaboration.md#the-lobby).
Missing, malformed or foreign identity evidence is not proof of death.
Publishing leases wait for expiry and confirmation because a child writer may
still run. Forcing an unexpired live or foreign lease is unavailable; read-only
inspection and cooperative control transfer remain available.

Each generation records an opaque client id, renewal and expiry times, holder
identity, and a diagnostic buffer name. A record is authority
only while its timestamps are finite nonnegative numbers: these are file bytes
another machine wrote, and an infinite expiry would never expire while a NaN
fails every comparison it is put to, so either one is rejected rather than
compared.  A new owner exclusively creates the next generation in `claiming`,
then activates it only if the immediately preceding live generation is still
exactly the record it observed.  When the claimant already observed that
record's bytes as the newest generation, the fencing create, a `verify` of
those bytes, the activation, and the prune run as one program. A failed
`verify` stops the program before activation, and the candidate is aborted.
Otherwise the create reads the older records back, and activation follows as
a second program.  A generation appearing beside a live owner's
record without activating does not end that owner's lease, so its renewal
heartbeat keeps running until another client's claim is actually active.
Every complete acquire, renewal, and release transaction disables remote file
caching so an external client's generation is observed consistently.  Renew
and release can update only their own generation and verify that no newer head
won.  A successful claim prunes older generations
best-effort; aborted candidates are ignored and removed best-effort.

Each generation also carries `:publication-head`, initially nil and otherwise
a validated `.publications/.../manifest.eld` session-relative path.  A new
generation inherits its predecessor's head; renewal, status changes, and
release preserve it.  The publisher may replace it only through an exact-head
generation check, so a stale client can update only its older record and
cannot commit over a newer owner.  The current head can be read uncached before
a session object exists without acquiring or mutating the lease.

Each generation also carries the required boolean `:unsettled-mutation` latch.
Managed mutation on a project or file-workspace target sets it before child
launch. Renewal, publishing,
release, and takeover preserve it. Setting or clearing it claims the next
generation from the exact owned head, so it also fences older writers. Proven
settlement clears it only after no other armed mutating record remains; an
unprovable result keeps it set. A restored owner therefore blocks mutation
without reconstructing process records, and explicit acknowledgement must
durably clear the owned generation before transient blocking state is removed.

The target-side `.recovery/` marker is independent of lease liveness. Releasing
or losing a client lease never deletes it, and a successor refreshes it after
takeover before mutation admission. This preserves manual repair material
until the successor explicitly confirms destructive abandonment.

The persisted states are `claiming`, `active`, `publishing`, `released`, and
`aborted`. Unexpired claiming, active, and publishing records fence other
clients, except for proven dead-holder reclaim of claiming and active records.
Other interrupted records remain bounded by expiry, and takeover of another
client's expired record requires explicit confirmation. A non-owner
may inspect the last published state read-only.  Killing the owning data buffer
cancels its renewal timer and marks only that client's active or inactive
publishing generation released; it never interrupts live publication or
deletes a newer owner's generation.  Retry can normalize the same client's
still-live publishing generation back to active before reserving a new window.

### Auto-cleanup

Workspace journal expiry runs before session-cleanup eligibility checks, so
disabling session expiry or using a TRAMP workspace does not disable it.
`niwa-journal-max-age-days` independently defaults to 14 days of ordinary
recall from immutable entry creation (nil disables recall age filtering). Expired entries
are hidden from ordinary recall even when their bytes must remain. A cleanup
opportunity throttled to once an hour, offered by completed root turns and, on
local Linux workspaces with an open root session, by the idle maintenance timer,
plus idle work after decisions, retires eligible evidence through recoverable accepted
manifests, preserving unreviewed digests, pending captures, evidence pins and
unresolved proposal/write dependencies. A successful general no-action review
counts as processing. Processed notes retire once references end, regardless of
age. Resolved review/decision history has its own default 14-day window after the
latest terminal decision and expires as a complete dependency group. Bounded
coordination cleanup runs even when recall age filtering is disabled; capture
coverage survives. See [journal](memory-journal.md#journal-recall-and-retention) for the
retention and human inspection contract.

Pending journal capture pins under a session's `.journal-pins/` prevent that
session from expiring. Publication-generation collection also retains each
pinned head and every artifact file referenced by its manifest. Pins survive
independently of a live buffer; publication or explicit discard must release
them. An unreadable pin blocks generation collection, and even a malformed
pin keeps its session from expiring. Completed root-turn autosave creates
these pins before generation collection. Local portable root-turn settlement
prepares evidence in a child and retains admission until the editor validates the
unchanged source and publishes the pin; explicit checkpoints remain synchronous.

A session with unread published mailbox items cannot be expired or deleted.
An outstanding helper request also keeps its requester until the coordination
record confirms the outcome and, for a report, its delivery.
A helper that ends its assigned turn without reporting, or whose saved session
is gone or held by a provably dead process, settles the request as `lost` in
`M-x niwa-coordination-status`. It no longer blocks expiry or `/clear`. A saved
report still follows the normal delivery path, even if its helper is gone.
Expiry retains sessions whose published mailbox cannot be read. The Sessions
picker labels that hold and offers permanent deletion after warning that
unread mail may be lost. Other deletion blockers still apply.
Deletion checks the publication named by the lease it acquired, not an earlier
catalog scan. A committed report may therefore live only in its recipient's
mailbox until the recipient reads it.

A checkpoint that records consumption of a coordination request or report keeps
its receipt across rotation and reopen, so replay can finish an interrupted
delivery without showing the same mail twice. Final mailbox admission also
checks the request store, so a retry queued before acknowledgement cannot
redeliver after pruning. Saves and compaction drop receipts whose delivery is
acknowledged and whose request has settled. Rewind keeps only unresolved
receipts in the retained transcript, even if a fork inherited the receipts from
another session. At 64 unresolved receipts, Niwa warns once if another receipt
would exceed the limit. That checkpoint does not commit; pending consumption
stays in the ledger until a later save can prove enough acknowledgements.

A checkpoint containing all of an
unsealed predecessor's turns replaces that predecessor's pin only after its
own pin and ready marker are durable. Compaction success, `/clear`, a quiet
period of `niwa-journal-seal-idle-minutes` after the last completed root turn,
root-buffer close, and Emacs exit seal completed checkpoints. Turn completion,
idle sealing, successful root compaction, session close, session opening, and
the idle maintenance timer queue background processing; Emacs exit cancels
queued/active processing and timers and starts no inference. Accepted digest
outcomes recover on the next processing opportunity before replacement
inference. Completed root turns, session opening, and idle maintenance also
queue abandoned-checkpoint recovery before processing, so work sealed at exit is
processed when a session next opens. See [memory](memory-journal.md#digest-generation).
It repairs unready captures and seals frozen completed work under temporary source
authority, without resuming a conversation or retaining authority during inference.
Unreadable authority records, live portable leases, publishing
leases, unresolved mutation, and reserved transfers are left for normal session
recovery. Expired ordinary portable owners are fenced through generation election;
the committed session head is preserved. Recovery completes interrupted superseded
pin release only after checking the successor's retained turn coverage.

`niwa-session-max-age-days` (default 30) applies to user sessions, including
sessions whose sidecars are obsolete, unreadable, or missing an origin.
`niwa-session-auto-max-age-days` (default 7) applies to automatic sessions.
Set either option to `nil` to disable expiry for that group. The
`niwa` session chooser sweeps synchronously before listing. Opening a session
and ending a root turn offer the workspace a sweep that runs after the current
command, once its transport is idle and no input is pending, so a long-running
Emacs keeps expiring sessions. Exit cleanup scans every workspace registered
during an interactive Emacs invocation before releasing live-session locks. A
batch Emacs never sweeps at exit or from session activity: scripts and test
subprocesses register workspaces incidentally, typically their working
directory.
Cleanup uses `:updated-at` when available, otherwise the sidecar or session
directory modification time. If the published head changes between the scan
and the deletion claim, cleanup defers the session to the next sweep so an
older age limit cannot delete a promoted session. The `niwa-session-keep-recent-count`
(default 3) most-recently-updated sessions are exempt regardless of age:
the chooser sweeps before any lock is taken, so without this floor a
long absence would delete the very session the user came back to resume.
Cleanup skips sessions with journal pins. Each workspace is swept at most once
a day per Emacs invocation: ages count in days, so a more frequent sweep finds
nothing new, while the daily repeat keeps a long-running Emacs from retaining
sessions indefinitely. Expired session cleanup removes its `local/`
scratch directory with the rest of the session.

Project and file-workspace cleanup skips a
session open in this Emacs and otherwise deletes through
`niwa-session-durability-delete-abandoned`: the lease head must be absent in
an existing `.lease` directory,
released without a control-transfer reservation, or an expired active or
claiming record without unsettled mutation, and its last renewal must also be
older than the cap. Unreadable or unsupported lease generations remain protected:
a failed record read is not proof of absent authority. A missing `.lease`
directory is also unknown and protects cleanly closed pre-lease sessions until
migration. The control carrier's two
reserved scratch-name families are not lease records. Assessment and election
leave their bytes untouched and final deletion still proves the raw directory
listing; a scratch name is not proof that its producer stopped.
Unchanged saves keep the sidecar's `:updated-at`, so the
renewal is the later proof of use. Cleanup claims the next lease generation
without prompting. Both automatic cleanup and explicit discard serialize their
final deletion with all synchronous and asynchronous lease-election programs on
the physical sessions-parent directory's target-side lock. The locked program
verifies the exact owned bytes, newest generation, fresh target-clock deadline,
and absence of retained pins and recovery data before deleting the whole session.
Delayed claim activation must still prove its exact candidate exists, so it cannot
recreate a generation beneath a deleted session. A competing claim keeps the
session, and any kept session's cleanup claim is released. Locks cover only short
target programs, not prompts or journal processing. This coordinates cooperating
clients; it does not stop a surviving, previously admitted child writer.

Chooser cleanup still runs before incompatibility discovery. Consequently an
expired session may be deleted before it can appear as an `Inspect` row.
Inspection itself never archives, deletes, or modifies persisted session files.

This file-session retention pass does not run journal maintenance. Journal
retention uses its own scheduled lifecycle opportunities; neither the chooser
nor the exit retention pass drains it synchronously.

## System sleep

When `niwa-sleep-inhibit` is enabled (it is off by default),
`niwa-sleep.el` holds one operating-system sleep inhibitor while this
Emacs has work that sleep would interrupt. The work that counts is:

- a root or agent turn that is running or settling (`niwa-busy-p`),
  including one waiting on a question or Plan approval;
- a live managed command other than monitor, including a yielded bash command
  that outlives its turn (`niwa-execution-working-p`);
- a live monitor (`niwa-execution-monitoring-p`, reason `monitor watching`).
  Monitors last at most an hour and are re-armed explicitly, so this cannot
  leak; they stay excluded from `niwa-execution-working-p`;
- a pending session wake-up due within `niwa-sleep-wake-up-horizon` (default
  six hours, nil disables), reason `wake-up due HH:MM`. Workspace schedules
  never hold sleep, since cron work would keep the machine awake for good. A
  one-shot timer armed with the wake-ups tells the inhibitor when the earliest
  one comes into the horizon; nothing runs without wake-ups. A wake-up whose
  delivery keeps failing holds sleep for only ten minutes past its due time,
  and a failed reopen retry of a closed session never holds it;
- an open collaboration share or lobby within its idle allowance (see
  [collaboration](collaboration.md)).

Only sleep is blocked. Screen blanking, locking and idle detection are
unaffected. The inhibitor announces its reasons, such as
`request running, command running`, so `systemd-inhibit --list` shows why the
machine stays awake.

Work owners request an evaluation when work begins: request admission, a
change in the live execution set, and collaboration start and guest arrival.
These requests only matter while nothing is held. While any reason holds, a
30-second poll re-evaluates them, refreshes the announced reasons and releases
the inhibitor once none remains. Turn and execution teardown therefore need no
release path of their own, and a short command does not replace the inhibitor.
When the reasons change, niwa acquires a replacement before releasing the
old inhibitor. The poll stops once no reason remains. A reason source that
signals an error counts as no reason and warns once, so it cannot hold the
lock indefinitely.

The inhibitor is a child process (`systemd-inhibit ... cat` by default). Its
standard input is a pipe from Emacs, so the lock also goes away when Emacs
exits or is killed. If the inhibitor cannot start or exits unexpectedly, for
example when polkit refuses it, niwa warns once. It retries only after all
reasons have cleared and work begins again. Remote execution targets are not
inhibited: the local turn already keeps this machine awake, and the default
polkit policy does not let an SSH session block sleep. Toggling
`niwa-sleep-inhibit` through Customize applies at once: disabling it
releases a held inhibitor, and enabling it evaluates the current work. A plain
`setq` takes effect at the next evaluation. On platforms without systemd, set
`niwa-sleep-inhibit-command` to another command.

## Defcustoms

Defined in `niwa-session-persistence.el` unless another module is named:

- `niwa-sessions-directory` (in `niwa-session-artifacts.el`, default `.niwa/sessions/`)
- `niwa-session-max-age-days` (in `niwa-session-catalog.el`, default 30)
- `niwa-session-auto-max-age-days` (in `niwa-session-catalog.el`, default 7)
- `niwa-session-keep-recent-count` (in `niwa-session-catalog.el`, default 3)
- `niwa-session-migration-backup-max-age-days` (in `niwa-session-catalog.el`,
  default 3; nil keeps migration backups)
- `niwa-file-history-max-snapshot-bytes` (default 1 MiB)
- `niwa-session-lease-seconds` (in `niwa-session-durability.el`,
  default 90; renewal runs from a timer that cannot fire inside blocking
  target I/O, so the owner reclaims its own expired lease)
- `niwa-session-lease-renewal-seconds` (in
  `niwa-session-durability.el`, default 30)
- `niwa-session-follow-published` (in
  `niwa-session-control-transfer.el`, default t)
- `niwa-view-control-transfer-active-poll-seconds` (in
  `niwa-view-control-transfer.el`, default 2)
- `niwa-session-publication-lease-seconds` (in
  `niwa-session-durability.el`, default 3600)
- `niwa-view-input-history-size` (in `niwa-view-history.el`,
  default 500)
- `niwa-sleep-inhibit` (in `niwa-sleep.el`, default nil)
- `niwa-sleep-wake-up-horizon` (in `niwa-sleep.el`, default 21600 seconds)
- `niwa-sleep-inhibit-command` (in `niwa-sleep.el`, default
  `systemd-inhibit --what=sleep --who=niwa --why=%s --mode=block cat`)
