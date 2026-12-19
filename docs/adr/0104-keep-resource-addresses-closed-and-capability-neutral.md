# Keep resource addresses closed and capability-neutral

Status: accepted

## Current decision

Niwa exposes one closed resolver for `skill://`,
`memory://`, `mcp://`, `artifact://`,
`info://`, `tools://`, `workspace://`, `sessions://` and `niwa://`. An address
serializes a canonical locator; it grants no authority. Preparation validates
an opaque attempt and logical authority facts before permission. Authorized
execution consumes that attempt without reparsing or exposing private backing
paths. `read`, `glob`, `grep` and `apply-patch` retain operation-specific
capabilities. The [resource manual](../address-to-resource.md) owns address
syntax, supported operations, selectors, completion and failure behavior.

Emacs Find File and transcript clicks use the same read resolver. A filename
handler preserves `://` and completes addresses during the Find File prompt,
not as a general filesystem mapping. This lets Emacs visit real files without
giving save or delete commands a path to virtual or managed storage.

The [Resources reminder](../address-to-resource.md#prompt-availability) names
schemes, not records. Filter only on existing context and capability facts.
Do not enumerate catalogs, duplicate access rules or require a discovery read.

Freshness and persistence remain resource-specific. Session-owned working files
and workspace-owned `workspace://work/` files have distinct addresses and
lifetimes. Shared files survive cleanup of an individual session; separate
workspace roots remain isolated. Explicit memory-root descendants are writable
through the native patch transaction, while `memory://journal/` exposes only
validated, temporary, read-only evidence. Saved conversation search uses
`workspace://history/`. `sessions://SID/history/` lists conversations and searches
the root across continuations. `read` and `grep` on `root[/PATH]` share one
filtered projection. The owning session can inspect unsaved text; other
sessions can only retrieve authorized committed root evidence. A roster entry
or copied transcript does not grant the source's private delegation mail or
tool evidence. Save As can retain an earlier fork point, so only a verified
copy boundary bound to the new session identifies its own private rows.
Apply that audience before clipping an exchange or artifact range, not by
redacting matching prose. Curated memory and journal retention are independent.

Artifact inspection follows the registered origin, not a local namesake.
Only the local store offers `versions/` and `discussions/`. Whiteboard and
document `history` is also available over an artifact link. Search results
name the caller's alias without changing authored text or treating an origin's
actor label as a local session reference. A board's `view.png` and library
previews are read-only renderings, not authored files. `library/` is scoped
to the board so `library` remains a valid artifact ID. Catalog `grep` searches
HTML metadata and expanded structured overviews; authored HTML search requires
an explicit `files` address.

`sessions://SID/history/turns/ID` selects the committed root exchange by its
[session-scoped identity](0073-identify-fork-points-stably.md). Search and fork
metadata use that destination only for verified ranges. Standalone messages
and live-only hits still cite the root. Project permitted output links from
owned call metadata before stripping it, never by interpreting transcript prose.

`sessions://SID/attachments/ID` is private to the submitting root. Use an
opaque ID and the verified exchange, not a display name, message ordinal
or project path. A path can change after admission and an identical image
can already exist in another message. Check the actual dispatch and verify
the retained bytes again before recovery. This preserves existing cleanup
without archiving ordinary file mentions or creating a second media store.

`workspace://notes/` projects the session workspace's marked code through `read`,
`glob` and `grep`. UUID addresses retain identity while discovery and each document
show the display number used by `@note:N`. The family is read-only, includes
retained closed notes, and exposes no conversation history. Code is current
source content subject to ordinary `read` authority, not an unchecked copy of the
stored anchor. Unopened sources use operation-owned buffers, shared per file
within the operation, without visiting source or initializing conversations.
Discovery advertises capability without loading note contents or observing the
store. Note actions, not `apply-patch`, own mutation.

Workspace connection and Inbox resources share the stored lookup audience.
Search rechecks the caller and visible projection before delayed delivery.
Capabilities describe the connector, not the caller's authority. Only an
explicit `read` of a connector-declared view requests fresh content. A fetch
flag alone does not define a view. Niwa rechecks visibility and view
applicability before delivery.
Routing and reply decisions remain separate explicit operations. `inbox`
owns thread actions; `delegate` owns assignments and reports. They share the
exact `workspace://inbox/CONNECTION/threads/ID` link with `outbox` pull
requests. Event-backed replies and threadless Router starts use `connection`
and `event_ref` instead. Connector
manifests may narrow local actions and inputs, never widen caller authority.
`outbox` stages operations named and described by the connector, one per
supported effect. `workspace://outbox/` only shows
permitted records. Reading an uncertain outcome never retries delivery.

MCP discovery uses local hub metadata at two levels: configured servers,
then one connected server's advertised resources. `glob` matches names and
`grep` searches those catalog rows. Only an exact `read` or an `@mcp` attachment
requests a body, on the selected server's current connection.

Standalone and sticky Plan permit `apply-patch` only when every source and
destination is a non-bare session-owned working file or draft plan. This permits durable plans and private notes while preserving
the tree-wide workspace mutation boundary. Shared and memory writes cannot
borrow that exception. Note conversations use this same session Plan boundary.

Skill locators use exact full source digests, not origin or name aliases.
`niwa://` is always advertised for `read` discovery.
`niwa://docs/` exposes installed Markdown through `read`, `glob` and `grep` without
a session. `glob` and `grep` intersect the caller's file selection with installed
Markdown on the client, even for remote workspaces. This family exposes neither
source code nor a mutation interface. Its owner directory is resolved from an
existing source sibling of the loaded bytecode, or from the library itself when
no source sibling is available. Resource descendants retain their containment
checks; package-manager symlinks identify the owner, not exceptions for content.

`workspace://requests/` filters by requester or recipient root, not roster
visibility. Listing, exact inspection and search share this audience. The
[report contract](0140-report-delegate-work-as-structured-state.md) owns
delivery and retention; a link does not grant access or acknowledge mail.

`niwa://models/` lists configured backends and their registered models.
The catalog reports declared capabilities, scoped observations and caller
restrictions, never a provider probe or launch decision.

`niwa://presets/` projects registered configuration without applying it:
even a temporary application can run user code. New chat defaults belong
with presets; action-specific choices belong with callable contracts so a
registration cannot stand in for caller authority or a destination menu.

`niwa://quotas/` is a separate, caller-restricted catalog. Only `read` of the
collection or an exact backend starts fresh provider requests. A directory
listing of `niwa://`, completion and link rendering use no provider transport.

Search exclusions follow the logical resource family even after descendant
dispatch resolves a backing directory. Session output discovery omits
unpublished execution spools. Installed documents remain Markdown-only.
Retained tool output belongs under `sessions://SID/executions/output/`;
workspace roster visibility grants no access to another session's evidence.
Retired execution output may be gzip-backed behind the same logical `.log`
address. Authorized resource execution borrows an asynchronous, disposable
view from the spool-storage module. Discovery and search expose logical names
and never private temporary paths. This changes storage representation, not
resource permission or portable-publication authority. Published/staged remote
execution bytes outrank conflicting fixed raw/gzip evidence, and failed hash
verification cannot fall back to it. Compressed locally retained execution
evidence absent from the captured publication remains consumable after TRAMP
takeover; ordinary portable artifacts gain no fixed-cache fallback.
Bare `skill://` supports `read`, name `glob` and catalog `grep`. Only a selected
package exposes files.
Model-facing prepared skills disclose each contribution's exact source
address without changing raw preparation, hook inputs, or collapsed render
bodies. Source disclosure identifies content for inspection; it grants no
authority to read or invoke the skill.

Active retained-agent reads return a successful, explicit NOT READY status,
separate from settled payloads. Valid pagination and JSON fragments cannot hide
the status or expose a previous turn's result; text-only option validation still
applies. Missing agents and inconsistent idle records remain errors. Nonempty
text reads past EOF remain errors with observed line bounds and a concrete
last-page retry in the visible address domain. Ordinary files count those bounds
during the failed traversal, without a second scan; virtual text counts only on
the error path. Neither recovery silently clamps offsets or changes settlement,
publication, containment, permission, or mailbox semantics.

`read` character pages make long lines reachable without increasing output caps.
Every truncated line supplies an exact continuation using its visible address,
line number and decoded-character offset. `grep` keeps bounded previews and leads
to `read` for the tail. Physical and virtual text share the formatter; private
backing paths are neither necessary nor exposed for recovery.

## Rationale and alternatives

A closed dispatch keeps the trust boundary auditable and avoids a tool per
resource kind. A copied address cannot silently acquire permission or change
execution target. A public scheme registry, URL/path fallbacks and address-driven
grants would weaken that boundary. Generic caching would obscure the different
freshness and authority requirements, so disposable caches remain with the
owning resource.

Journal searches use validated document snapshots rather than raw traversal,
which could expose private or malformed records. Authorized operations validate
current storage; the journal map and completion may use a disposable,
ten-second workspace observation. That observation cannot authorize access or
decide retention.

Saved-history discovery, pinned reads, projection and search preparation yield
cooperatively after authorization. The native execution lifecycle owns the
search helper. Selected paths avoid whole-workspace discovery, and a bounded
projection cache reuses CPU work only after fresh authority and byte validation.
It creates no second durable transcript store.

Unused discovery roots return successful empty results without materialization.
Missing explicit descendants and unavailable owners remain errors. Diagnostics
retain the authored address and safe causes while distinguishing invalid syntax,
unsupported operations, missing selections, unavailable owners and unavailable
content. Shared and memory patch operations expose prepared paths only to
filesystem permission policy and reject root rebinding.

## Consequences

The model uses familiar file tools across resources but must still respect each
operation's supported families and each resource's scope. The resolver absorbs
backing-path mechanics; callers retain permission, review and cancellation
boundaries. Empty discovery does not create storage, and an address is never a
substitute for checking a settled operation's result.

## Decision history

- **Retire duplicate inspection routes (2026-12-16).** A handoff needs links
  to the same evidence, not a second set of listing calls. Session and
  workspace resources replace the inspection tools, including both agent
  rosters, the listing action of `Schedule` and status and thread discovery
  in `Delegate`. Thread actions moved to `Inbox`; `Outbox` replaces
  `StageReply` and `StagePullRequest` so new connectors can declare their
  operations without new tools. Discovery never performs those actions.

  Removing tool names alone stranded restricted callers. Standalone migration
  translates structured grants, not historical prose. A role that could only
  list its own live executions with `ListExecutions` can read that status at
  `sessions://current/executions/`, not files, output or controls. Task, Goal,
  Inbox and account quota access likewise require independent checks. The
  decision rests on offline functional checks, not a matched live comparison.

- **Review (2026-12-16).** Limiting returned candidates still scanned saved
  sessions and loaded coordination data on keystrokes. Use bounded live
  candidates and previously observed route IDs tied to local store revisions.
  Catalog search previously followed HTML files links across origins without
  a file selection. Keep that search explicit. A library called `sheet.png`
  collided with the combined preview; its listing keeps a trailing slash.
  Scalar Outbox limits fixed operation names in Niwa. Named input contracts
  now map to the two verified effects; stored sends can still recheck by effect.

- **Scheme discovery.** Asking completion for all metadata listed agents and
  artifacts just to build a prompt. Instead use common roots (A) except where
  a matching session, workspace or loaded MCP interface gives a cheap signal
  (C). A configured-server check would query the hub; a loaded but empty hub
  can therefore still give an empty catalog.

  Offline replay used the Implement Resources text from gptel and mock ACP,
  each without hub support and with one configured server. For A we added
  the MCP line back when absent; C used the delivered hints. Each script followed
  advertised routes for docs, private work, retained output, a responsible
  session's stored receipt and the server catalog when advertised. Neither
  missed a reachable target. A made two unavailable catalog reads across four
  cases; C made none. Both rejected guessed peer files, hidden receipts and
  patching a visible receipt. Lean and Bash kept their existing routes via
  Read and live Eval respectively. This tests reachability, not model choices:
  the full Read contract still names MCP independently of the reminder.

  Emacs 31.1 on Linux x86-64, source loaded, instrumented wall time. Each
  volume used that many saved one-segment conversations and receipts in one
  thread. TRAMP ran a local shell against the same stores, not a network.
  Times in milliseconds are medians of three warm renders or single tool
  samples. Grep splits at the start of the second snapshot.

  | Operation | Local 1 | Local 100 | TRAMP 1 | TRAMP 100 |
  |---|---:|---:|---:|---:|
  | Resources only | 0.071 | 0.069 | 0.397 | 0.383 |
  | Main prompt | 54.1 | 53.4 | 273.7 | 252.3 |
  | Saved history listing, first line | 156.0 | 943.1 | 270.1 | 4319.3 |
  | One transcript, lines 1–3 | 97.8 | 97.7 | 349.6 | 301.3 |
  | Same transcript, lines 10–12 | 96.6 | 98.1 | 291.5 | 375.4 |
  | Event listing, first line | 24.7 | 16.0 | 71.7 | 74.8 |
  | Event listing Grep, initial | 45.3 | 39.9 | 92.0 | 99.4 |
  | Event listing Grep, delivery recheck | 20.8 | 21.0 | 73.0 | 79.1 |

  Resources made no observed store, agent, artifact or TRAMP calls. The old
  roster listed both agents and artifacts once per sample. Main still read
  coordination five times per render (78 TRAMP command waits), without archive
  or Inbox reads. Neither prompt triggered connector or quota fetches.

  The first scaling limit was listing: one archive batch became four and
  TRAMP waits rose from 55 to 755. Both exact pages observed the archive
  twice and projected one segment before pagination (55 waits each). Event
  listing and **each** Grep phase reread the Inbox once and projected every
  receipt (25 waits, no connection lookup). Grep on the connection catalog
  also read settings and looked up one connection per phase (36 waits).
  Exact event Grep checked one connector view per phase (25 waits).

- **Saved workspace search.** `history://saved` exposed storage segments,
  which could repeat inherited text or name different evidence after rewind.
  Search now links directly to the owning session or verified exchange, without
  a workspace alias. Project for the actual caller; only non-owner text can
  enter the shared cache. The old index and results were generated on demand,
  not persisted link fields. Leave transcript prose intact. A recorded range
  still requires the original owner, published artifact and digest.

- **Exchange destinations.** A transcript line alone can move across compaction
  or rewind. A display ordinal was reused by a different answer in the rewind
  fixture. Search now resolves the original prompt through its completion by
  ID; edits to live evidence cannot make a saved citation claim the new text.

- **Workspace deliverables (2026-12-16).** `shared://` distinguished collaborative
  content but not all authored files. Once output moved to session addresses,
  `artifact://` could identify deliverables regardless of sharing. Old prose
  remains inert; standalone migration must refuse an actionable alias-only
  card rather than guessing its origin. The former library listing offered
  a `REF` placeholder. Generated links now encode the exact library and item
  separately so a preview opens through the attachment that listed it.

- **Session conversation links.** `history://root` was relative to the
  reader and omitted pre-compaction decisions. Returned links now identify
  the owner, and root retrieval joins archives without treating similar text
  as proof of a copied prefix. A saved citation may cover several turns or
  none: only its recorded evidence proof, never the joined view, identifies it.

- Working addresses formerly used `work://` for both session and workspace
  files. Separate collections now identify the owner before access; this
  changes links, not storage or permissions.

- **Session output replaces `artifact://` (2026-12-16).** A session's log
  and a workspace deliverable can have identical names but opposite results.
  Move output producers and verified references to session addresses. Bind
  trusted execution facts offline; never reinterpret an old address at runtime
  or rewrite authored text.

- **Exact skill links replace origin aliases.** Two addresses per source
  duplicated discovery rows and a readable alias could retarget after refresh.
  The former Read-only root now supports metadata search so finding guidance
  by purpose does not require opening every package.

All revisions below refine ADR 0104's closed resolver decision.

- **Progress (2026-12-16).** `TaskList` and `GetGoal` alone cannot distinguish
  a peer's state from the caller's in a handoff. Bind task and Goal links to
  the owning session, not a local task number or a focused window. Preserve
  the caller's inspection permissions independently of roster visibility and
  withhold pending matches if the source or audience changes. Saved records
  already contain structured progress, not progress URLs; no migration is needed.

- **Schedule inspection (2026-12-16).** Project [existing schedules](0135-wake-sessions-through-schedules.md)
  under their owner, not their execution target. Resolve run links from the
  stored job ID and scheduled time. Those identities already persist, so
  no stored address or format changes. A roster entry grants neither the
  right to inspect another root's wake-ups nor a new way to schedule work.

- **Retained results (2026-12-16).** The former `agent://root/PATH` was
  caller-relative: a handoff could identify a different worker at the same
  path. Emit `sessions://SID/agents/root/PATH` and require that owner at use.
  Peer activity is a separate observation, not a result or transcript grant.
  The durable registry already stores paths and payloads under the owning
  session, not resource URLs. Rebuild links there; do not rewrite historical
  prose or tool arguments or resolve old aliases at runtime.

- **Note ownership (2026-12-16).** Replace `notes://UUID.md` with
  `workspace://notes/UUID`. Notes belong to the workspace and are not files.
  Records and bound mentions already carry UUIDs. Derive links from those
  identities, not display numbers or historical text. Inspect a read-only
  snapshot because ordinary store observation can install overlays or write.

- **Thread identity (2026-12-17).** Reassembling a connection and opaque ID
  risks crossing connections or decoding an escape twice. Carry the stored
  thread link from mail and inspection through actions as `thread`. This
  changes neither the connector protocol nor the binding and approval checks.

- **Inbox actions (2026-12-16).** Subscribing to context does not require
  delegation authority. Separate thread actions from assignments, keep
  inspection available, and append caller-specific hints only after stored
  thread lines so search citations remain valid. Recheck the binding generation
  on hand-back: task identity alone survives a release and rebind. The stored
  epoch already supplies this generation; no saved format changes.

- **Stored Inbox discovery (2026-12-16).** Owner configuration and live
  connector fetches expose more than a receipt search needs. Project accepted
  source identifiers and stored facts instead. Existing bindings store
  connection, event and thread IDs, not resource addresses; no persisted
  locator changes meaning.

- **Connector views (2026-12-16).** Fetch flags alone cannot say which
  receipts have bodies or which threads support verified reviews. Instead
  of teaching the resolver forge IDs or requiring InboxLookup arguments,
  derive links from the running connector's declarations and stored facts.
  No new IDs, grants or fetched bodies enter the Inbox store.

- **Private assignments (2026-12-16).** Workspace discovery alone could not
  distinguish a coordinator from a participant. Address the existing request
  ID directly, not the task (which can receive follow-ups). Router and mail
  records already use that ID, so no stored address needs rewriting.

- **Outbox inspection (2026-12-16).** A send can change status without
  changing identity or audience. Keep the existing send and publication IDs
  as flat workspace locators. Receipt mail and publication updates already
  bind those IDs, so no stored references need rewriting. Project the
  caller's permitted fields before search: a published chat receipt is not
  the creator's document. Neither view runs delivery or recovery. Keep
  staging in one `Outbox` tool, not in resource writes or per-forge tools:
  the connector limits the operations, not the address grammar. Recorded
  calls and nested results may contain the draft, not just receipt metadata,
  so their history remains private to the original caller.

- **Workspace handoffs (2026-12-16).** Window focus cannot identify the
  requesting agent's root. Resolve `sessions://current` from the caller and
  return a concrete workspace-relative SID. Git and the [mail roster](0038-list-the-addressable-agent-roster.md)
  supply read-only observations, not a second registry or a path into another
  session's files. Existing mail targets remain unchanged; no stored locator
  changes meaning.

- **Installed Info navigation (2026-12-16).** `info://` identifies local
  manuals and exact nodes, not arbitrary paths opened by the Info reader.
  Name discovery stays separate from content search: Grep operates only on
  one selected node, using the same undisplayed text as Read. This preserves
  the user's editor position and leaves semantic symbol inspection separate.
  This replaces `EmacsManual` without changing existing stored locators.

- **Passive model inspection (2026-12-16).** Launch resolution may check
  credentials or accept an undiscovered model. Instead, catalog operations
  use the live registry and timestamped startup or login observations.
  Backend and model names are separate opaque components, not file paths.
  A session failure cannot label a provider globally unavailable.

- **Explicit subscription quotas (2026-12-16).** Account usage requires network
  or adapter activity, unlike installed documentation. Reuse the authority,
  cancellable retrieval and plain quota projection of `SubscriptionUsage`
  rather than probing on discovery or exposing `/usage` display data. The
  new locators introduce no stored binding or format change.

- **MCP catalog search (2026-12-16).** Previously MCP supported only Read.
  Searching the visible metadata rather than linked bodies avoids querying
  every server or treating resource discovery as permission to invoke tools.
  Server and native URI identity are unchanged; there is no stored link to
  migrate.

- **Source-qualified memory (2026-12-16).** The former `memory://root`
  query reused prompt text, so duplicate relative topic links could lose
  their source. `memory://` now groups source indexes in precedence order
  and qualifies links without rewriting stored `MEMORY.md` files. Exact
  root keys and journal addresses keep their meaning. The old union was
  dynamic, not a persisted binding; historical tool arguments and prose
  remain evidence, not aliases. Separate journal discovery keeps recall
  and audience checks out of raw curated searches.

- **Sessionless catalog navigation (2026-12-16).** The original bare Read
  recursively listed every installed document. Moving documentation under
  `niwa://docs/` leaves room for separate catalogs without loading them or
  implying that a packaged manual describes a live tool. Directory Read and
  completion now expose immediate entries; Glob retains recursive discovery.
  Current prompts and manual links move together. Historical tool arguments
  and prose record the old spelling, not a stored document binding to rewrite.

- **Ordinary note sessions (2026-11-12).** ADR 0132 replaces directive Planning
  and its blanket patch refusal with ordinary session Plan mode. The resource
  resolver needs no directive-specific capability branch; the session-owned
  working-file exception remains bounded by resource ownership.

- **Workspace note reads (2026-11-12).** The notes redesign lets the model
  inspect what the user marked without automatic prompt inclusion. Neither
  working files nor conversation history identify workspace instruction records.
  A closed, read-only `notes://` branch of the existing resolver provides list,
  read and search without a new tool, cross-workspace selector or mutation
  capability. Display-number mapping makes UUID identities usable from chats;
  source permission checks preserve the existing code-access boundary.

- **Long-line recovery (2026-10-24).** An escaped ERT backtrace occupied one
  7,849-character artifact line. Both Read and Grep discarded its decisive tail,
  so repeating either tool could never reach it. A single Read character offset
  and exact per-line retries replace that dead end without a new tool, resource
  syntax, shell escape hatch, or larger output budget.

- **Local snapshot authority (2026-10-24).** Clearing the ambient session to
  select a local search helper also replaced session policy with global policy
  during initial preparation. The asynchronous authority recheck recovered the
  caller's session and correctly refused the inconsistent snapshots. Virtual
  document dispatch now selects the local helper target separately, without
  clearing the caller's policy context. Execution preparation captures the
  policy-session identity independently of the execution target and rereads its
  live mode, confinement preference, rules and grants for authority snapshots.
  This also preserves session-required confinement when the global preference
  is off; neither fix relaxes the authority-change guard.

- **Logical execution storage (2026-10).** Retained output dominated the
  non-publication disk footprint and compressed well, but a filename fallback
  alone changed directory search semantics. One operation-owned logical-view
  seam now serves Read, Grep and Glob, including TRAMP consumers, while their
  existing address projection and containment checks remain authoritative.
  Native remote helper paths are qualified to their target before containment
  checks, not trusted or exposed as a substitute for logical addresses.

- **Local discovery and recovery.** Published session evidence showed descendant
  artifact Glob advertising private execution-spool addresses that Read and
  Grep correctly refused, outdated Grep guidance, bare-skill search retries,
  active-agent reads treated as failures, and EOF guesses without line bounds.
  Logical-family filtering and producer-side source/status/range disclosure
  replace those blind retries. No new tail operation, catalog-wide skill search,
  alias fallback, or permission grant is needed.
- **Mandatory documentation filtering.** A positive caller glob and a positive
  Markdown glob form a union in ripgrep, exposing non-Markdown content and counts
  despite a safe file-list projection. The same union returned unrelated manuals
  for Glob `*.never-here`. Glob now filters the caller's matches to Markdown
  before pagination. Directory Grep selects filenames using caller filters,
  admits only contained Markdown files, and searches that set within one
  cancellation and timeout budget. Ordinary-path search is unchanged.
- **Package search location.** Inheriting the workspace execution target sent
  client installation paths to a remote helper. Package search now selects a
  client-local working directory without dropping the session and origin that
  own diagnostics and teardown.
- **Resource search pagination.** Single-root searches applied line limits before
  projecting ripgrep's NUL-delimited filenames, so a two-entry page could return
  every file; content offsets could also discard the only source heading. Logical
  filename projection now precedes pagination, and all resource content matches
  carry a source address, including explicit-file searches. Delivered helper
  startup errors use the same private-path-safe settlement as signalled errors,
  including direct exact-file Grep and Glob helpers. Ordinary filesystem
  searches retain their native startup diagnostics.
- **Compiled installation roots.** Straight's build tree contained regular
  `.elc` files but symlinked source and documentation. Deriving the documentation
  root from the bytecode made valid reads fail containment and discovery return
  no files. Source-aware owner resolution, shared with prompt loading, replaced
  bytecode-directory selection without weakening resource containment.
- **Saved-history responsiveness.** The synchronous prototype blocked an
  independent graphical edit for 3.725 seconds at 100 portable sessions.
  Moving only the final search subprocess off the call stack could not address
  the preceding blocking work. Cooperative discovery, reads, projection and
  preparation replaced that path; resource-local validated projection caching
  avoids repeating classification without weakening authority checks.
- **Shared working scope.** A private scratchpad with explicit publication
  missed two cross-session corrections with Luna. Shared-default working notes
  recovered all six cases; a freeform follow-up recovered all six per model
  without prescribed filenames or directories. This supported one `work://`
  family and unstructured shared-default notes, with shared storage outside
  individual session persistence.
- **Lazy discovery.** A first-use session returned “unavailable” for
  `Read(work://shared)` even though the root was usable. The audit also found
  failing empty artifact searches, an internal empty-memory descriptor leaking
  into the result, and a zero-file result rendered as one file. Successful
  empty discovery replaced those failures; result counts now travel separately
  from explanatory text in render data. Explicit missing selections still fail.
- **Memory writes.** Explicit memory-root descendants gained apply-patch through
  the same native transaction and filesystem authority policy. They did not
  gain the session-only Plan exception. No separate measurement explaining the
  timing of this extension was recorded.
- **Journal namespace.** On 2026-09-13, `memory://journal/` replaced the separate
  journal scheme, which added no capability. The change kept journal storage
  and internal recovery authority while reserving a read-only namespace inside
  memory; sharing a scheme did not confer curated-memory write authority. The
  old scheme has no alias.

- **Live history search.** Dedicated item conversations exposed the need to find
  earlier room decisions before they have been saved. Live history previously
  supported only Read. Grep now searches the same projection and line references
  at concrete root/agent addresses; saved-history search remains the route to
  archived segments. This extends an existing resource rather than adding a
  conversation-specific lookup interface.
- **Lenient address spelling.** The resolver accepted only the canonical
  spelling. Across 17 sessions from 2026-09-14 to 2026-10-06, models were
  rejected 27 times for a directory's trailing slash, almost always
  `work://shared/`, the spelling niwa's own prompts used, and twice for a
  library name written as the listing printed it, with spaces. Each rejection cost a
  round trip and taught nothing, because both spellings have exactly one
  meaning. The resolver now normalizes literal characters, either hex case, and
  one trailing slash to the canonical locator. Identity, containment and the
  rejection of traversal, decoded separators and malformed escapes are
  unchanged.
