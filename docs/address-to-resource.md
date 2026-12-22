# Address-to-resource

Resource addresses are the model-facing way to name Niwa-owned content
through the existing filesystem-shaped tools. They are consumed by `read`,
`glob`, `grep`, and `apply-patch` only where the operation matrix below allows
it; they do not add another model tool or replace ordinary target-native paths.

## Vocabulary

**Resource locator** is the canonical identity of a selected resource. It is
shared by atomic mention bindings and resource resolution, and names neither
content nor permission.

**Resource address** is the context-qualified `scheme://` serialization of a
locator for a model tool argument. An address may be exact, stable only in its
own root session, or a dynamic discovery query. A resource address is not a
mention operation, a resource grant, a target-native path, or an MCP-native
resource URI.

## Supported families

`SID` is a stable workspace session ID. Use `sessions://current` for the
calling session and its resolved ID for handoffs. Read `niwa://` for the
catalog directory; search individual catalogs, not the directory itself.
glob on a collection matches entries, not the contents of individual links.
Support depends on kind, lifecycle, audience and [inspection grants](tools.md#inspection-grants).

| Address family | Canonical forms | read | glob | grep | apply-patch |
| --- | --- |:---:|:---:|:---:|:---:|
| Current workspace | `workspace://` | yes | no | no | no |
| Workspace working files | `workspace://work/`, `workspace://work/PATH` | yes | yes | yes | permitted files |
| Workspace worktrees | `workspace://worktrees/` | yes | no | list | no |
| Workspace notes | `workspace://notes/`, `workspace://notes/UUID` | yes | IDs | text | no |
| Workspace schedules | `workspace://schedules/`, `workspace://schedules/ID` | yes | IDs | rows | no |
| Workspace schedule runs | `workspace://schedules/ID/runs/`, `workspace://schedules/ID/runs/RUN-ID` | yes | IDs | rows | no |
| Delegated requests | `workspace://requests/`, `workspace://requests/ID` | participants | IDs | assignment and report | no |
| Workspace connections | `workspace://connections/`, `workspace://connections/NAME` | yes | names | metadata | no |
| Workspace Inbox | `workspace://inbox/` | yes | names | summaries | no |
| Inbox connection | `workspace://inbox/CONNECTION/` | yes | names | summaries | no |
| Inbox events | `workspace://inbox/CONNECTION/events/`, `workspace://inbox/CONNECTION/events/ID` | yes | IDs | stored text | no |
| Inbox event views | `workspace://inbox/CONNECTION/events/ID/VIEW` | on demand | no | no | no |
| Inbox threads | `workspace://inbox/CONNECTION/threads/`, `workspace://inbox/CONNECTION/threads/ID` | yes | IDs | stored text | no |
| Inbox thread views | `workspace://inbox/CONNECTION/threads/ID/VIEW` | on demand | no | no | no |
| Workspace Outbox | `workspace://outbox/`, `workspace://outbox/ID` | yes | IDs | visible text | no |
| Workspace conversation history | `workspace://history/` | yes | session IDs | authorized saved text | no |
| Workspace session roster | `sessions://` | yes | IDs | summaries | no |
| Session metadata and coordination status | `sessions://SID` | yes | no | no | no |
| Session working files | `sessions://SID/work/`, `sessions://SID/work/PATH` | yes | yes | yes | own permitted files |
| Session plans | `sessions://SID/plans/`, `sessions://SID/plans/PATH` | yes | yes | yes | own permitted plans |
| Session schedules | `sessions://SID/schedules/`, `sessions://SID/schedules/ID` | yes | IDs | rows | no |
| Tasks | `sessions://SID/tasks/`, `sessions://SID/tasks/ID` | yes | IDs | list, task | no |
| Goal | `sessions://SID/goal` | yes | no | no | no |
| Agent tree and results | `sessions://SID/agents/`, `sessions://SID/agents/root/PATH[#POINTER]` | results for owner only | tree paths | activity list | no |
| Live executions | `sessions://SID/executions/`, `sessions://SID/executions/ID` | yes | IDs | list | no |
| Session output | `sessions://SID/executions/output/`, `sessions://SID/executions/output/HANDLE` | yes | yes | text | no |
| Conversation history | `sessions://SID/history/` | yes | no | authorized root text | no |
| Agent conversations | `sessions://SID/history/root`, `sessions://SID/history/root/PATH` | yes | no | authorized text | no |
| Conversation turns | `sessions://SID/history/turns/`, `sessions://SID/history/turns/ID` | yes | IDs | authorized text | no |
| Conversation attachments | `sessions://SID/attachments/`, `sessions://SID/attachments/ID` | owning root | display names | metadata and delivered text | no |
| Workspace artifacts | `artifact://`, `artifact://ID[/PART]` | yes | IDs | text views | no |
| Authored artifact files | `artifact://ID/files[/PATH]` | yes | yes | text | permitted files |
| Artifact versions | `artifact://ID/versions/`, `artifact://ID/versions/N` | local only | local numbers only | local listing or saved content only | no |
| Artifact discussions | `artifact://ID/discussions/`, `artifact://ID/discussions/DISCUSSION-ID` | local only | local IDs only | local threads only | no |
| Artifact edit history | `artifact://ID/history` | yes | no | contributions | no |
| Artifact elements | `artifact://ID/elements/`, `artifact://ID/elements/ELEMENT-ID` | yes | IDs | text | no |
| Embedded images | `artifact://ID/images/`, `artifact://ID/images/KEY` | yes | keys | no | no |
| Rendered artifact preview | `artifact://ID/view.png` | whiteboards | no | no | no |
| Whiteboard element libraries | `artifact://ID/library/`, `artifact://ID/library/NAME` | yes | names | listing | no |
| Library preview sheets | `artifact://ID/library/sheet.png`, `artifact://ID/library/NAME/sheet.png` | yes | no | no | no |
| Library item previews | `artifact://ID/library/NAME/ITEM-ID/view.png` | yes | IDs in named library | no | no |
| Skills | `skill://`, `skill://NAME@SOURCE-KEY[/PATH]` | yes | names, package paths | catalog, selected package | no |
| Tools | `tools://`, `tools://ENCODED-NAME` | yes | names at root | summaries at root | no |
| Niwa documentation | `niwa://docs/`, `niwa://docs/PATH` | yes | yes | yes | no |
| Presets | `niwa://presets/`, `niwa://presets/NAME` | yes | names at root | catalog at root | no |
| Models | `niwa://models/`, `niwa://models/BACKEND/`, `niwa://models/BACKEND/MODEL` | yes | names in a collection | summaries | no |
| Subscription quotas | `niwa://quotas/`, `niwa://quotas/BACKEND` | on demand | no | no | no |
| MCP resources | `mcp://`, `mcp://ENCODED-SERVER`, `mcp://ENCODED-SERVER/ENCODED-URI` | yes | names | catalog | no |
| Installed Info manuals | `info://`, `info://MANUAL[/NODE]` | yes | manuals, nodes | selected node | no |
| Persistent memory | `memory://`, `memory://ROOT-KEY/`, `memory://ROOT-KEY/PATH` | yes | yes | yes | explicit permitted files |
| Workspace journal | `memory://journal/`, `memory://journal/FILE` | yes | yes | yes | no |

## Workspace discovery

Read `workspace://` for the caller's project root and execution target.
`workspace://worktrees/` shows Git's target-native paths, branches or detached
HEADs, revisions and visible live roots here. grep cites lines of this list.
Roster visibility alone does not establish checkout membership. A peer needs
a known target incarnation matching the caller's, and neither target may have
a pending replacement. Otherwise its cwd is recorded only and isolation is
unknown. Discovery does not probe or accept a replacement to resolve this.
Use ordinary paths for files. Neither reading nor following a link switches
checkouts or resumes a session.

Roots with ordinary read and effective `(:inspect inbox)` access can inspect
accepted connections and stored receipts. Workspace chat sees all; other roots see only threads they
own or subscribe to, their events and the associated connections. Follow
the returned links: IDs are opaque, encoded as one component and scoped to
their connection. Threadless events supply `event_ref`, not a thread link.
A complete, unpaged ordinary thread read can append applicable
[Inbox actions](tools.md#inbox) after the numbered lines. The hint names
live eval when that's the only route. It isn't search content or permission
to act. Limited inspections and event reads never include it.
glob matches immediate logical names or IDs; grep cites the same lines as
Read and rechecks visibility and content before returning results. Neither
search descends into linked records or contacts a provider. A running
connector can advertise a named view on a visible record. Only explicit
Read of that link requests fresh text; each page is a new observation.
Check revisions and diff omissions before combining pages. See
[Inbox lookup](workspace-providers.md#look-up-an-inbox-event-or-thread).

`workspace://requests/` lists the calling root's outgoing and incoming
assignments. `delegate` returns the same exact address to both roots. glob
matches request IDs; grep cites lines of the exact read, including the latest
report and any open question. The recipient cannot read the assignment text
before consuming its request mail. Inspection never wakes a session, marks
mail read or changes the launch selection. A parent or workspace coordinator
outside the pair gets no record, even from a known ID. This is not filesystem
isolation: existing file permissions can expose the raw route and open progress.

Collection grep searches the newest 20 visible requests; use an exact ID for
older work. Body lookup checks committed mail and the holder's last four
transcript segments, subject to the caller's Inbox scope. In a segment with
sealed parts it reads the live tail and only the part holding the mail, each up
to 2 MiB.
Missing, ambiguous, invalid or oversized evidence shows as unavailable and
grep labels the search partial. Before delivering matches, grep rechecks the
original participants and Inbox access. An unreadable or malformed request
store is not an empty listing. No extra body is retained after acknowledgement.

`workspace://outbox/` lists saved outgoing items. Use the returned links:
each recorded send or publication ID occupies one encoded component, not a
path through a provider or thread. glob matches the original IDs. grep cites
the same lines as exact read; neither search accepts file filters. Completion
offers the collection without scanning stores that also contain private text.

The creating session can inspect its destination, status and staged content,
including the recorded diff for a draft pull request. Workspace chat can also
see metadata for a confirmed reply once its chat receipt is published, not the
reply text. Thread subscriptions do not open drafts or grant staging rights.
Inspection never approves or delivers. `sending`, `publishing` and `unknown`
are not confirmation of failure: check the destination rather than retrying.
See [workspace providers](workspace-providers.md) for review and recovery.

`sessions://` shares the [workspace mail roster](agents.md) and applies the
caller's Inbox restrictions, including on exact reads. glob matches session
IDs. grep searches summary rows only and cites the first line of the matching
`sessions://SID`. Read that address for cwd, isolation, preset, model, effort
and a link to a visible fork parent. Live observations take precedence over
saved progress. A saved revision and timestamp describe a checkpoint, not
current activity on another host. An incomplete list cannot establish absence.

`sessions://current` resolves against the calling session, not the selected
window. Share the returned `sessions://SID` to identify a specific root;
`session:SID` is its separate mail target. Completion offers local visible
session addresses without consulting remote stores. These read-only resources
grant no access to another root's private files, conversation or controls.

Use `sessions://current/attachments/` to find delivered uploads and pasted
images. glob returns distinct links even for equal names. Follow the exact
link to read the metadata and bounded text, image or PDF, or to learn why
the content is unavailable. The first line links to the originating saved
exchange; that exchange links back. grep searches metadata and verified
text, not image pixels or PDF contents. Neither a copied exchange nor
access to its transcript grants access to the files. Emacs previews show
verified images with the exchange link. For PDFs, use Read on the address
to inspect the document or select pages.

Follow the session's progress links for [tasks](agents.md#task-status) and
the [Goal](goals.md). `current` also works in place of `SID` here. Model calls
require effective `(:inspect tasks)` or `(:inspect goal)` respectively, even on direct
guesses. A pending task search checks access again before returning matches.
A live target with unconfirmed identity relative to the caller, a different
identity or a pending replacement never falls back to its saved progress.

glob matches decimal task IDs. grep on the list searches one summary per task,
not descriptions. To select a status without matching the subject, anchor the
status field, e.g. `^sessions://[^ ]+  #\d+ \[in_progress\]` (`pending` and
`completed` also work). Follow a task link for the full record or grep there.
A complete, ordinary read of an open task in your own live session can suggest
`task-write` with its ID and just the changed fields. A session link selects
what to inspect, never where to write. Only `task-write`, `goal-create` and
`goal-update` perform the corresponding model edits under their own permissions.

### Schedules

A root that can call [schedule](tools.md#schedule) directly or through live
eval can inspect pending and expired wake-ups at `sessions://current/schedules/`.
Skill bridge restrictions can remove the eval route or prevent promotion,
but don't revoke an independent native offer. Inspection still requires an
ordinary reader. A bound job, including Watchdog,
belongs to `workspace://schedules/`, not to the session it wakes. Completion
offers these directories without opening the store. Read a job and follow its
`runs/` link for the newest runs first. The run ID is the scheduled time in
epoch seconds, not the firing time. Display times include the local offset.

glob matches IDs. grep searches the visible rows and cites line 1 of each
matching item. Omit file filters. A target or execution link opens only
visible session metadata. An unavailable link is not proof of deletion.
Inspection does not start sessions, acknowledge notices or change timers.

## Prompt availability

The optional Resources reminder gives starting points, not an inventory.
Before admission it is a general reference. Once admitted, callers without
ordinary Read do not get the broad roster; inspection-only offers describe
their narrower scope. The roster starts with `niwa://` and `info://`.
A matching session adds
`tools://` and `memory://`, plus `mcp://` when the local hub interface is
available. A session workspace adds `workspace://`, `sessions://` and
`artifact://`, even before the first save. The Inbox hint requires the
caller's Inbox grant. A direct journal hint requires known non-Inbox scope;
otherwise `memory://` lists permitted sources. The root's `sessions://` line
includes `sessions://current/attachments/`. When the session has an enabled
skill with a source file, the separate Skills reminder points to `skill://`.

For example, Read `sessions://current` for your private work and execution
links, or `workspace://` for saved history and permitted Inbox routes. A
known address works directly. A hint promises neither records nor access:
the same caller, record and operation checks apply to guessed links.

Unsupported scheme/operation pairs fail explicitly. Ordinary target-native
filesystem paths retain their existing operation behavior. A bare address is a
listing only where the family defines one; it is never an implicit attachment,
invocation, or mutation.

## Canonical addresses and locator classes

Only the `scheme://` prefixes above are internal addresses. An
unknown `scheme://` prefix, malformed known address, traversal, or containment
failure is a validation error and is not treated as a filesystem path. Other
strings containing a colon remain ordinary tool input.

Validation diagnostics identify the authored address and the actual reason;
results and diagnostics after preparation use the canonical address. Unsupported
operations are described as unsupported operations, rather than malformed
addresses. Missing explicit files remain failures; missing resource owners,
unknown selections, unreadable storage, and results that are not ready have
distinct messages. Discovery guidance names the appropriate resource listing.
Private storage paths stay out of model-visible errors, including helper
failures. Internal execution-contract failures are identified as internal errors.

For nonempty text, a read offset beyond the last available line remains an
error, with the observed line bounds and an executable last-page retry using
the visible address. Ordinary files and virtual text share this diagnostic;
the suggestion is capped at the requested/default page width and does not
expose backing paths. Bounds describe that read, not future file contents.
Empty text remains a successful empty result.

Long text lines retain their address and line number across Read character
pages. Each truncated line gives an exact `char_offset` continuation; positive
offsets select one line and count decoded characters. This works for physical
and virtual resources without exposing backing paths or raising output caps.
grep previews lead to the same source line; see the [file-tool limits](tools/files.md#text-ranges-and-search-limits).

Canonical serialization uses UTF-8 RFC 3986 percent encoding: leave only
unreserved bytes literal and use uppercase hexadecimal escapes. For
path-oriented families, split on literal `/` before decoding each component
once. Input may spell any component byte literally or escaped, with either hex
case, and may end with one slash; preparation normalizes it to the canonical
spelling. Reject malformed escapes, invalid UTF-8, empty interior components,
decoded separators, control characters, `.`, `..`, and absolute components. A display
name never replaces the authoritative identity.

The address forms have these identity rules:

- `workspace://work/` belongs to the current workspace. `sessions://SID/work/`
  and `sessions://SID/plans/` belong to one session. `current` selects the
  caller; discovery links use its resolved session ID.
- `sessions://SID/executions/output/` handles are session-relative names derived from existing
  persisted output; there is no artifact index or generated ID allocator.
- `skill://NAME@SOURCE-KEY` uses the full lowercase SHA-256 digest of the
  canonical skill source key. `NAME` labels the source; the digest is the
  authority. Origin labels are metadata, not address aliases.
- `sessions://SID/agents/root/PATH` and `sessions://current/history/root/PATH` name the canonical retained
  agent path without its leading slash. Caller-relative paths and opaque
  storage IDs are rejected. `sessions://current/history/root` names the owning session's main
  agent conversation; it is session-relative and does not make `sessions://SID/agents/root`
  a valid result address. Neither a result nor a transcript path accepts
  a trailing slash. Inside a result's JSON Pointer a final slash instead
  selects an empty key.
- `workspace://history/` is a dynamic collection. It has no descendants;
  follow a returned `sessions://SID/history/` link to narrow the search.
- `memory://` is a dynamic union/index query. A listed topic uses its
  root's key in `memory://ROOT-KEY/RELATIVE-PATH`. A configured `.niwa` or
  `.agents` root that is the only one of its kind uses the readable key
  `local-niwa`, `local-agents`, `global-niwa`, or `global-agents`; every
  other root, and any readable key claimed twice, uses the root's full
  lowercase SHA-256 digest. Both key forms resolve to the same root, and the
  digest remains the authority a readable key resolves to.
- `mcp://ENCODED-SERVER/ENCODED-URI` encodes the complete server name and
  native resource URI as separate components. Internal slashes, colons,
  fragments, percent signs, spaces, and Unicode are encoded.
- `niwa://docs/RELATIVE-PATH` names a packaged Markdown document under the
  installed `docs/` root. Directory addresses end in `/`. Percent-encode
  literal wildcard characters in names; pass patterns to glob, not in addresses.
- `niwa://models/BACKEND/MODEL` encodes two independent names. For example,
  `niwa://models/Lab%20A/family%2Fmini%3A8b` names `Lab A:family/mini:8b`.
- `info://MANUAL/NODE` identifies one node by its exact name in an installed
  local manual. Encode each name separately, including any `/` in the node
  name. Neither an arbitrary Info file path nor the whole-file `*` is a node.
- `workspace://notes/UUID` names a note by its lowercase UUID in the session's
  workspace, not by its display number or a source-file path. It is a
  workspace-relative locator; `workspace://notes/` is dynamic discovery. There
  are no workspace selectors, nested paths or numeric aliases.

Exact locators may be atomically bound and later resolve current content.
Session-relative locators are stable only within their owning root session.
Bare scheme listings and `memory://ROOT-KEY/` are dynamic discovery queries and
must not become bound target identity.

Agent JSON extraction uses the first literal `#` as a URI fragment. Decode the
fragment once as UTF-8 URI data, then apply RFC 6901 `~1` and `~0` token
decoding. No fragment returns the complete payload as ordinary text. An
explicitly empty fragment selects the complete parsed JSON value. The complete
selected agent payload must be one valid JSON value after surrounding
whitespace is ignored; fenced Markdown and heuristic selectors are not JSON.
Missing pointers are distinct from JSON `null`. Scalars render as readable
text and arrays or objects as deterministic JSON.

## Resource preparation and execution

The resolver has two stages. Preparation receives the authored operation,
resource operands, options, and session context. It validates and resolves
the address into an opaque attempt without reading resource content. The
handler consumes that attempt without reparsing the authored address and
returns the logical operation result.

Preparation happens after deterministic input repair, final validation,
`PreToolUse`, and validation of any hook rewrite, but before native mutation
checks, snapshots, helper execution, or the handler. A malformed known
address, unknown scheme, unsupported operation, traversal, or containment
failure stops at validation before native mutation checks or post-use hooks.
A valid but currently missing, disconnected, stale, or unreadable target
follows the ordinary tool-failure path.

The authored address is retained in errors, render headings, listings, search
results, truncation guidance, and persisted tool arguments. Backing paths,
helper roots, virtual loaders, and mutation mappings remain behind the opaque
attempt. One mixed ordinary/local `apply-patch` remains one atomic transaction.
An address never broadens roots or authorizes another tool.

## Family contracts

### Working files and plans

Use read, glob, grep and apply-patch separately on each collection. Read of
`workspace://work/` discovers shared files; `sessions://current/work/` lists
private files, excluding plans. `sessions://current/plans/` shows draft,
acceptance and execution status. Visible coordination peers may inspect plans,
not edit them or read private work. Editing a draft does not propose, accept
or launch it. Use `draft.md` for edits. Hash-bound managed snapshots and
accepted archives are immutable through apply-patch.

An unused collection is empty; discovery creates no storage. A missing owner
is an error. Collection links carry a trailing slash.
An explicit missing descendant, including an arbitrary directory descendant,
is an error rather than an empty discovery root.

Shared-directory read (root or descendant) generates a bounded listing with
canonical address, modification age, age-readiness reason and first Markdown
heading. Headings are not
model-generated. Incomplete inventory/reads are explicit; no maintained
index is written. Age-readiness uses the target clock and actual mtime: all notes
and attachments need 14 days by default, inclusive at the
boundary. It does not certify dependency/reference absence or authorize mutation:
capture/application safety checks remain pending. Directory discovery does not
mark all returned files used or refresh their modification age. glob/grep and
direct-file read retain their existing output and access contracts.

- `workspace://work/...` maps to `WORKSPACE-ROOT/.niwa/shared/`. All agents and
  sessions in that workspace see the same files. The directory is created only
  by a permitted write and has no prescribed children. Working notes, drafts,
  findings and handoffs default here: search before creating and update relevant
  existing files. Separate workspaces have separate shared areas. Worktree
  sessions created through niwa retain the parent workspace and share its
  files; a worktree opened as a separate workspace has its own shared area.
  Use `workspace://work/...` to address the workspace's files: a literal relative
  `.niwa/shared/...` path follows the session's working directory instead.
  There is no cross-project publication mechanism.
- Session descendants map to the session's lazily materialized `local/` directory.
  The parent and retained agents share this session scope. First write establishes
  durable session persistence. Save, resume and rename retain it; Fork copies it
  independently, Rewind leaves it unchanged, and session cleanup removes it.
  Ephemeral requests cannot create or mutate session-owned work files.

Shared files survive session rename, fork, rewind and deletion, because they
are workspace-owned. They are mutable, machine-local and temporary working
material (the directory is not tracked in Git), distinct from curated
`memory://` and immutable dated `memory://journal/` evidence. Neither scope participates
in source snapshots, touched-file tracking, diagnostics or source patch
capture. Shared writes use the real backing path for native write checks;
they receive no session scratch exception in read-only Plan.

Shared note contents are not automatically added to every conversation. Models
discover and read them with read, glob, and grep; an agent handing off work
provides the note's address to the receiving agent.

Shared Markdown notes (`.md`, case-insensitive) are ordinary authored files.
apply-patch neither adds nor validates note headers. One setting,
`niwa-working-note-max-age-days` (default 14, nil disables disposal), controls
modification-age readiness for every note and attachment.
See the [note-authoring contract](memory-notes.md#shared-working-note-lifecycle).

Memory consolidation reviews a finite daily cohort of age-ready shared notes,
extracts qualifying lasting knowledge and proposes deletion through ID-only
acknowledgements. Attachments expire without inference after fourteen days,
only when complete fresh reference, local-use and unsaved-buffer checks permit
permanent deletion. Unknown scope holds the original; no undo copy or system
trash is used. Reversing an extraction does not restore deleted notes.
Age-ready empty folders can be pruned,
but the shared root remains. These safety outcomes appear in capture/application
observations, not as current guarantees from an age-readiness listing.
See [Shared working-note lifecycle](memory-notes.md#shared-working-note-lifecycle).
`$clean-work [focus]` is an explicit cleanup through apply-patch; `$learn`
handles requested promotion.

The physical session directory remains named `local/` to describe its ownership.

The `local/plans/` subtree is shared by the parent and retained agents for
current and accepted plans. Working notes, findings, contracts and handoffs
default to `workspace://work/`. Address plans as `sessions://SID/plans/...`.
Accepted archives always use canonical `accepted-TIMESTAMP.md` names, so every
managed plan is addressable. `local/plans/` is also the one part of `local/`
that a Fork does not copy verbatim: the child keeps only the artifact already
accepted at the fork point, after its recorded hash is re-verified.

### Live executions and retained output

Read `sessions://current/executions/` for the calling root or agent's live
commands. glob matches execution IDs; grep searches the listing. Read the
returned `sessions://SID/executions/ID` for one command. Authorized peers in
the workspace see only root execution IDs and state, never commands, logs or
controls. Inspection does not consume output. With just `(:inspect executions)`,
a caller can read its own live listing, not logs or individual job links.
See [inspection grants](tools.md#inspection-grants).

`sessions://SID/executions/output/` lists the session's retained logs,
oversized results and saved PDFs, even without a live command. Read a handle
for ordinary text or media delivery. glob matches paths and grep searches
text. A yielded
execution may still append to its spool: each `read` observes a bounded
snapshot of bytes available when that read begins, while later pagination may
observe growth. A foreground execution that has not yielded is not listed.

Before the first result is persisted, bare read, glob, and grep return successful
empty discovery results. Discovery does not create session storage. An explicit
missing handle is a missing-target error, and a missing session is an owner error.

Oversized tool and execution notices emit followable `sessions://SID/executions/output/` addresses,
never absolute session-storage paths. No output address can rewrite,
truncate, or otherwise mutate the captured evidence.

Retired local execution logs may be stored as gzip without changing their
`sessions://SID/executions/output/logs/*.log` handles. Read pagination, explicit-file and
directory grep, and glob patterns such as `**/*.log` use the logical names and
uncompressed text. Private compression temporaries are never artifacts. The
physical `.log.gz` names are not artifact aliases; explicit read/grep/glob
addresses using that suffix are unavailable. The
same handles work when the session is accessed through TRAMP; the target needs
`python3` to consume compressed output. Ordinary portable artifacts retain
their publication checks: an unpublished fixed cache cannot become readable
merely because it has a gzip suffix.
For remote portable read, an execution's published or owner-staged source
still outranks fixed raw/gzip files and retains hash verification. Only
compressed execution evidence absent from the captured publication uses the
fixed retained-output view (for locally produced output accessed after
takeover). This is not a raw-cache fallback or a publication-repair path.

The resource executor borrows an asynchronous, disposable logical view from
the execution-storage owner, rather than teaching each tool gzip semantics.
Directory discovery uses placeholders for compressed contents; content search
inflates only for that operation, and ranged file read stops after its required
line prefix. Views have a 64 MiB per-file inflation bound and a 512 MiB total
bound, and are removed when the operation settles or is cancelled. Worker
failure or its two-minute deadline returns an error without changing retained
evidence. No persistent inflated cache is maintained.

### `skill://`

Skill addresses are read-only and resolve the exact discovered source named by
the source-key digest. Resolution verifies the current discovery entry and
does not fall back to a different same-named skill. Hot reload may change
content at that source without retargeting the address. Missing, disabled,
changed, or no-longer-discoverable sources fail as unavailable; package
descendants remain contained by the selected skill root.

Bare `skill://` lists each enabled session source once, including dormant and
user-only guidance. glob matches canonical names. grep searches catalog rows;
file matches link to packages, while content hits cite the catalog's read
lines. No operation on the catalog prepares or invokes a skill.

### Agent activity, results and history

Read `sessions://SID/agents/` for the live `/root` tree in canonical path
order, with roles, activity, delay, quiet seconds and target-native working
directories. Use glob `root/review/*` for descendants or grep `^/root/review(/| )`
for the entire subtree. grep matches activity, not payloads. Owner hits link
to retained results; other hits cite the activity list. A visible workspace
peer may inspect activity, not results or live transcripts. The resolver rechecks
visibility at use and before delivering pending searches. It never restores
a closed peer or waits, wakes, consumes a result or acknowledges mail.

Read `sessions://current/history/` to list the live root and available retained
agent conversations by concrete session ID and canonical path. Discovery
inspects availability metadata, not transcript bodies. grep on the collection
searches the root alone; select a child explicitly to search it.

An owner's exact result address returns the complete payload of its
latest settled turn. Completed, errored, and interrupted turns expose the same
visible final or partial payload used by the agent result contract. Active
agents expose no streaming text or previous result and return a successful,
explicit NOT READY status. It names their concrete history address when
conversation metadata is available, otherwise states that history is not yet
available. The status is separate from payload pagination: a valid offset,
limit, or JSON fragment cannot hide it or select stale content. Text-only read
validation still applies. Missing agents and idle records without a valid
settled result remain unavailable errors. JSON selection
is read-only and cannot alter the conversation, settled result, or `RESULT`
mailbox.

`sessions://current/history/root` combines committed predecessors with the
registered live root, including unsaved edits, even for a child caller. A
missing live root is not replaced with saved content. For a different SID,
only the committed root in the caller's workspace is eligible, subject to
the saved-history audience below. Discovery of another session does not
authorize its unsaved text or children. Retrieval never resumes a session.

`sessions://current/history/root/PATH` selects one retained transcript.
Both forms use the same filtered Markdown for paginated read and grep line
numbers. Hidden audit encoding, provider bookkeeping and storage scaffolding
are excluded; tool results stay concise. Delivered mail retains type, sender
and recipient, including outside turns. Inspection does not drain queues.
Across root continuations, only a verified inherited prefix is dropped.
If the recorded length and digest cannot be verified, the text is retained
with a warning. A historical citation instead requires its exact recorded
owner and evidence proof; neither a turn number nor this combined view
can replace it.

Read `sessions://current/history/turns/` for saved root exchange links and
short prompt previews. glob matches the opaque IDs. grep on this collection
searches the visible bodies, not just previews, and cites the lines of each
exact read. A turn covers its request through its recorded completion, even
across multiple rotations. There are no child turn paths or fragments.

Root grep links proved hits to the same exchanges, keeping root line numbers
in content mode. Standalone mail, unsaved changes and unverified evidence stay
on the root. A listing flags incomplete exchanges instead of guessing at
their boundaries. Fork metadata links to the originating turn only if the
caller can open the verified parent exchange. A rewind can invalidate that
address, but a replacement never inherits it.

Turn readers see bounded tool results. A **Full output** link comes from
the call's recorded execution data and is checked in the owner's session.
Missing, unverified or private destinations show a gap instead. A path in
transcript prose is not proof of an output binding.

Virtual-document searches (session history,
published journal entries and shared-item text views) run over authorized
client-local snapshots. A shared-item conversation can
retrieve relevant room decisions this way without including the entire room
in every request. A note conversation has its own session root; saved-history
search can retrieve other workspace conversations explicitly. The resource catalog advertises availability; the model
chooses a search or read when the task needs it. Addresses grant neither new
permissions nor cross-session access.

`workspace://history/` searches saved root conversations across the current workspace.
Inbox-triggered sessions can discover, read, and search only their own saved
history and saved sessions that share the Inbox restriction.
Read lists saved titles (up to 120 columns), save dates and session history
links. glob matches session IDs, not titles. grep searches the caller's
filtered saved evidence across archives, never unsaved edits or child
transcripts. It returns verified turn links where possible and root links for
other evidence such as standalone mail. Content results cite saved root lines;
the owner's current root can differ after live edits. Follow a turn link for
the saved exchange. Inspection never resumes a session.

Only the owning session sees recorded read, glob and grep calls and replies
for `sessions://SID/executions/output/` or any `artifact://` address, including
structured calls inside eval or ToolCall. History does not resolve these
addresses or infer their era. Authored text, ordinary bash evidence and
execution status remain visible under the usual history rules.

At execution, preparation runs in cooperative steps: discovery, pinned
batch reads, canonical bounds restoration and classification, then temporary
file preparation. Ordinary search helpers operate on those client-local files.
Continuations retain the requesting buffer and handler context; helpers search
the local projection without switching to the session's remote execution target.
Read also uses an asynchronous handler. Cancellation settles once with a
cancelled outcome; owner teardown suppresses delivery. Both release the iterator,
temporary files and any search helper. Individual filesystem operations and
classification steps still execute synchronously between yields.

Every operation observes current session authority. Portable discovery follows
only a committed, validated publication and verifies artifact bytes before
projection reuse. Before delivering a session history or attachment result,
Niwa rechecks the audience, published artifacts, exchange index, fork boundary
and private output bindings. Owner reads and searches that project a live root
segment also recheck its buffer, segment number and modification tick before
delivery. A sidecar-only update to the queue or agent state
does not invalidate the result. PID sidecars are also read in a fresh pinned batch and passed
through the native schema classification; previous summary fingerprints do not
stand in for those reads. Disposable projections share a 64 MiB payload budget
across workspace searches and all live roots. The workspace cache holds only
non-owner projections, keyed by source identity, publication head and freshly
read SHA-256. Current-root grep can retain one archived prefix in its owning
live root buffer only. It always rebuilds the live segment. Rotation, changed
archive digests, archived exchange metadata or fork boundaries invalidate the
prefix. Both caches skip projections with media references. Neither cache
substitutes for checking authority or verifying the published bytes on every
search.
Canonical filtering excludes hidden notes, reasoning and provider/bounds
metadata while preserving ordinary user examples and useful tool evidence.
Tool calls and results remain separate evidence items. The tool decoder accepts
separator whitespace before an Org tool header as well as bare Lisp metadata;
neither the separator nor the header is part of the call arguments or result.
Discovery omits unavailable or incompatible session records and reports their
count with the result. Failed verification of selected transcript bytes is an
error rather than a successful empty search.
Saved-history access does not repair corrupted stored bounds.

### `memory://`

`memory://` groups curated indexes by authorized source in configured order.
Read `memory://ROOT-KEY/` for one source. Both views qualify relative topic
links and point to `memory://ROOT-KEY/MEMORY.md` for the stored index with its
original links. This projection does not change automatic prompt inclusion.
`glob` and `grep` inspect existing curated roots, not the separate journal;
roots overlapping public or private journal storage are ineligible. Collision
precedence remains the existing local/global and `.niwa`/`.agents` policy,
while search results disclose root-bound addresses and source labels for
shadowed matches. Listed topics and disclosed search results use the readable
root key when the configured roots make it unambiguous, and the digest key
otherwise; the union query itself is never atomically bound.

An empty union returns plain text for read, glob, and grep, with zero search
results. No configured roots and configured roots without stored files are
reported separately. Resolver descriptors never become public result values.

Tasks started by an Inbox event and sessions derived from them see only the
owner-configured project memory in their prompts and `memory://` discovery and
reads. Eligible roots are configured relative to the workspace and must stay
inside it, including their indexes. The restriction persists when a task
resumes, delegates, or forks; Save As and Rewind also preserve it. An Inbox
follow-up does not change the origin of an owner-started task.
Journal discovery, exact journal access, apply-patch to `memory://`, memory
review, and saves through the memory cockpit are refused from an
Inbox-triggered task. Separate workspace consolidation can
still extract reusable findings.

This is a Niwa memory-surface restriction, not a filesystem sandbox. bash and
live eval can still read files available to their execution environment. Use
deployment isolation to keep personal or global data out of reach. Read-only
project memory can still inform a task's external replies.

Memory reads are fresh against the configured roots. apply-patch accepts only
explicit `memory://ROOT-KEY/RELATIVE-PATH` file descendants; neither the union nor
a root-only address is writable. Add, Update, Move and Delete use the same
transaction and conflict checks as ordinary patches. Native write checks inspect
the actual backing path for protected state. A prepared shared or memory write
fails if its owning root changes before execution. Authored addresses remain in
patch results.

### `memory://journal/`

`journal` is a reserved branch of the memory scheme, distinct from configured
curated-memory root keys. Its root spelling includes the final slash; descendants
name one public entry.

The workspace owns `.niwa/journal/` on its execution target. Root read lists
validated published records within the ordinary recall age limit, newest first; an exact filename reads the full
public Markdown with ordinary read pagination. Timestamp colons use canonical
`%3A` encoding in addresses. Private `.niwa/state/journal/`, nested names, traversal, malformed
records, and symlink escapes are excluded. apply-patch is unsupported.
Completed consolidation reviews are public records alongside digests; their
metadata names examined digest IDs, focus, reference checks, and proposal IDs.
Private proposal bodies and captured memory before-state are not public entries.
The default 14-day limit applies from immutable entry creation to exact reads,
search, discovery and completion, including prepared or cached access. Retention
for unfinished review, proposals or recovery does not extend ordinary recall.
Internal review/recovery and human inspection retain their storage access.
Accepted expiry markers also exclude entries immediately, including when
physical deletion is interrupted. Private capture coverage survives expiry
without exposing old digest text through this address family.

glob and grep use the ordinary options over freshly validated public document
snapshots. The existing managed search helper processes the transferred snapshot
locally, including for remote workspaces, and returns canonical journal addresses.
Snapshots are deleted on completion, failed admission, or helper teardown. No
private journal directory enters the helper's read scope. An explicit workspace
supports these operations without constructing a session.

The optional journal map observes published entries at most once every ten seconds;
local digest publication invalidates that observation. External additions and
removals become visible at the next eligible observation. Completion uses only
previously observed filenames, with no filesystem access. Both check age on
every use, so an observation does not extend the ordinary recall period. An initially cold
composer can still insert `memory://journal/`; the journal observation populates its
descendants. Authorized operations always validate current storage, independently
of the discovery observation and whether automatic capture is enabled.

### `workspace://notes/`

This family exposes marked-code notes, not shared working files. It supports
read, glob and grep only. The session's workspace is the sole owner, including
when a retained agent supplies the call; an explicit alternative workspace
cannot redirect it. A session without a workspace is unavailable.

Collection read returns note addresses with display numbers, authors and lifecycle
states. Each `workspace://notes/UUID` reads a Markdown document with its number and
address, complete text, tags, author, lifecycle state, source location and current
marked code. Recently closed notes remain discoverable and readable within the
existing closed-note retention policy, with their close reason. Expired or
unknown UUIDs fail with discovery guidance. Empty discovery succeeds without
creating storage, a session or a note.

glob matches UUIDs without reading source contents.
grep searches the same Markdown documents read returns, using the ordinary
search filters, bounds and canonical address projection. A content match's
line number addresses the note document, not the source file. Authorized
operations observe current note state; preparation does not capture note text
or source bytes.

Live sources include unsaved edits; unopened sources are re-anchored in private
buffers without visiting files or creating source overlays. Each unopened file
is read at most once per operation, and temporary buffers and search snapshots
are discarded on settlement. Unreadable code and missing or unresolved source
anchors are explicit unavailable annotations, never old anchor text represented
as current code. The note's own text and metadata remain readable. Sources
outside the workspace, inaccessible paths and checkout code from a private
draft session expose neither the path nor the code. Inspection does not install
notes, synchronize a competing write or prune the store. If local note edits
conflict with a changed store, synchronize before retrying.

Discovery advertises only the family and its capabilities, never note contents.
Completion offers its prefix without loading notes or observing their store;
read and glob discover individual UUID addresses. Reading never sends a note,
starts a conversation or imports conversation history. apply-patch is unsupported
for all sessions; note mutation belongs to dedicated note actions.

### `artifact://`

Read `artifact://` for workspace HTML, whiteboards and documents. The catalog
shows local IDs and remote aliases, sharing and session attachment, and which
items support collaborative editing. Sharing changes access, not identity.
Catalog status comes from local metadata; it never probes a link or grants
access. glob matches IDs. grep searches HTML metadata and expanded whiteboard
and document overviews. Search `artifact://ID/files` or a path below it for
authored text; neither catalog nor item grep follows an HTML files link.

Read `artifact://ID` for HTML metadata and a files link, or a whiteboard or
document overview with hashed lines. Read `elements/` for ordered hashes and
full record links, or grep it for text even in abbreviated entries. read
`images/` for embedded image addresses usable directly as `artifact-edit` image
sources. glob matches element IDs or image keys in the respective index.
Other structured parts include `view.png` and `history`. A board's
`artifact://ID/library/` selects libraries at its origin, not a global ID.
Use `library/sheet.png/` for the library named `sheet.png`, without the
final slash for the combined image.
See [shared editing](shared-editing.md) for view formats and actions.

For a local artifact, `artifact://ID/versions/` lists retained versions newest
first. glob matches numbers and grep searches the listing. Follow a number for
the saved primary file or decoded structured state, not the current artifact
or a copy of every asset. A writer link requires a visible session. The local
`artifact://ID/discussions/` listing gives status, target and message count;
glob matches discussion IDs and grep searches the threads. Follow a thread for
posted messages and any current quote. Neither collection is available through
an artifact link, even when a local item has the same name.

`artifact://ID/history` reads or searches retained whiteboard or document
contributions at the item's origin. Remote hits use the caller's alias. Actor
labels are not session links. Inspection never restores a version, replies,
resolves a thread or reverts a contribution.

Preparation and availability checks are synchronous. Local version indexes,
primary snapshots and HTML discussions come from the protected store.
The session's editing host answers structured views asynchronously: the
resolver returns a descriptor naming the components, and read, glob and grep fetch
the view through `niwa-tool-editing-view` before paging or searching it.
Text follows the ordinary virtual-text Read bounds. Oversized overview entries
explicitly point to their full-element address instead of hiding a truncated
suffix. Full elements are structurally formatted; long strings, discussion
messages and contribution lines use self-described ordered JSON string chunks
that reconstruct losslessly without changing hashes or stored content.
Images are written to a
private temporary copy and delivered through ordinary read media handling.
grep accepts text views only. Structured changes go through `artifact-edit`
with `artifact` set to the current item's `artifact://ID`, not a subview.

Read `artifact://ID/files` for authored HTML files and `artifact://ID/files/PATH`
for one file. glob matches relative names; grep returns Read line numbers.
Only exact eligible files can be patched. The ordinary local patch transaction
resolves them inside the artifact directory. A remote patch stays at its
[origin](tools/applypatch.md#remote-artifact-files). Plan permits neither.

A previous `artifact://` in transcript text does not identify a deliverable.
The standalone v0.9 to v0.10 migration binds proven output to session evidence.
It refuses actionable legacy remote cards before publication: an alias and a
size cannot prove which attachment received an edit. Prose and recorded calls
stay unchanged.

### `mcp://`

Read `mcp://` for configured servers and their last known availability. Follow
one server link for its advertised resources. Both catalogs use local hub
metadata: no connection probes, body reads or tool calls. glob matches the
logical names in that catalog, not descriptions or URIs. grep matches the
visible rows, including descriptions and native URIs. Its default results
are links; content and count refer to lines of the catalog read.

Only read accepts a complete resource link. It passes the decoded native URI
unchanged to the same configured-server read interface used by `@mcp`
expansion. For example, `mcp://a%2Fb/db%3A%252F` selects server `a/b` and
URI `db:%2F`. An address alone never attaches content. Callable MCP actions
belong in tool discovery, not the resource catalog.

MCP reads are fresh on every call and use the current connection. Unknown,
disconnected, or failed resources return no content and follow ordinary tool
failure handling. MCP addresses are read-only and create no filesystem grant,
cache, or server mutation route.

Read exposes MCP text content. A successful response without content is
distinguished from a response containing no usable text, and both notices name
the requested address. Failures also name that address and preserve the server
or provider reason.

### `info://`

Read `info://` for manual addresses and `info://elisp` for node addresses.
glob matches decoded names at either level, case-insensitively with `*`, `?`
and character sets. A slash inside a node name is not a directory boundary.
Discovery uses installed filenames, node tags or, in tagless manuals, headers.
It does not search the text of linked nodes. Completion offers installed names
and already known Info completions without opening manuals.

Read or grep `info://elisp/Lists` for the node text. A grep line number is
a read offset within that node. Both use an undisplayed temporary buffer;
only an explicit click opens a preview. Lookup rechecks the local installation
on each call. If a node disappears, Read the manual address for current names.
For a symbol's documentation or source use `emacs-describe` instead.

### `tools://`

Read `tools://` for this conversation's current callable tools. glob matches
logical names, including the category for wrapped tools. grep matches one
summary line per tool, including route, category and groups, not the argument
schema or manual. Line 1 of the exact contract is that same summary. Use the
returned address unchanged: `plugin/Find` becomes `tools://plugin%2FFind`.
Only the collection supports search. If the callable summaries change while
grep runs, it withholds the stale results. Reading a link in another conversation
resolves it against that recipient's current roster, not the sender's.

### `niwa://`

Read `niwa://` without a session to discover catalogs. Read `niwa://docs/`
to start at `niwa://docs/index.md`. Directory Read and completion list immediate
children, not a recursive inventory. Read uses the usual line limits and offsets.
Use glob with `**/*.md` for recursive discovery and grep for matching lines.
Pass the returned address and line number to read as `file_path` and `offset`.
Documentation search starts at `niwa://docs/` or a descendant, not the catalog directory.

Callers with `(:inspect quotas)` access also see `niwa://quotas/`. Only an
explicit read fetches fresh account-wide usage. Read `niwa://quotas/BACKEND`
for one configured backend (encode its name as one component, including `%2F`
for `/`), or `niwa://quotas/` for all supported backends in parallel. Each
read, including pagination, is a new observation. The timestamped result pairs
backend links with [quota readings or per-backend errors](tools.md), not model
readiness, launch permission, session costs or Goal usage. Completion and
transcript navigation never initiate retrieval.

Each operation observes the installed files at execution time. A prepared
directory cannot become a document or vice versa. The manuals under
`niwa://docs/tools/` describe packaged behavior, not the caller's live tool
contracts. Opening one does not install or run the tool.

grep on a documentation directory first selects filenames with the caller's
glob and type filters, then searches only contained Markdown files. A positive
caller glob cannot expand this family to non-Markdown content or counts. Both
selection and content search share the native cancellation and timeout budget.
Startup failures at either stage return one error with the authored address,
without exposing private helper scratch paths.

The documentation owner uses the same source-aware package directory as system
and tool prompts. When loading bytecode, an existing sibling `.el` file identifies
that directory through its real path; otherwise the loaded library's real
directory is used. This supports package managers such as Straight, which keep
regular compiled files beside source symlinks in a separate build tree, as well
as source-less installations. Resolving the package owner does not authorize
symlinked resource descendants: the usual documentation containment checks still
apply below `docs/`.

The documentation catalog exposes no package source files, generated source index, compression
layer, registry, or aliases beyond the relative documentation paths. It cannot
be used with apply-patch.

Read `niwa://models/` for registered backends, then a backend for its models.
Completion and glob list the same immediate entries. glob matches the decoded
name, not its percent encoding. grep searches the visible summaries in scope;
each hit links to line 1 of the exact model. File filters do not apply.
A removed entry is unavailable, not an invitation to select a fallback.
If the backend name contains a colon, no `BACKEND:MODEL` string can select
it unambiguously. Read reports the names separately instead.

The model summary reports declared efforts, context in tokens and input types,
not tier, workload or fallback budgets. Readiness is the last matching session
startup observation or account login outcome, with its UTC time, otherwise
unknown. A failed startup in one session says nothing about other sessions.
The caller's launch tools and delegated menu can narrow the choices; the
destination preset and launch checks still apply. Inspection never probes,
signs in, retries, fetches quota or grants launch permission.

Read `niwa://presets/` for new chat and workspace chat defaults. glob matches
decoded names; grep searches the catalog rows, not launch previews or preset
bodies. Follow `niwa://presets/NAME` for declarations, including the preset's
native tools and roles visible to this caller. A missing caller scope is
unknown, not an empty roster. Registration never grants a tool or launch.

The Emacs Preset report and host owner's browser Models panel share those
prospective choices. Changing defaults does not rewrite a running session.
Only declarative settings can be projected: even applying a gptel preset
with a collecting setter would run callbacks. Dynamic dependencies are
unknown. Provider availability and permissions are checked at launch.

Read the relevant **callable** contract to see what the action would use:

| Contract | Starting policy | What can change it |
| --- | --- | --- |
| `tools://agent-start` | Caller policy | Role workload, explicit tier and effort. Retained agents keep their setup. |
| `tools://delegate` | Destination preset and task or worker baseline | Destination workload and menu. An explicit model skips the baseline; explicit effort wins. Follow-ups keep the task's setup. |
| `tools://schedule` | New workspace jobs store the caller selection and default to the unattended preset | Explicit choices at creation, stored settings on change. Bound targets keep their setup. Session wakes follow the conversation unless eligible wakes agree on an override. |

## Mentions and addresses

Mentions remain user-facing operations, not alternate address syntax:

- `@file` and `@mcp` attach current content to a prompt;
- `$skill` invokes instructions; and
- `@agent` requests delegation.

Where they identify the same file, skill source, or MCP server/URI, mentions
and resource addresses share the canonical locator, target lookup, freshness,
and resource scope. Atomic bindings retain the exact locator as hidden
text properties through drafts, queues, retries, history, and persistence.
Binding preserves identity, not contents or approval. Model-visible addresses
are plain text serializations and never depend on Emacs text properties.

Resource addresses do not attach content, invoke a skill, delegate work, or
replace `@agent` semantics. Dynamic discovery queries remain unbound. Adding a
new binding kind requires an explicit schema and lifecycle branch; there is no
generic binding registry or migration.

## Completion and side effects

Composer completion offers scheme prefixes first, then bounded
scheme-specific descendants. Candidates may show kind, display name, origin,
and known availability, but insertion always writes plain canonical address
text. Completion does not read content, bind a mention, attach context, invoke
a skill, delegate an agent, make a network request, materialize a session, or
change durable state. MCP completion uses metadata already held by the current
connection and never starts or refreshes a connection.
Skill completion offers only exact `NAME@SOURCE-KEY` locators. `memory://`
offers a root's digest key only when it has no unique readable key; both
memory forms remain valid input.

Once a scheme prefix is present, completion uses metadata for the matching
path. It suggests recent live session roots and eligible progress paths, not
saved rosters or task contents. Request, Inbox and connection candidates use
locally observed routing metadata while its store revision still matches.
Missing suggestions do not rule out an explicit read.
Remote backing roots are not enumerated during completion; their
bare prefix remains usable until an explicit resource operation resolves it.

After `niwa-install`, Emacs Find File (`C-x C-f`) accepts addresses in any
buffer, with or without the suggested directory. Type the scheme including
`://` and press `TAB` to complete from the same metadata as the composer.
At `/`, or after a `//` that restarts the name there, the scheme roots are
completion candidates beside TRAMP methods and files.
Session, artifact, Info and MCP roots complete with a trailing slash, like
directories. Session, artifact and Info roots still open the root; MCP
addresses complete but must be inspected with Read.
The scheme is case-insensitive; the rest of the address keeps its case.
`workspace://` uses the invoking buffer's workspace. Outside a conversation
it offers `workspace://work/` and `workspace://worktrees/` without listing
live sessions. Session-relative addresses require the owning chat; a catalog
retains its originating buffer and caller restrictions.
The filename handler is active only in the Find File prompt, not while
saving, deleting or performing arbitrary file operations. `niwa-uninstall`
restores ordinary Find File behavior.

Find File and [transcript buttons](view.md) use the same read resolution
and containment checks. Rendering does not resolve addresses. Physical
files, including the calling session's plan drafts, open in normal visiting
buffers; drafts and working files are editable. Directories display resource listings,
not Dired. Recursive private work, plan and local output previews stop at
1,000 filesystem entries; use a narrower address or Read for larger trees.
Virtual results such as history, catalogs and published plans remain read-only
previews in the first mode their name selects that keeps the text, with `q`
to quit. Polymodes and modes that replace the text (special-mode views and
image, document, archive, hex and spreadsheet views) are skipped. Opening one again reuses
its buffer and only the newest load fills it. A peer's draft and accepted
plans are previews too. Saving an open draft to its plan file after it was
accepted or published, even by a resumed or other session, fails with the
same error as apply-patch; write-file elsewhere still works.
Find File previews `artifact://ID` without launching the browser. Image
views display inline on graphical displays with the corresponding image support.
A citation such as `:42`,
`:42-45` or `#L42` selects the first cited line. Encode literal colons as
`%3A` and literal hashes as `%23`. A missing resource never
starts a new file. MCP content and subscription quotas require explicit Read.

## Execution target and Plan mode

Private work, `sessions://SID/executions/output/`, retained results and live `sessions://current/history/root[/PATH]`
resources belong to the current session's execution target. Their addresses cannot cross
sessions or targets. Authorized peers on the same target can inspect plans
through `sessions://SID/plans/`. `workspace://history/` spans saved sessions in the current
workspace's storage, without changing execution target or selecting another
workspace. Validated projections are searched locally. Client-local skills and memory roots retain their origin;
their client pathname is not reinterpreted as a target-native workspace path.
MCP authority remains with the configured connection. No address changes the
session's target or turns a local path into cross-target authority.

Standalone/sticky Plan mode keeps session-only `apply-patch` available, including
calls from retained agents, so plans and other durable local artifacts can be
updated through the ordinary `apply-patch` path. Before materialization, the
pipeline denies any proposal with an ordinary, shared, memory, or bare endpoint:
mixed local/ordinary and ordinary-only proposals are denied tree-wide, and no
local directory or ordinary target is touched by those proposals. Private Plan
and Note drafts have separate workflows: ordinary native file operands stay in
the draft, and Note Apply reviews checkout changes separately. See [Private Plan
experiments](plan-mode.md#private-plan-experiments).

See [`tools.md`](tools.md#resource-addresses-in-filesystem-shaped-tools),
[`mentions.md`](mentions.md#atomic-binding-lifecycle),
[`agents.md`](agents.md#agent-resource-results), and
[`sessions.md`](sessions.md#session-owned-local-state) for subsystem
contracts. The closed resolver and capability boundary are recorded in
[`ADR 0104`](adr/0104-keep-resource-addresses-closed-and-capability-neutral.md).
