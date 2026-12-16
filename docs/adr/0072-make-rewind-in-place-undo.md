# Make Rewind in-place undo

Status: accepted

The default file policy is defined by
[ADR 0131: Rewind prepares recorded file reversals](0131-rewind-reverts-recorded-changes.md).
Neither Rewind nor Redo writes checkout files.

## Current decision

Rewind transactionally truncates the current session. Emacs can separately
prepare eligible recorded file reversals for review and manual saving.
It creates no child session or parallel checkout. Reusing the discarded turn
number does not reuse its [exchange identity](0073-identify-fork-points-stably.md).
Conversation Fork preserves an alternative conversation; Worktree Fork also
provides isolated file coexistence. [Sessions](../sessions.md#rewind) owns the
commands, impact display, restoration procedure, and recovery contract.

Every accepted model turn, including the first, has a pre-turn checkpoint.
Each session, including an isolated note conversation, owns its chronological
undo chain. Entry points choose a boundary appropriate to the object named:

- Rewind at an assistant response keeps that response's turn.
- The prompt picker returns to before the selected prompt, discarding its answer
  too; selecting the first prompt can empty the session.

One candidate state determines the surviving turn count, transcript cutoff
and note reconciliation. Confirmation names both sides of the boundary. The
optional file review reports its own prepared changes and known coverage gaps.
Failure before commit leaves the old conversation head authoritative; no
working file transaction needs rolling back. Rewind does not change Git HEAD
or the index.

Current session configuration and user-authored workspace notes
survive. Rewind clears live workflow ownership whose tasks, Goals, agents, and
handoffs have no reliable per-turn journal. Discarded turns lose their waiting
prepared changes; rewinding a note conversation to zero turns returns its sent
notes to unsent. Text, anchors and conversation links remain, reconciled through
the workspace store's durable Rewind intent
([ADR 0130](0130-keep-instructions-in-a-workspace-store.md)). Success starts a
`SessionStart(rewind)` context epoch without ending the live session; cancelled
or rolled-back operations start no epoch.

Project and file-workspace sessions expose Redo by republishing a selected
immutable head as a new head. Redo restores conversation artifacts, sidecar
state, retained agent transcripts and persisted tool results. It retains
captured bytes as session artifacts without restoring checkout files. Sessions
keep no instruction snapshots, so Redo settles the workspace store for the
restored turn count instead of loading historical notes
([ADR 0130](0130-keep-instructions-in-a-workspace-store.md)).

Redo preparation and confirmation read immutable bytes without reserving the
lease. The reserved transaction rechecks the current head and commits the
replacement. The picker groups heads by settled turn count and fork point,
offering the newest generation of each state and excluding the current state
and incomplete turns.

Publication collection is scheduled at every committed head, turn settlement,
and lease-acquiring restore.
It keeps the current head, journal capture pins, settled-turn representatives,
a recent-generation grace window, and
their exact referenced artifact files. A retained artifact does not keep its
original manifest or unrelated files alive. Marking validates one retained
manifest per slice; all obsolete heads are retired before payload deletion.
Deletions are batched into one target control program per slice.
Ordinary transcript readers have no read-pin protocol: an old non-boundary reader outside the grace
window can receive an absence or hash failure.

Resume and publication schedule collection in bounded idle slices. A scan must
cover all generations before deletion; a changed head adds immutable observations
and retained-file marking rather than restarting completed work. Local Linux
workers prepare cold observations in bounded batches; an oversized batch is
split without raising the exchange byte limit. Retention
criteria remain unchanged; deletion reserves ownership and is capped per batch.
Repeated saves within a turn reuse checkpoint versions and timestamps. Snapshot
names address raw contents, so equal before/after images across paths and turns
share stored bytes. Immutable published heads retain their own references,
preserving the previous durable state when a save fails.

## Rationale and consequences

Keeping the same conversation identity makes its turn boundary unambiguous.
The checkout may also contain work from the user or another session. A file
review keeps those edits out of the conversation transaction and leaves the
save decision in Emacs.

Rewind and Redo share user vocabulary, but use different evidence: Rewind derives
turn-exact boundaries from prompt/checkpoint history, while Redo selects stored
publication states that may no longer appear in that history. Both now commit
through the shared portable authority, but their selection remains distinct:
Rewind retains turn-exact boundaries while Redo excludes incomplete streamed
responses.

Immutable publication makes Redo possible without consuming the state it leaves.
Collection must follow artifact references rather than age alone because new
manifests can retain bytes in older generation directories.

## Decision history

All revisions below belong to ADR 0072.

- **Non-writing file review, 2026-12-10:** even a final pre-write check
  couldn't prevent overwriting a save racing the rename. ADR 0131 replaces
  Rewind's file writes with a non-visiting review and removes force. Redo no
  longer restores snapshots: its immutable heads cannot prove what a user
  accepted or saved independently of the conversation.

- **Shared portable authority, 2026-11-14:** file-workspace sessions moved from
  PID locks and directory-swap Rewind to the same lease and replacement-head
  transaction as project sessions. Their retained heads now support Redo too.
  This supersedes the earlier PID-store distinction without changing the
  turn boundaries or captured-file coverage.

- **Notes and checked reversal, 2026-11-12:** the earlier decision restored
  whole captured files and rejected selective directive undo for fear of losing
  intervening work. ADR 0131 replaces the default with conflict-checked reversal;
  snapshots capture no additional filesystem effects. ADR 0132 replaces shared
  directive execution turns, activity pruning and returned subdirectives with
  independent note sessions and post-commit note lifecycle reconciliation.
  Whole-file restoration remains explicit force, and Redo remains snapshot-based.

- **Publication-driven collection, 2026-10-19:** a 2.5-hour session retained
  2,850 generations, about 7.3 GB, with 2,819 published before its first root
  turn settled. Scheduling only on settlement/restore never started cleanup
  during that long turn. Every committed head now coalesces a cleanup job.
  Marking and sweeping use the same eight-step/50 ms idle budget as scanning
  rather than waiting one second per small step. Retention still preserves
  settled-turn Redo representatives and journal pins. Of the immutable payloads,
  224 MB were byte-identical to the preceding manifest's logical artifact;
  generation assembly now reuses those files after queued-write deduplication,
  including equal sidecars. Replacement snapshots do not reuse omitted entries.
  After collection, the real session still had about a hundred artifact-only
  directories referenced by its four retained heads. Separate directory-listing
  processes cost 0.53 seconds per collection job even without a backlog.
  Listing up to eight retained directories in one control program removes those
  redundant launches without caching mutable collection state.

- **Initial choice:** Rewind was in-place, discarded the selected turn, and
  offered no redo variant. This avoided misleading parallel conversations over
  one rewound checkout. The no-redo decision predated portable publications.
- **Portable Redo, 2026-08-26:** after a Rewind appeared to lose four turns, the
  previous immutable head still held a 530 KB transcript, three retained agent
  transcripts, snapshots, results, and sidecar: all 14 artifacts matched their
  SHA-256 values. This changed the storage constraint behind “no redo.” Redo
  republishes that state, including captured files, within the same coverage
  limits as Rewind.
- **Selection boundary, 2026-08-26:** a user selected response S1 T1 expecting to
  keep it and instead got an empty session. The original uniform “discard the
  selected turn” rule did not match what a response selection meant. Response
  selection now keeps the turn; prompt and directive-before selection discard
  it. Explicit confirmation discloses the boundary.
- **Turn labels and collection, 2026-08-26:** a four-turn session offered about
  100 generation rows in Redo. Grouping by settled turn state removed save-level
  duplication. One measured day held 101 generations and 67 MB, including 54 MB
  of superseded transcripts; reference-aware collection removed 88 generations
  and retained 13. Keeping referenced directories avoided copying unchanged
  artifacts on every publication merely to reach one directory per turn.
- **Complete collection, 2026-08-27:** the initial settlement-only collector
  deleted at most 32 generations, one remote control call per deletion. A
  two-day session generated four to five publications per minute during long
  turns and lost its final settlement on suspend; 421 of 465 generations
  (366 MB of 401 MB) were collectible but unreachable by another settlement.
  Batched deletion removed the reason for the cap, and collection on restore
  covers work whose last turn never settled. Retention criteria stayed intact.
- **Complete-scan cost:** reading 752 uncached generations took 17 seconds in
  one settlement versus 0.12 seconds with immutable generation facts cached.
  Collection still scans every sidecar: coarse target timestamps can put a
  referenced generation outside an arbitrary newest-N window. The original
  manual supplied no date for this measurement.

- **Startup latency, 2026-09-19:** the confirmed resume's cold scan read 279
  manifests and sidecars (346 MB) in 22.1 seconds. A warm cache does not help
  first resume, so synchronous restore collection was replaced by coalesced
  idle slices, cancelled on close or lease loss. Each slice checks ownership
  and publication stability before advancing. Eight-directory deletion batches
  bound cleanup work without imposing a total backlog cap. The same session
  contained 6,680 file-history entries for 51 files: repeated autosaves minted
  new logical backups for one turn. Checkpoint names now remain stable within
  that turn, and obsolete current-manifest names are removed during saving.

- **Snapshot duplication, 2026-09-21:** a current-writer replay alternating two
  128 KiB contents over 12 turns stored 24 files (3 MiB), despite correctly
  reusing versions on repeated saves within each turn. Names now use the full
  content digest, while the checkpoint index retains every turn, path, and
  version. This replaces path/version storage names without changing the reader's
  opaque-name interface or rewriting existing history. PID cleanup follows the
  sidecar commit so shared bytes and failed-save recovery stay valid.

- **Obsolete-name publication, 2026-09-21:** a complete private copy of the
  example archive took 97.2 seconds to close and save, issuing 6,470 control
  programs. Most renewed the lease for tombstones, despite those names causing
  no fixed writes. Skipping those renewals reduced this to 4.8 seconds and 20
  programs, retaining the final ownership proof and manifest commit. Portable
  snapshot writes also omit the unused fixed copy: Rewind and WorktreeFork
  already read immutable publications. Existing archived caches are untouched.
  The remaining profile exposed quadratic artifact deduplication and manifest
  overlay. Hash membership preserves last-write ordering without rescanning
  prior entries. On the same clone, deduplication fell from 2.47 seconds to
  3 ms, generation assembly from 1.25 seconds to 162 ms, and close/save to
  1.16 seconds. All retained checkpoints remain addressable.

- **Collector heap, 2026-09-21:** caching complete manifests for a 335-generation
  capture retained 1.37 million artifact entries and grew the live Lisp heap by
  459 MiB. Collection now caches only generation references, the sidecar locator,
  and transcript size, alongside the existing small sidecar facts. Heap growth
  fell to 5.5 MiB and a warm scan from 1.72 seconds to 45 ms; cold work fell from
  37.7 to 33.3 seconds. Full summary hashes and retention decisions matched.
  These are scan-work measurements, not continuous input stalls: production
  collection remains sliced. Caller-owned reference lists preserve journal pin
  release behavior without allowing destructive retention operations to corrupt
  the cache.

- **File-level collection, 2026-09-21:** whole-directory reference retention
  kept obsolete manifests and sidecars whenever one artifact in their generation
  was still needed. On a private copy of the complete example archive after
  restore, the same head-retention policy needed 11 of 336 heads and 6,794 files.
  Exact-file marking reduced publication storage from 1,139,941,005 to 404,652,906
  bytes; every retained file matched its pre-collection digest. The cold scan
  fell from 31.19 to 1.38 seconds. Collection took 23.92 seconds across 715
  explicitly advanced idle steps, the largest 172 ms; a single manifest read
  can still exceed the nominal slice budget. This replaces directory closure,
  without a manifest format change or rewriting historical artifacts. Retiring
  every obsolete head before sweeping payloads preserves discoverable history
  if deletion is interrupted, including references across generations. New
  journal pins or a changed head invalidate the plan before further deletion.

- **Cold scan isolation, 2026-09-22:** a 335-generation cold observation scan
  still required 17.6 seconds of total work and substantial temporary allocation.
  A read-only batch child took 17.7 seconds with 11 ms maximum editor timer delay.
  Local scans with more than sixteen uncached generations now prepare compact
  immutable observations in that child and warm the existing editor caches.
  Small/warm scans keep their idle slices. The child does not collect files;
  the parent still checks current head, pins and lease before every mutation.
