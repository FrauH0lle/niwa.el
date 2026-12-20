# Tools

Installation registers the complete built-in catalog, including schemas,
prompts, groups, authority callbacks, and renderers. Execution, patch, and web
registration live in `niwa-tool-*-registration.el`; their handlers and
callbacks autoload the implementation on first use. Filesystem registration
likewise leaves Read and search implementations unloaded. Restoring a saved
tool reference uses the same registrar mapping as discovery. Shared editing
loads its host implementation when an editing entry point is called.

## Model-facing descriptions and manuals

Tool schemas own parameter names, types, required fields and basic constraints.
Descriptions explain what the tool does, consequential limits and how to
interpret the result. Include examples only where they clarify syntax or
prevent mistakes. A deferred tool can be read in isolation, so refer to shared
guidance by an accessible address rather than assuming a particular preset.

bash requires both `command` and a short human-readable `description`. The same
required-field schema feeds native provider tools and eval bridge validation;
an omitted label is refused before execution rather than left to prompt advice.

Tools with meaningful advanced behavior point to packaged Markdown and name
the cases that need it. read, glob, and grep share
[`tools/files.md`](tools/files.md); apply-patch uses
[`tools/applypatch.md`](tools/applypatch.md); bash uses
[`tools/execution.md`](tools/execution.md); the eval specialist call shape is in
[`tools/eval.md`](tools/eval.md) and the address families in
[`tools/resources.md`](tools/resources.md). Models retrieve these through read at stable
`niwa://docs/` addresses, with no mandatory full-manual load for ordinary calls.
Simple tools do not need manuals. Keep consequential prerequisites, authority
boundaries, irreversible effects, and ordinary grammar visible in descriptions.

Every built-in role exposing these tools also has read. Manual retrieval uses
the installed `docs/` tree, including `docs/tools/` in Eask packages, and needs
no source checkout or session-specific address. Missing guidance is an ordinary
Read failure; use only the known contract or report the missing manual. A
manual read adds later result context without rewriting the tool description.
Update manuals with the implementation, and retrieve needed detail again after
context loss or a manual change. Read `tools://` for current contracts.

## notify

The root can send a short line to the user with `notify`. It is recorded in
the transcript and delivered through `niwa-notify-function`
and a content-free [remote push](collaboration.md#notifications-and-browser-storage).
Repeated identical text from the same session within 24 hours is dropped;
changed text is not. A deliberate notice does not suppress a user-started
turn’s normal completion notification. Child agents report to the root instead.
Explicit custom tool rosters still control which tools their root advertises.

## Workspace note writes

`note-write` creates, edits, tags, closes, deletes and sends notes through an
ordered `operations` array. It belongs to the discoverable `notes` group;
read, glob and grep expose notes at `workspace://notes/`. Create takes a source
path and inclusive 1-based line range. Use `match` to anchor exact,
case-sensitive text within those lines instead of the whole range. It can span
lines. If the text appears more than once, specify its 1-based `occurrence`.
For a single match, omit `occurrence` or use `1`. Missing, ambiguous, or
out-of-range matches are rejected. For `edit`, `close`, `delete` and `send`,
pass the open note's `workspace://notes/UUID` address from a receipt or
inspection as `note`, not its display number. Tags replace the complete list;
`[]` clears it. `close` marks the note complete (reason `done`); `delete`
records `deleted`. Both retain the note in recently closed.

A complete read of an editable open note can point to `tools://note-write`
for text or tag edits. The hint requires an available source and a callable
tool. The operation checks access and the note's current state again.

Ordinary note bookkeeping is automatic, subject to explicit deny rules and
one-shot mutation policy. Plan and other read-only conversations may create
findings, but cannot change existing notes or send them. Closing and sending
require the user's request; this is a model contract, not a permission
card. A model send starts or reopens the isolated note conversation without
changing the user's windows, focus or composer draft.

Creation can attach an apply-patch-format `prepared_change`. This captures a
suggestion without writing source, including in Plan. It uses readable ordinary
workspace paths, respects apply-patch hard denials and protected-path authority,
and waits for the user's apply command; ask rules do not prompt for preparation.
An invalid or forbidden suggestion refuses that create operation. Apply uses
the normal prepared-change stale checks and transaction.

If a batch changes notes or completes a no-op edit, it syncs the workspace
store once, even on error.
An error reports effects and their UUID addresses, not just whole operations:
if creation succeeds but attachment fails, do not create the note again.
Sends are batched after the other operations. A queued send is not reported
as complete; a submitted turn is, even if marking notes sent later fails.
Retry guidance identifies submitted notes that still need local state repair;
do not resend them.
Created notes show `agent` as author. Users can dismiss
one with `niwa-note-dismiss`, or all agent-authored notes in the workspace
with `niwa-note-dismiss-agent-notes`; the latter also syncs once and leaves
user notes and Buddy remarks alone.

## Shared editing

Workspace-owned collaborative whiteboards and documents are read with read and
grep at `artifact://` addresses: one hashed line per element or block, full
elements, board renderings, discussions, history and the host's element
libraries. Oversized overview entries point to their full element instead of
truncating its text. Full elements, long discussions and contribution lists
fit read's physical-line bound; self-described `string-chunks(...)` values
reconstruct by decoding and joining their JSON string lines before editing.
`artifact-create` attaches the new item to the session. Pass its address as
`artifact` to `artifact-edit`, naming existing elements or blocks by ID and hash.
Whiteboard targets are Excalidraw elements; `artifact-edit` also inserts library
items, adds an image from a file or readable resource, and sets a board's
canvas colour; `artifact-save-image` writes a shared image to a new file. An
atomic commit and its result delivery defer cancellation
settlement until the actual durable outcome is known. See
[shared editing](shared-editing.md) for schemas, reversion, and host ownership.

## Tool pipeline

`niwa-tool-registry.el` owns registration, schemas, and conversion of gptel's
positional arguments to handler plists. Registration loads gptel's tool API;
the registered callbacks load the execution pipeline on their first call.

All tools share one execution pipeline. Provider calls enter through
`niwa-pipeline-run-tool`; nested programmatic calls use
`niwa-pipeline-run-tool-outcome`:

```mermaid
flowchart TD
    Raw[Raw model arguments] --> Repair[Schema-directed repair]
    Repair --> Validate[Final validation and PreToolUse hooks]
    Validate --> Resolve[Normalize paths and prepare resources]
    Resolve --> Checks{Native path and draft checks}
    Checks -->|Fail| Refuse[Return refusal]
    Checks -->|Pass| Capture[Capture mutation coverage and snapshots]
    Capture --> Execute[Run handler and render transform]
    Execute --> Post[PostToolUse or failure hooks]
    Post --> Outcome[Canonical structured outcome]
    Outcome --> Nested[eval bridge consumer]
    Outcome --> Provider[Provider projection and result persistence]
```

This shows the common execution path and its two output consumers. Validation,
resource preparation, hooks, or the handler can terminate a call with a failure;
native integrity checks can refuse an unsafe mutation.
Provider projection adds hook context and repair feedback, persists oversized
output when declared, queues any Goal-budget warning, then attaches render data
and media. It does not feed that presentation back into the eval bridge.

bash checks session mutation authority at managed execution admission, using
the analyzed command after hook rewrites. The pipeline does not apply bash's
static mutating-tool flag to initialize session storage before native checks:
read-only inspections and rejected Plan calls must not initialize project storage.
Read-only bash reuses already initialized artifact storage without updating Git
exclusions; an unsaved session uses the execution owner's temporary spool.
Oversized provider projections likewise use only existing storage or truncate
the presentation; they do not initialize an unsaved session. Complete execution
output remains available through the managed spool while that execution is retained.


Synchronous handlers receive `(args)` and asynchronous handlers receive
`(callback args)`, where args is a keyword plist. The
pipeline sequences the standard cross-cutting steps; handlers contain no
boilerplate for validation, hooks, native path checks, snapshots, or
persistence.

An asynchronous handler may return `(:cancel FUNCTION)` to register call-local
cleanup. Cancellation invokes that zero-argument function before settling the
pipeline, even if cancellation arrives during handler startup. A completed
handler owns its own cleanup; late cancellation cannot retire a successor call.
This is distinct from cancelling the surrounding provider request: MCP can
cancel a single pending call while that request continues.

Interactive pipelines yield between steps for pending input, their elapsed-time
budget, or after eight nested runner frames. The stack bound also applies across
nested tool pipelines, leaving room for result rendering and gptel transitions.
A deferred step waits for the preceding pipeline stack to unwind, including when
its timer becomes due inside a process wait. Cancellation still owns the pending
step. Batch callers retain synchronous chaining unless transport requires deferral.

The structured outcome boundary is not a second pipeline. It captures status,
canonical result, raw result, render-data, media, tool-use identity, parent
identity, and call source after common execution. Provider-only projection text
never becomes input to an eval child. Text-only metadata stripping preserves
non-string result values, including nil, for hooks and nested callers. Provider
projection uses gptel's normal text conversion when attaching display metadata,
so numeric and other non-text results retain their underlying tool renderer.
The call returns a cancellation
thunk that settles its current pipeline continuation exactly once;
already-started tool-specific effects remain cancellable only when their owner
exposes that capability.

`niwa-pipeline-tool-event-hook` publishes `started` and `settled` with the
same tool-use ID, parent ID, source, name, args and data buffer. Settlement
precedes the result callback. Observers receive copies; observer errors do
not change settlement.

External providers can request `:projection provider` on the structured outcome
entry point. This keeps typed status, tool identity and media while applying the
same persistence, feedback and display side channels as direct gptel calls.
`niwa-mcp-tools` uses that projection after verifying that the captured root
request or retained-child invocation still owns its buffer. Child ownership
requires the same running invocation and root session, with no borrowed root
request. Settled, replaced and boundary-stopped owners cannot admit another
call. Child Plan restrictions still apply through native checks in the ordinary
pipeline. Its MCP result removes trusted display metadata and
includes captured media blocks; the separate outcome retains canonical display
data. Pipeline context carries the owning engine, so Goal tools and nested
eval children retain request authority with either a real gptel FSM or an external
request. The private asynchronous MCP transport owns connection cleanup and
pending call and hook-control cancellation. Every server socket lives under one
owner-only directory, `$XDG_RUNTIME_DIR/niwa-mcp-UID` (else under
`temporary-file-directory`), fixed for the Emacs session once first created.
When that directory cannot be created no server can exist.
Internal failures answer the request's own id; blank lines and JSON-RPC
responses get no reply.

Retained invocations expose their native FSM context or their own external
context through the shared engine accessor. Their ACP driver uses the same
transport and projection runner, while the agent runtime owns child terminal
publication, independently of root-request settlement.

`niwa-acp-turn` binds that endpoint to one admitted request, publishes ACP text
and MCP results through the canonical gptel renderers, and shares final patch
capture and terminal settlement. Native Claude `PreToolUse`, `PostToolBatch`
and `SessionStart(compact)` hooks query the same private endpoint for context
and stop decisions; they are absent from tool discovery. Hook handlers complete
asynchronously. Event, hook and tool-admission ordering and cancellation follow
[ADR 0123](adr/0123-keep-turn-authority-in-mevedel.md). A process exit warns
with the agent's last stderr output and appends it to the private
`agent-stderr.log` under `niwa-user-dir`, which keeps recent exits after the
warning buffer is dismissed; the turn's error names that log, not the text.
Native tool calls run the data buffer's `gptel-pre-tool-call-functions` and
`gptel-post-tool-call-functions` (tool repair already ran in the pipeline), so
views, collaboration rooms and agent activity observe them as gptel calls.
Pre-hook argument replacements pass through normal validation and native checks;
synthetic results skip execution. Post-hook replacements and blocks update both
the MCP result and displayed transcript, dropping withheld media. A stop from
either hook ends the turn before another call; a post-hook stop retains the
completed call's evidence. Hook changes are passed to subsequent observers.
ACP cannot apply gptel's separate `:confirm` UI or rename a native tool call;
hooks requesting either stop before execution with an actionable error.
The Claude Code provider routes ordinary root submissions through
this runner. Its usage accounting is described under
[Goals](goals.md#request-context-and-authority); duplicate terminal replies
cannot charge or publish the turn again.

Handler-owned cleanup registers before the outer pipeline canceller, so a
compound async tool can cancel and audit its active children before its own
provider-facing result settles.

### Tool-call identity in transcripts

Niwa renders completed calls from gptel's authoritative `:tool-use` records,
which contain the original ID, final arguments and result. For each record, the
adapter supplies gptel's existing renderer with that single call and its tool
specification. It restores the complete request call list even if insertion
fails and keeps the normal insertion markers, result-inclusion settings and
callback contract. This applies to main and agent conversation buffers carrying
a niwa session; unrelated gptel conversations keep their own rendering path.

Results appear in the model's call order, independently of asynchronous
completion order. Distinct invocations with identical arguments or results
retain their own IDs. The callback's tool specification is located by name;
call identity, arguments and output always come from the authoritative record,
never a name/argument guess or text inside the result.

The adapter retains gptel's callback format and normal transcript storage.
Its rationale and the prior ID-assignment failure are recorded in
[ADR 0115](adr/0115-retain-delivered-conversation-fragments.md#decision-history).

### Retained provider history

`niwa-history.el` records the provider message fragment for each fully
rendered tool response and its results. It records neither the system prompt nor
the native schemas, transport headers or keys. This is a fragment per completed
response, not a growing full-conversation snapshot. It duplicates response
content in local storage so reconstruction can preserve grouping, preambles,
result whitespace and opaque fields such as reasoning signatures.

A fragment has a provider/endpoint fingerprint, model and cache policy, paired
trusted boundaries, and a digest of the covered rendered text and meaningful role boundaries. Replay requires
the same provider/model/policy and complete unchanged source. Prompt preparation
maps verified spans through gptel's Org conversion; a second digest includes role
properties so later text edits or filtering invalidate replay. Context selection
must retain both boundaries. Omitted results are never recovered from hidden
metadata. Model or provider switches use the new backend's normal serialization.

The adapter applies only to niwa conversations and their prepared prompt
copies. Other gptel buffers retain their normal behavior. Decoded reminders keep
separate message boundaries, and the backend's current explicit cache annotation
is applied to the assembled messages. Stable reconstruction enables cache reuse;
it cannot guarantee that a provider retains or serves a cache entry.

The view continues to render the normal transcript and grouped reminder rows;
provider fragments stay hidden. Compaction uses displayed evidence and decoded
reminder bodies, excludes encoded provider metadata, and removes records with
retired history. Source edits, partial selection, compaction and deliberate
provider/model/policy changes can still change the cached prefix. History without complete fragments uses normal backend serialization.

### Programmatic tool calling with eval

In live eval, ordinary Emacs Lisp composes tools. For example,
`(niwa-call-tool "read" :file_path "README.md")` returns the tool's Lisp result.
Only calls made through `niwa-call-tool` traverse the regular pipeline for
lookup, validation, hooks, and cancellation. Arbitrary Lisp is not mediated
by tool hooks. Batch eval has no tool bridge.

Each child has source `eval` and an `eval-ID/N` identity. Open the eval row to
inspect its child calls without sending intermediate results to the model.
Async calls suspend the Lisp thread while Emacs handles the tool. A failed
call signals `niwa-tool-error`; evaluation stops unless Lisp handles it.
Interrupting the request cancels the pending child and ends the expression;
completed effects are not undone or replayed. Saved ToolCall rows retain
read-only presentation, not an execution path.

Request teardown cancels the currently active pipeline step. The tool callback
then receives one canonical error result, `tool-finished` records one error,
and the open step span records one cancelled terminal outcome. A late async
continuation from the cancelled primitive is ignored.

`tool-finished` also records the last pipeline `:step` the call entered and its
`:step-state` (`running`, or `deferred` while waiting for its resume timer), so
an aborted call shows where it stopped. A call still unsettled after five
minutes is reported once as `tool-stalled` with the same fields and its
`:duration-ms`; a read-only call also leaves a message suggesting to abort the turn.

Interactive pipeline chains yield between steps after 20 ms of elapsed work
or when input is pending, using an ordinary timer so Emacs can process input
before the next step. A step never runs inside a remote command: a chain that
a process sentinel starts or continues while another TRAMP operation is in
flight yields until that operation returns, through a transport-held timer
that TRAMP's suspended timer list cannot discard. A due timer checks input again and waits while keystrokes
are pending, since GC or another callback may have used up its original delay.
A single step may take longer. The pending step retains its cancellation handler
and native error boundary; cancelling removes its timer before side effects
run. A queued successor also checks its cancellation ownership before running,
so a predecessor's late error cannot leave pending side effects. Short chains
without pending input and batch callers keep synchronous chaining. This does not
move tool execution into a Lisp thread.

Tool-result media has one focused boundary in `niwa-tool-media.el`.
It validates and sanitizes captured media records, stores their bytes behind
opaque transcript references, restores trusted records during replay, removes
validated media from hook-visible text, preserves marker-shaped ordinary text,
and converts restored records into each provider's native payload shape.
`niwa-pipeline.el` supplies the session's
tool-results directory and calls that boundary from the attach, hook, render,
and gptel parse steps; it does not construct provider-specific media blocks.
The transcript reference contains only an opaque record id and its owning tool
use id. Native delivery follows that captured provenance, regardless of the
provider-facing tool name, so eval bridge calls and editing tools retain
their images. Replay never rereads the original filesystem path. Remote records are
published and replayed through the session artifact manifest; a fixed-path
cache is never an authority fallback. In-memory retention is bounded by
`niwa-tool-media-cache-max-bytes` (default 25 MiB): the oldest records are
dropped first and the newest is always kept. Durable records are reread from
their published copy after eviction; media captured without durable storage is
unavailable once evicted.

`niwa-tool-render-data.el` owns render-data serialization, provider
scrubbing, transcript mutation, and stale execution reconciliation. The
Pipeline owns only the render-transform and final attachment steps and their
ordering.

Important tool metadata:

- Behavior: `:read-only-p`, `:snapshot-p`, `:destructive-p`, `:async-p`
- Native paths: `:get-path`, `:get-paths`
- Loading/grouping: `:category`, `:groups`, `:wrap`, `:prompt-file`
- Input contracts: `:args`
- Display/output: `:summary`, `:max-result-size`, `:render-transform`,
  `:renderer`

`niwa-define-tool` rejects unrecognized keywords during macro expansion.
Every registration builds its own provider schema. Changes to a registered
schema never carry into a later registration or alter the authored `:args`.

`:snapshot-p` is an explicit declaration for file-mutating tools whose
before-state participates in the final patch. `apply-patch` declares it and
uses `:get-paths` so native checks and snapshots cover every affected path.

A `path-or-resource` argument may declare `:access read`, for a tool that
mutates something else and only reads the file or resource that argument
names. Its plain path is canonicalized and authorized as a read, so a mutating
tool's source file needs the same authority as read, not write authority. A
resource address is prepared with the `read` operation and reaches the handler
as the same authorized attempt Read receives. The key is not part of the
provider schema. `artifact-edit`'s `source` is the one such argument.

After native checks, the `capture-coverage` step records a turn’s mutating `eval`
tools (bash, eval), `edit` tools without `:snapshot-p`, and agent-start and
send-message as untracked effects. The session keeps them per turn in the
optional `:untracked-effects` field (absent means none); Rewind lists them as
known coverage gaps. It has no reader for former directive attempts.

### Tool input validation and repair

`niwa-tool-repair.el` mediates raw model calls before gptel dispatches
them into the pipeline. The temporary provider bridge lives in
`niwa-tool-repair-gptel.el`; audit and telemetry live in
`niwa-tool-repair-diagnostics.el`. The core first validates the call unchanged. Valid input is
never rewritten. Only invalid model-produced input gets one atomic repair
attempt; the pipeline then validates the committed arguments again before
hooks or native checks run. Direct programmatic calls and arguments rewritten
by `PreToolUse` remain validation-only.

While gptel decodes provider responses, niwa preserves JSON `null` as a
distinct sentinel. Before pre-tool hooks it restores decoded empty objects in
the common tool-call representation. This temporary adapter covers gptel's
tool-capable backends in one place to preserve the distinctions required by schema validation.

The generic repair catalogue is deliberately small and ordered:

1. omit explicit `null` from optional properties;
2. parse exact JSON strings when the parsed value satisfies the expected
   non-string contract;
3. wrap a schema-valid singleton where an array is expected;
4. replace an empty object placeholder with an empty array only for optional
   arrays that permit zero items;
5. unwrap an exact Markdown HTTP(S) auto-link in the final component of a
   semantic filesystem path;
6. clamp a number to the `:minimum`/`:maximum` bounds its argument declares
   in the tool arg DSL (the same bounds the provider schema advertises).

Repairs never invent required values and do not coerce arbitrary strings to
numbers or booleans: the JSON parser must consume the exact input and the
result must validate, tolerating only range issues the clamp rule fixes in a
later step of the same pass. Clamping is not invention: the bound is declared
schema data, the repair is deterministic, and it is always reported in the
corrective note and telemetry. execution-io advertises the union of its input and poll ranges;
its `chars`-dependent bounds remain handler policy and requested-versus-
effective telemetry.
Required `null` and required empty-object placeholders
therefore remain invalid. Generic repairs run as one bounded, ordered pass.
The entire candidate is committed only when final validation succeeds;
otherwise the model gets bounded, value-free retry guidance and no tentative
arguments run.

`path` is an internal semantic argument type for filesystem-only contracts.
Provider schemas lower it to an ordinary JSON string and append the guidance
“Pass a raw filesystem path, not Markdown or a URL.” Tools that also accept
resource addresses use a separate path-or-resource contract, so a recognized
`scheme://` address is not rejected as a web URL and ordinary paths retain
their current behavior.
Ordinary paths of either type are canonicalized before authorization, symlinks
included, and the handler receives that canonical path. A read, grep or glob
through a workspace symlink is therefore authorized, and performed, on the
file it reaches.

Code-navigation tools keep filesystem access in Emacs buffers, so `imenu` and
`tree-sitter` operate on remote files through the active file handler. Remote
Xref is capability-scoped: Emacs Lisp reference search is the currently
tested TRAMP-aware path, while definition lookup and other backends return a
direct unsupported-backend diagnostic instead of invoking client-side
programs. Location results are rendered as target-native paths.
Emacs Lisp reference searches use the recognized project, or the file's
directory when no project is recognized. Searching does not register a project
or require writing Emacs's remembered-project list.

Code navigation answers the location it was asked for or reports why it
cannot. A `tree-sitter` line or column the file does not have is an error, never
the nearest position that does exist; the buffer is widened first, and the
column is an Emacs display column, so a tab counts as the width it displays.
read and grep pagination follows the same policy: a negative `offset`,
`limit`, or `head_limit` is an error, a read range starting past the last
line is an error naming the offset, and a grep offset past the last output
line returns an error about the range instead of returning an empty success
indistinguishable from no matches.
`imenu` descends every nesting level and prefixes each leaf with its category
path, so class- and namespace-shaped indexes are listed to their full depth,
with whole-buffer line numbers even when the visiting buffer is narrowed. Only
Imenu's own special entries are skipped, identified by the negative position
that marks them rather than by their name, so an ordinary symbol whose name
starts with `*` is listed. Whole-file `tree-sitter` traversal has a construction
limit well above the tool's result limit: it stops there and says the tree was
truncated, so a wide or generated file cannot spend unbounded time and memory
on a tree nothing can consume.

Committed repairs proceed without a retry and add one corrective note to the
final tool result, including error results. If a multi-step candidate still
fails validation, its repair audit is marked abandoned and the handler is not
called. Both audit states contain only rule IDs, schema paths, and before/after
shape names.

Repairs, validation failures, and abandoned candidates record a redacted event
on their root session with the actual backend, model, tool, canonical origin
(`/root` or an agent path), outcome
(`valid`, `repaired`, `invalid`, or `abandoned`), rule IDs, schema paths,
execution state, and result classification. Argument values, paths, commands,
prompts, schemas, validation messages, and results are excluded. The in-memory
and persistent repair logs omit unchanged valid inputs, even during profiling.
The in-memory `niwa-session-repair-log` is bounded by
`niwa-tool-repair-log-limit` (default 200). When
`niwa-tool-repair-persist-log` is non-nil, materialized sessions also append
events to `<session>/repair-log.eld` in UTF-8 without rereading prior entries or
checking an already-existing parent directory; bounded events recorded before first
materialization are backfilled when the session directory is created.
Remote callback entries wait for session settlement and append only their
queued delta. A crash may tear the final line; failed appends warn, remain
queued, and retry after the next successful session save. Telemetry failures
never block tool execution.
`niwa-tool-input-repair-enabled` disables mutation while retaining
validation and telemetry.

`niwa-define-tool :wrap SOURCE` freezes the source argument schema, order,
and async calling convention exposed to the provider.  Each call resolves the
current source with `gptel-get-tool`, so a reconnect can replace its function
without rewrapping when that contract is unchanged.  Contract drift fails the
call and requires rewrapping.  Re-registering the same wrapped `(category,
name)` replaces the prior niwa wrapper, matching native tool registration.
The Emacs introspection and web tools are native niwa tools. Introspection
uses Emacs source, documentation and Info APIs, with Orderless symbol matching.
Source lookup for C primitives and variables requires a configured
`find-function-C-source-directory`; missing configuration returns a tool error
instead of opening an interactive directory prompt.
There are two tools. `emacs-describe` reads one function's, variable's or
library's documentation, source, location, Info manual section or global value;
an omitted `kind` is inferred as a defined function, else a variable, else a
library for source or location, and an unknown name returns a not-defined
message without interning it. A library's location is its first file in local
load-path directories, preferring source, plus whether its feature is loaded.
`emacs-find` only searches names: functions, commands, variables, or libraries in
local load-path directories, matching an Orderless pattern. For installed
Info manuals, Read `info://`, then follow manual and node links. Node reads use a
temporary, undisplayed Info buffer, leaving the user's Info buffer and window
layout alone even when a live chat redraws during navigation. Library source
must resolve inside a local load-path directory.

Use `web-search` and `web-fetch` for native calls, live Eval and discovery
(`tools://web-search`, `tools://web-fetch`). Both belong to group `web`.
For example, `(niwa-call-tool "web-fetch" :url "https://example.org/")`
reads a known page. Update exact preset selectors, skill restrictions and
hook matchers for `niwa-web/WebSearch` and `niwa-web/WebFetch` (formerly
`WebSearch` and `WebFetch` on native calls). The new explicit paths are
`("niwa" "web-search")` and `("niwa" "web-fetch")`.

`web-search` queries DuckDuckGo's HTML endpoint, independent of EWW's
`eww-search-prefix`, with two searches active at a time. It parses
DuckDuckGo's result blocks rather than every link on the page: each result
contributes its title, its destination unwrapped from DuckDuckGo's `uddg`
redirect parameter and re-encoded as a valid URL, and its snippet. Ads are
skipped, destinations are deduplicated, and at most ten numbered results are
returned. Optional `allowed_domains` or `blocked_domains` (not both) add
`site:` or `-site:` terms to the query and also filter results by host at a
label boundary, so filtering holds even when DuckDuckGo ignores the terms.
DuckDuckGo's bot challenge page is a tool error, distinct from an empty
result.

`web-fetch` asks for `text/markdown` first, so servers that can send markdown do,
and returns a response by its content type. HTML and XHTML are decoded with the
header charset, else a `<meta>` charset, else UTF-8, and rendered as readable
text with EWW/SHR. Links keep their targets as markdown links, `[text](url)`,
resolved against the final URL through a `base` element (`shr-insert-document`
resets `shr-base` itself). Link text loses its line wrapping and escapes
brackets, and parentheses in targets are percent-encoded, so the view's link
renderer and the model read the same link. Non-http(s) links, links without
text and anchors into the fetched page stay plain text; a link whose text is
its URL becomes the bare URL.
Images in a page become `![alt](url)` references, each on its own line unless inside a link, with
` (WxH)` when the page states both sizes, so the model sees a figure's place,
caption and address and fetches only the images it needs; a fetch then
attaches the image as below. `shr-inhibit-images` is bound, so rendering a page
never contacts an image host. Decorative images (empty `alt` without a `title`,
`aria-hidden`, `role="presentation"` or `"none"`), 1-pixel images, `data:` URLs and non-http(s) sources
are dropped. An image inside a link renders as `[![alt](img)](href)`.
Other text (`text/*`, JSON, XML and their `+json`/`+xml`
variants, JavaScript) is decoded the same way and returned verbatim. PNG, JPEG,
GIF and WebP images are attached as media, with a one-line text summary, when
the current model accepts that type, the bytes carry the type's signature and
the image is at most 10 MiB; otherwise the call fails. Lisp receives the text summary; attached media is delivered through the tool
result. PDFs become
the text `pdftotext -layout` extracts; the bytes go to a private temporary file
for a helper that always runs on this machine, whatever the session's execution
target, under the web timeout. With durable session storage, a PDF of at most
25 MiB is also saved as a `WebFetch-*.pdf` session artifact, and the result
leads with its `sessions://SID/executions/output/` address, which `read` opens as a document or as
rendered pages. The saved copy covers what extraction misses: scans, figures
and layout. A PDF yielding only whitespace says so; a failed extraction, or a
missing `pdftotext`, still succeeds with the saved address. Without a saved
copy, extraction failure fails the call. Other
content types are tool errors naming the type and size. A response without a
content type is sniffed as PDF, HTML, binary (a NUL byte early on) or text.
When redirects moved the request, the result's first line names the final URL.
The `web-fetch` header shows the host, redirect outcome, size, status and
content type. Headers and guest details omit URL queries. This does not
redact the actual results or stored evidence. YouTube URLs retrieve video
descriptions and English captions.

Web retrieval accepts only `http` and `https` URLs with a host, both as the
requested URL and as every redirect target, so neither a model-supplied URL nor
a `Location` header reaches `file:` or other URL handlers. Redirects are followed
by niwa rather than by `url-http`: each request binds `url-max-redirections`
to 0 and repeats its method, body and headers, as `url-http` adjusted them for
the redirect. At most ten redirects are followed. `web-fetch` follows only a
same-origin redirect: the same scheme, exactly the same host name as url.el
parses it, and the same port, or an `http` to `https` upgrade between the
default ports. Any other redirect, including a `www.` variant or another port,
is returned as a `REDIRECT:` result naming the URL. `web-search` and the
YouTube stages contact fixed hosts and follow every redirect. A redirect
without a `Location` header never completes in `url-http` and ends in the
timeout.

Every HTTP retrieval has a 30-second timeout, including its redirects. Each
YouTube stage gets its own timeout. The retrieval owns its response buffers
and timer, releases them before delivery, and delivers success or failure once.
Malformed responses, network errors and timeouts return explicit tool failures.
A caption failure retains any retrieved video description alongside the transcript
error.

Read `niwa://quotas/` for the account-wide quotas in `/usage`. This
asynchronous operation queries the session's backend and every other backend in
`gptel--known-backends` that is a Codex OAuth or Claude Code backend, in
parallel, through `niwa-subscription-usage-provider-readings`. That verb
shares the report's transport, timeouts and validation and returns windows
instead of display text. Each backend's JSON object includes `backend`,
`current`, and either `error` or `readings`. Each reading
has exactly `quota`, `window`, `used_percent` and `resets`. Codex resets are
ISO 8601 times. Claude resets keep the adapter's text. Unknown values are
`null`. The tool serializes only these fields, so accounts, plan, credits,
tokens and other payload fields never reach the model, even though the report
shows the Codex account. One failed backend does not hide the others' readings.
A recognized response without quota windows yields empty `readings`, not an
error. The handler returns `(:cancel FUNCTION)`; cancelling the call cancels
every pending HTTP request and isolated Claude ACP inspection and suppresses
late delivery.

`niwa://quotas/BACKEND` selects just one backend by its encoded name. The
bounded text result adds an observation time and exact links. Dispatch and
asynchronous delivery require effective `(:inspect quotas)` access. Neither
path updates `/usage`.

Preset application also resolves its tool specs from the current registry.
Reloading a native tool therefore updates the next request's schema and
handler instead of leaving a stale `gptel-tool` captured by an older preset.
Claude root sends refresh their selected registered preset's tools, extras
and role choices, then apply pending skill restrictions before freezing the
native roster. A retry cannot inherit a failed skill context. Request-only presets
keep their explicitly applied scope, including raw tool specifications; a
session's broader preset must not replace them.

## Resource addresses in filesystem-shaped tools

The closed resource resolver accepts the documented `scheme://` families
without adding a model-facing tool. `read` supports every family subject to access. Other
operations outside the [operation matrix](address-to-resource.md#supported-families)
fail explicitly. Bare addresses list only when the family defines discovery.
Read `niwa://` without a session to find `niwa://docs/`, `niwa://models/` and `niwa://presets/`.
glob and grep search individual catalogs, not the catalog directory itself.

Read `skill://` for exact `skill://NAME@SOURCE-KEY` addresses. glob matches
canonical names and grep searches the catalog. At a selected address, read
inspects source and glob/grep search package files. None invokes a skill.

Resource preparation runs after validation and `PreToolUse`, before snapshots
and tool execution. It resolves the address into a typed attempt without
reading content; the handler uses that attempt rather than reparsing the
authored address. Malformed or unsupported addresses stop before execution.

Authored addresses remain in model-visible errors, headings, search results,
truncation notices, and persisted tool arguments. Backing paths and helper
roots stay private. Directory-backed searches use the requested search roots;
catalog searches use private snapshots of authorized summaries. Mixed local and ordinary apply-patch targets
remain one atomic transaction outside standalone or sticky Plan mode.
Standalone or sticky Plan mode keeps session-only `apply-patch` available, including proposals from
retained agents, but rejects any ordinary, shared, memory, or bare endpoint before
local materialization. Mixed local/ordinary and ordinary-only proposals
therefore fail before either side is touched. Note conversations use the same
Plan boundary. `eval` is unavailable under Plan. See
[`address-to-resource.md`](address-to-resource.md) for canonical grammar,
freshness, and lifecycle contracts.

## Discovery and stable native tools

Tools carry `:groups`. `(:discoverable GROUP)` in a preset or agent tool list
adds that group to its catalog. Before extras and request restrictions:

| Preset | Native tools | Deferred tools via live eval |
| --- | --- | --- |
| Standard (`niwa-standard`) | read, bash, apply-patch, eval | glob, grep, skill, execution-io, execution-stop, monitor, notify, schedule, delegate, inbox, agent-start and other permitted specialists |
| Minimal (`niwa-minimal`) | bash, eval | Same as Standard, plus read and apply-patch |

Both presets grant the same tool set, deferred inspections and named roles.
Standard is the interactive default. Minimal is the default for new tasks on
the implicit launch menu and for new workspace jobs. The short native list is
**not** an access boundary. For example, Minimal can reach web and code tools
through live eval just like Standard, but unattended turns on either preset
cannot call `ask`. Outbox still requires a separate grant and approval.
Neither preset grants native catalog promotion. When Plan removes eval,
Standard retains read, bash and apply-patch; Minimal retains only bash. Plan
restrictions still apply to those tools. A skill can likewise narrow the bridge
without removing independently native tools.

Named roles with bash also get native execution-io. Every named role gets
native send-message, and a default agent gets it natively when its inherited
catalog permits it, so reporting to a parent needs no lookup.
Other capabilities, including configured
wrapped tools, remain discoverable.
User extras use `niwa-preset-extra-tool-specs` and
`niwa-agent-extra-tool-specs`; an explicitly native extra remains native.
A native `(:tool NAME :description TEXT)` spec offers a copy of NAME's provider
tool with TEXT as its description, leaving the registered tool and its
permissions unchanged. The built-ins use `:default-description` for short
descriptions pointing to the `niwa://docs/tools/` manuals. Project prompt
overrides can change these defaults, not an explicit `:description`.

Conversations offering native eval with specialist context enabled receive a
retained **specialist tool listing**. Standard and Minimal omit the listing
and keep manual access through read.
Callers without native read can use live eval with
`(niwa-call-tool "read" :file_path "tools://")` when permitted; bash itself
does not interpret addresses. Both built-ins defer `skill` to live eval.
An explicit `$skill` in the composer uses user preparation independently of
model tools; reading `skill://` never invokes it.

The listing names catalog tools the
current role and request may call through live eval,
excluding native tools, with a pointer to the
[eval manual](tools/eval.md) and `tools://` when read is reachable. Signatures
and summaries are not repeated there. Interactive tools
such as `ask` can wait inside live eval. `niwa-tools-listing-section` renders
it from the receiving conversation's catalog, so an agent sees its own
specialists. Retained observations use that conversation's admitted engine and
actual native tool set, including current root Goal attribution; an unrelated
callback's engine cannot replace the recipient's context.
It is delivered like the compact skill catalog: only when it changes, under
a budget of `niwa-tools-listing-budget` (default 2%) of the model's context
window. Tools beyond the budget are counted, not revoked.

Every registered tool has a summary. An omitted `:summary` defaults to the first
sentence of the tool's description, at most 160 characters. Built-in summaries
describe useful outcomes in ordinary vocabulary; for example, introspection
summaries identify Emacs, and task summaries expose plan/checklist tracking,
ownership, and dependencies. grep searches visible catalog rows; the retained
listing shows names only. Discovery does not load native schemas. Search results
are ordinary later transcript content. The retained listing is the only
availability roster; no per-turn availability reminder is prepended to task
history. Calls use the current owner's catalog and request
restrictions; search is not authorization. Wrapped tools use `category/name`
identities, while built-ins use their short names. Unsupported category
separators and language-name collisions require native exposure.
The native and deferred rosters share Plan, Goal and agent visibility rules;
hidden native tools cannot reappear through the catalog. Native membership
requires the registered implementation, not merely its name. An admitted
request's empty or omitted tool list never falls back to the buffer's wider
native tools; only pre-admission discovery uses the buffer configuration.

### Inspection grants

Use `(:inspect FAMILY)` in a preset or agent tool list for native inspection,
or `(:discoverable (:inspect FAMILY))` for deferred inspection. Groups include
the following grants with the group's own native or deferred status. The last
column is the **limit** when ordinary read is absent, not a grant to follow
every link. Session paths here refer only to the caller's session.

| Group | Family | Inspection-only read |
| --- | --- | --- |
| `util` | `skills` | `skill://` catalog, not package files |
| `util` | `tools` | `tools://` and callable contracts |
| `util` | `goal` | `sessions://current/goal` |
| `util` | `quotas` | `niwa://quotas/` or one backend |
| `util` | `inbox` | Exact `workspace://inbox/CONNECTION/events/ID` or `threads/ID` records and advertised views, not listings |
| `tasks` | `tasks` | `sessions://current/tasks/` and individual tasks |
| `agents` | `agents` | `sessions://` and `sessions://current/agents/`, not transcripts or results |
| `eval` | `executions` | `sessions://current/executions/` for own live jobs, not logs or individual job links |
| `elisp` | `info` | `info://`, manuals and nodes |

Native grants survive an empty skill bridge list. Deferred grants need live
eval or, when eval is unavailable, native `(:inspect tools)` for promotion.
That spec permits promotion of eligible catalog entries, not the whole registry.
[Bridge restrictions](skills.md#eval-bridge-tools) still apply to deferred
entries, including promoted ones. For instance, `inspect:executions` can keep
status available without `read`; `read` does not stand for `inspect:quotas`.

When necessary Niwa offers a turn-local read on the granted route (native or
through live eval). It grants no ordinary files, glob, grep, edits or controls.
Losing promoted read does not turn a remaining inspection into general read.
Ordinary read follows the [resource rules](address-to-resource.md), including
separate checks for tasks, Goal, Inbox and quotas. Owner, audience and current
request restrictions still apply. For saved roles see [migration](sessions.md#explicit-session-migration).

### Callable contracts

Read `tools://` for both native and live eval routes. glob matches callable
names; grep searches the visible summaries. Read a returned link to see
the actual offered native description
and argument schema, or a live eval contract and expression template when the
tool is available only through the bridge. Neither operation changes provider
schemas. Live eval checks its initial roster and the current roster before
each child call. If a route disappears, refresh `tools://` rather than
assuming an earlier contract still applies.

Native schema additions can invalidate a cached prefix containing much more
than the changed tool. Role/configuration changes can still alter schemas;
Discovery and eval do not. Provider cache hit guarantees remain separate
from payload stability.

Plan filtering retains the shared payload writer and the cache boundary chosen
by gptel's serializer. Anthropic `cache_control` and Bedrock `cachePoint` retain
their backend-specific meaning. Discovery no longer invokes this writer.

### Interaction tool ownership

`niwa-tool-ui.el` assembles the user-interaction tool surface and owns the
agent-start, interrupt-turn, send-message, and
wait-for-mail adapters. The `ask` questionnaire lives in `niwa-tool-ask-ui.el`; its
handler, renderer, and schema live in `niwa-tool-ask.el`.

`ask` displays its questions together in the interaction zone, one of them open
with its options and every other one on a single line, answered ones ending in
`→ answer` ([ADR 0127](adr/0127-open-one-ask-question-at-a-time.md)). Point is
the focused entry: `n`/`p`, `C-n`/`C-p`, and the arrow keys move between entries
without repainting the form or opening anything; `TAB`/`S-TAB` open the next or
previous question, Submit being the last stop; `1`–`9` focus that option of the
open question, from its heading too.
`RET` or a click chooses the entry, including when point is on its description,
and opens a closed question on its current answer. `c` edits a custom answer
in the minibuffer, retaining the previous answer as the initial text. A question
can set `multiSelect: true` (default false): its options become checkboxes,
`RET`/click toggles them without leaving the question, and custom text is kept
alongside the selected labels. Editing custom text replaces only that text;
clearing it removes only the custom answer. `TAB`/`S-TAB` still navigate questions.
Single-select answers open the next unanswered question, then move to the final
Submit row. In the narrowest-capacity window, the form keeps one height while pending,
the tallest any open question needs, with blank lines above Submit making up
the difference. Rows are counted using each window's own continuation-column
policy, reserving that column when it has no right fringe. A wider window can
still show different heights across questions because its text wraps less;
the shared blank-line budget is not a per-window layout. `RET` on Submit
or `C-c C-c` submits the whole questionnaire; unanswered questions report no
preference explicitly. `q`/`C-g` cancel only the questionnaire, while `C-c C-k`
also aborts
the run. The form keeps one progress count beside Submit and one keyboard hint
line, with hanging indentation for wrapped questions and descriptions.
Multi-select answers are listed in offered-option order, followed by at most one
custom answer, and include the samples of every selected sample-bearing option.
An empty selection means no preference, never authorization.
Option labels are trimmed consistently for display, answers and sample matching;
duplicate labels after trimming are rejected before the questionnaire is shown.

A question whose options carry samples ends in a sample panel, rendered as a
source block titled with the option it shows. The panel shows the
sample-bearing option point visited last. Samples are wrapped to the window's
width into rows, continuation rows marked `↪`, and the panel's height is the
question's longest sample in rows, capped by `niwa-ask-sample-height`, so
comparing options never moves the rest of the form. When the narrowest window
showing the view changes width, the form lays itself out again at once. With
point in an open question, `C-v`/`M-v`
page an overflowing sample; otherwise they scroll the window. See
[ADR 0113](adr/0113-show-ask-samples-inline.md).

agent-start's required inputs are `task_name` and `message`. `role` and `model` are
strings without dynamic enums. See `tools://agent-start` for current choices or omit
`role` for general-purpose delegation. Its optional `role`,
`context`, `model`, and `effort` inputs are validated before reservation:
context accepts `all`, `none`, `summary`, or positive decimal strings; model
selectors use the shared tier/provider parser; and effort support is delegated
to the resolved gptel model. `summary` freezes the realized parent evidence,
omits the triggering agent-start tool segment, and makes one handoff-summary request
focused on the hook-accepted task. A valid request reserves path and capacity
while its ordinary task hooks and optional summary prepare asynchronously. The
path is not published until the labelled background, authoritative task,
durable transcript, and provider dispatch succeed; cancellation or failure
releases the reservation.

All direct user interactions share the settlement and cancellation primitive in
`niwa-interaction-prompt.el`. Domain owners supply their own text, keymaps,
outcome translation, and persistence effects; the shared primitive owns only
overlay identity, exactly-once settlement, request-local cancellation, and the
standard frame. `ask` and other child-originated interactions are attributed by
canonical path and rendered only in the root session's interactive view; child
transcript views remain inspection-only. Interrupting one agent request invokes
that request's canceller and leaves sibling interactions queued.

## Native Tools Surface

The session cockpit `t Tools` row opens the native `*niwa tools*` surface
for the current main session. `/tools` and `/tools list` open the same
surface. The buffer is read-only UI chrome, not transcript content.

The tools surface lists native and discoverable tools. It supports contract
search (`s`), details, and opening the gptel configuration menu.

## Tool renderers

Individual tools may ship a `:renderer FN-OR-ALIST` for rich collapsible
views in the view buffer. Function contract:

```
(lambda (NAME ARGS RESULT RENDER-DATA) -> rendering-plist-or-nil)
```

Pure function — no I/O, no mutation. Nil falls back to
the generic renderer.

The view binds `niwa-tool-render-summary-only` while requesting an initially
collapsed row. Renderers may then omit body and child-row construction, while
retaining the same header, status, visibility, grouping and disclosure decisions.
An initially expanded rendering must still supply its body. Expansion and browser
projection request the full rendering. bash uses this context to defer output
cleanup and command-prefix construction; eval defers returned-value formatting,
line counting and child-row construction. Metadata decoding and status
classification still happen before the collapsed row is shown.

Alist form dispatches on the visible result status:

```elisp
((success . FN) (error . FN) (default . FN))
```

The view first uses structured `:status` from render-data, then falls back to
the visible result: `error` when `niwa-view--tool-result-error-p` matches,
otherwise `success`. Lookup tries the exact status first, then `default`, then
the generic renderer. Built-in count and success-summary renderers register
only for `success`, so a failed search, fetch, or mutation uses the generic
error summary and retains its diagnostic body. bash and eval retain
their structured failure details. This dispatch also applies to nested calls
and wrapped tools; unregistered tools use the generic renderer.

Explicit pipeline errors override custom visual status. Explicit success
overrides a renderer's inferred error but preserves visual warnings and
running/cancelled lifecycle states. Visual status does not change the
pipeline's `success`/`error` outcome or participate in renderer dispatch.
Errors use a red `×` (`error` face); warnings use `!` with warning highlighting.
Only the marker is emphasized. Expected empty results are successful.
Completed eval forms with handled child failures or warning disclosures
carry a visual warning; failed programs carry an error. Children retain their
own outcomes and start collapsed, including in the browser projection.

Rendering plist: `(:header STRING :body STRING :preview-body STRING
:body-mode SYMBOL :status SYMBOL :expandable-p BOOL :hidden-p BOOL
:coalesce-key STRING :child-calls LIST
:initially-collapsed-p BOOL)`.
`:preview-body`, `:status`, `:expandable-p`, `:hidden-p`, `:coalesce-key`,
and `:child-calls` are optional. `:preview-body` replaces `:body` only when
the row renders expanded by default (`:initially-collapsed-p` nil); an
explicit user expansion re-invokes the renderer and shows the complete
`:body`. `:child-calls` belongs to a compound tool that runs other tools:
each entry is `(:id ID :tool NAME :args PLIST :result STRING :status SYMBOL
:batch ID :render-data DATA)` and becomes its own collapsible row rendered by
that tool's own renderer, inserted only while the owning block is expanded.
Entries sharing a `:batch` value ran concurrently and are bracketed by a glyph
gutter; a block whose calls all ran in sequence gets no gutter. When
`:expandable-p` is nil, the view inserts a compact non-toggleable event line
and ignores `:body` and `:initially-collapsed-p`. When `:hidden-p` is
non-nil, the view inserts nothing. Consecutive visible renderings with equal
coalescing keys retain only the final row and append their call count; any
other visible rendering ends the run. Validated by
`niwa-view--rendering-plist-p`.

Well-formed tool segments always render through a registered renderer
or the generic fallback. Malformed or unparseable tool segments keep the
safe raw-text fallback.

Every built-in registers a renderer. For receipt-style results, use
`niwa-tool-receipt` to decode a small JSON object and check the fields that
identify the outcome. `niwa-tool-render-receipt` pairs a short summary with
labelled result fields or plain text. It skips body formatting on summary-only
passes. Return nil for an unrecognized receipt so the original result remains
inspectable. Never infer a successful action from its requested arguments.

Renderers that remove appended system reminders from
their display body must strip only an explicit trailing appended block.
Tool output may legitimately contain marker-shaped text, especially read
output with line prefixes, so renderer cleanup should first check for the
marker and never treat arbitrary file content as hidden guidance.

### Render transforms

Wrapped tools may ship a `:render-transform FN` to synthesize bounded
render metadata from string output:

```elisp
(lambda (NAME ARGS RESULT) -> render-data-or-nil)
```

`RESULT` is the normalized string result before oversized-result
persistence and before render/media side-channel attachment. The
transform runs only when the handler did not already provide
`:render-data`, only for string results whose pipeline status is not `error`,
and never changes `:result` or `:raw-result`. Transform errors emit a warning
and leave the tool result unchanged.

Transforms must return small metadata, not copies of large result
bodies. The pipeline rejects oversized transform metadata so a transform
cannot bypass tool-result persistence by hiding the full output in
render-data.

### Render-data side channel

Every handler returns a plist containing `:result` and may set `:status` to
`success` or `error`. The handler boundary normalizes that optional status
into canonical lifecycle state before post-use hooks run; legacy `Error:`
results are classified only at that boundary. Invalid returns and handler
signals become canonical errors there as well. Final lifecycle and repair
telemetry retain that same classification regardless of displayed result text.
When a handler
includes `:render-data DATA` or
explicit status, the pipeline writes `:result` to the data buffer and appends a
hidden block wrapped in `<!-- niwa-render-data -->` delimiters, propertized
`'gptel 'niwa-render-data` and `'invisible t`. Parser:
`niwa-tool-render-data-extract`.
Tool-result blocks carry the owning tool-use ID. Provider scrubbing, view
extraction, and live metadata updates accept only the block whose owner matches
the surrounding tool call; other valid marker-shaped blocks remain literal
result text. Non-tool render records are unbound and are parsed only by their
dedicated non-tool paths when the complete source span carries live producer
provenance or the persisted `gptel=niwa-render-data` property;
delimiter-shaped user, assistant, and reasoning text remains ordinary
transcript content.
The codec reads one complete Lisp object before checking whitespace and the
closing delimiter. Delimiter-shaped strings and quoted transcript/tool marker
lines inside that object remain payload data, even when they contain a complete
nested marker-shaped block. Buffer consumers share this decoder and advance
over the full block without copying the transcript. Reader evaluation is disabled.
The payload is exactly one proper keyword plist. Marker-looking text with a
non-plist payload, trailing Lisp data, or unreadable data is ordinary visible
tool output and is preserved verbatim. Handler envelopes are validated at the
pipeline boundary as well: a non-nil `:render-data` value must already be a
proper, even keyword plist. Malformed renderer metadata becomes a canonical
tool error instead of reaching transcript serialization.

Execution terminal updates that arrive before their tool rows are retained
without eviction and reconciled immediately after gptel inserts each result
batch, independently of view rendering or turn completion. Compaction also
reconciles pending updates before freezing removed rows. Numbered child-call
children update their exact nested metadata inside the enclosing tool row,
not a nonexistent standalone segment.

Tool renderer input is derived from the data buffer on each rerender; it
must not depend on durable state stored only in view overlays or text
properties. View-local fragment metadata, collapse state, and renderer caches
are disposable UI state.
`niwa-view--invoke-renderer` `condition-case`s the call; malformed
output emits a warning and falls through to the one-liner.

Wrapped tools (gptel/MCP) have `render-data` = nil unless they declare a
`:render-transform`; their renderer can use transform metadata when
present or parse the result string directly.

agent-start tool calls and direct asynchronous workflows use `:kind
collaboration-event` render-data. A `started` event renders the retained
transcript handle; the registry-backed aggregate status uses distinct
`Running`, `Waiting`, and `Blocked` rows. Canonical tool and lifecycle events
are the only sources for `Started PATH`,
`send-message: PATH`, `interrupt-turn: PATH`, and `Waiting for agents`.
Settled `wait-for-mail` calls render `wait-for-mail: agents (OUTCOME)`; consecutive
waits coalesce into the final row with a count. `send-message: PATH` starts
collapsed and expands to its exact message. Its `:delivery` render-data field
selects `message queued`, `started`, `waiting for a slot`, or
`waiting for editor lag` in the header.
Render-data lookup/patching searches opening delimiters and decodes the complete
payload rather than stopping at the first closing marker or matching the whole
hidden block with one regexp; live agent metadata
and multiline payloads can be large enough to overflow Emacs regexp
limits. apply-patch uses `:kind patch` render-data for one persisted aggregate
whose body contains structured per-file diff blocks.

## Tool result persistence

Message normalization checks valid Unicode with a single string scan and returns
valid text unchanged, including its properties. Raw byte characters, surrogate
code points and values above the Unicode range still use the repair path. This
avoids allocating one Lisp object per character on each pass through large tool
results; normalization still happens before durable output and previews are made.

When `:max-result-size` is set and result exceeds the effective limit
(min of tool value and 50,000-char global cap), the full result is saved
to the owning session's `tool-results/` directory and replaced with a preview wrapped in
`<persisted-output>` XML. The LLM can `read` the file to see the full
output, and the notice provides a followable `sessions://SID/executions/output/` address plus exact
bounded `read` continuation and `grep` recovery calls. `grep` accepts an
explicit artifact address; absolute session-storage paths remain internal.
When persistence is unavailable, the notice says the omitted text is
unavailable and asks for a narrower rerun. Oversized error results are
truncated but not persisted according to
the canonical status produced at the handler boundary. Every
oversized preview keeps equal head and tail budgets, prefers nearby newline
boundaries, and reports the exact omitted character count. The persisted file
remains complete. The default preview is 2,000 characters, or 40,000 for
`bash`, `eval`, `execution-io` and `execution-stop`. The larger budget does
not apply to hidden child rows in an Eval result. Ephemeral requests and
calls without durable session storage cannot persist output.

Per-tool character limits are: grep 20k, bash/eval/execution-io/execution-stop 50k,
glob 30k, ask 30k, `xref-definitions`, `xref-references` and `imenu` 20k, `tree-sitter` 30k,
web-fetch 50k, `agent-start`, `delegate`, `inbox` and `wait-for-mail` 50k.
`read` caps its own output. `apply-patch` and `skill` have no spill limit. Agent
`RESULT` mailbox records inline at most a 32,768-character preview of the final response;
the retained agent resource keeps the complete latest settled payload and
terminal outcome.

## External helper execution

Native tool implementations launch short-lived external helpers through the
`niwa-execution.el` facade, backed by the same opaque process owner used by
bash and batch eval.
The external-helper execution boundary returns an idempotent cancellation
function. Sessionless request owners can stop their own helper children while
preserving normal terminal delivery and cleanup. glob/grep return this handle
when they launch a helper; synchronous no-match paths settle directly.

Callers continue from the helper's callback instead of waiting for it.
A synchronous wait re-entered the event loop wherever it was called.
That includes gptel's process callbacks, which run with quitting
inhibited, so a helper that never settled wedged the turn. The affected
callers are:

- **read:** PDF page counts, page rendering, image transforms, and directory
  listings. It delivers its result once the helpers settle. The pipeline's
  handler context and read's own state are restored for each continuation.
  A failure after a helper becomes the ordinary `Error:` tool result.
  Temporary local copies of remote media live until the read settles.
- **Final patch:** a turn's final patch runs one `diff` per touched file
  while the turn's settlement hold stays in place.
- **Edited-file reminder:** its diffs are prepared before a request is
  dispatched. A cancelled request ends a dispatch still waiting on them.
  Reminder evaluation outside that dispatch reports the change without a
  diff.

Mention expansion still waits synchronously for its directory listing and
PDF page count.

The caller supplies a structured argv and an execution target. The helper
runs directly in its working directory. The process owner handles timeout and
process-group cleanup, and captures output into a bounded temporary disk spool.
The terminal result carries the captured output and structured exit, timeout,
output-limit, byte, and elapsed-time facts.

All operating-system children receive deterministic defaults for UTF-8 locale,
no color, terminal mode, and pagers, plus `NIWA_EXECUTION=1`. An invocation
can still override these variables inside its own command. Ordinary one-shot
stdin is closed immediately. For local Unix execution, a normal main-process
exit drains any remaining process-group descendants through the same bounded
TERM/KILL path before the one-shot callback runs. Local Windows execution
remains limited to the direct child; remote execution retains the target-side
wrapper behavior described below. Remote direct-async channel overrides are
scoped to the individual spawn and never change the user's global TRAMP
connection properties.

`niwa-tool-fs.el` owns registration and the shared path/resource result
primitives. `niwa-tool-fs-read.el` owns text/media decoding and bounded read
output; `niwa-tool-fs-search.el` owns glob/grep execution and private
resource-output rewriting. Diff generation belongs to the shared Utilities
owner, while pre-turn file snapshots belong to Pipeline.

External helpers include `diff`, `rg`, `pdfinfo`, `pdftoppm`, and ImageMagick's
`magick` or `convert`. Directory read does not follow descendant symbolic links
beyond its root. Helpers consuming target files stage scratch on that target.
Unified diff presentation runs locally because both content snapshots are local.

glob and grep keep the helper's private scratch working directory and pass
absolute authorized search roots to ripgrep. Both narrow a
directory-qualified pattern by its leading literal components.
Absolute patterns, parent traversal, and existing symlink escapes are
rejected. Missing qualified directories settle as ordinary no-match results.
Both tools search hidden
files and exclude `.git`, `.svn`, `.hg`, `.bzr`, `.jj`, and `.sl` metadata at
any depth. glob deliberately ignores ignore files. grep respects ignore rules
during ordinary traversal, while an explicit `path` or positive `glob` may
select ignored content; explicit scope takes precedence. Neither sorts results
or follows symlinks. Both share
`niwa-tool-fs-search-timeout` (20 seconds by default). Error, timeout, and
output-limit facts are settled before exit codes, with captured timeout or
output-limit text labeled partial and passed through the existing result
bounds. Result ordering is unspecified. Incomplete and failed searches tell
the model which path or expression fields to narrow before retrying.

## Managed bash execution

`niwa-tool-exec.el` owns bash execution and rendering. bash runs directly on
the session's execution target. Read-only classification selects the overlapping
reader lane; it does not grant or deny execution.

bash source normally runs through `bash -lc`, so login-shell initialization
contributes to the requested command's output. Analyzer-proven read-only calls
instead use `bash --noprofile --norc -p -c` to avoid startup-file and environment
side effects. Both forms begin the script by unsetting `CDPATH`, after any
login initialization, so `cd NAME` starts in the current directory. If a login
profile made `CDPATH` readonly, the script prints why and exits with status 126 without running the
command. Managed bash has no automatic timeout; use
the native `timeout` command when the command itself needs a deadline. On Unix,
Emacs places each child in a dedicated process group, and niwa sends TERM
followed by KILL to the whole group. Local descendants that moved into a group
of their own, as GNU `timeout` does, are found from the process table before
each signal, pinned by start time, signalled with the group, and keep the record
unsettled until they exit or the KILL escalation ends. On Windows it terminates
the direct child.
The result includes partial combined stdout/stderr and structured termination
facts.

A command that ends on its own -- exit, an external signal, or its timeout --
settles from a timer and delivers its result in a later event-loop turn, so
input and redisplay run between process settlement and the tool's
continuation (result handling and, on gptel backends, the next request).
Together they would make each tool completion one uninterruptible pause.
Stops and aborts still deliver to waiting foreground callers before they
return. If owner teardown arrives after natural settlement but before delivery,
it completes that foreground callback before releasing the spool. Session
teardown and discarded background work cancel pending delivery instead; no
late callback or mailbox publication can revive a retired owner. Delivery
from inside another remote command still waits for an idle transport. Queued
or running result delivery still blocks session transfer and history mutation.
An unclaimed result after a failed mailbox delivery remains pollable by its
original owner, but does not block those operations once delivery has ended;
neither do retained results already delivered.

bash waits up to `yield_time_ms` (10 seconds by default; the declared
250-30000ms schema range is enforced by the input-repair clamp with a
corrective note, and a non-numeric value is rejected by validation). A command
that finishes first returns normally and discards its temporary spool when all
output fits inline. A command still running at the boundary returns its unread
output and an opaque owner-scoped execution ID. Local sessions retain a session
artifact when output does not fit inline. Remote execution spools client-locally
while live and never exposes that client path to the model. When an observation
omits output, niwa stages a complete session artifact at that tool-call
boundary and returns its target-native logical path; terminal settlement
updates it with the final bytes. If another session publication is already
active, the session artifact resolver serves the queued local staging bytes
until its manifest commit. The local remote spool is removed at terminal-record
retirement or session teardown.
The 64 MiB output cap continues running after yield. Pipe-mode stdin is closed
from spawn. Explicit `tty=true` instead allocates a PTY and retains writable
stdin without changing the captured owner or working directory. Native Windows Emacs exposes only pipe subprocesses, so Niwa rejects
PTY and Interrupt requests there; Stop remains available for the direct child.
If the managed spool cannot be written, niwa records the file error,
settles with `output-write-failed`, and starts the same bounded TERM/KILL path;
unwritten chunks never advance output counters or previews.
execution-io advertises a static 250-3600000ms union range. Empty polls default
to 5000ms and use 5000-3600000ms, shortened below the MCP client idle limit
where `wait-for-mail` is; mail, agent results and root steering end them early,
while mail already unread at the start does not. Input writes default to 250ms and use
250-30000ms. These mode-dependent bounds remain handler policy because they
depend on `chars`. `execution-io` sends ordinary input only to
PTYs. Ctrl-C is written through a PTY or signals the pipe-mode process group.
Every observation returns only the newly unread output. `sessions://current/executions/`
exposes only the caller's yielded handles, and `execution-stop` terminates only
a handle owned by that caller. Input and stop inherit that execution authority
from the same owner. Successful empty-input `execution-io` polls remain model-visible but do
not create separate view rows, whether they return no output, new output, or
terminal facts: the initiating bash row owns that output and status. Actual input,
Ctrl-C, and stop actions remain compact linked interactions with their
submitted input available on disclosure; failed control operations, including
denials and invalid handles, remain visible. A successfully collected nonzero
command exit is not a failed polling operation. The model still receives each
observation, and retained polling and delivery records remain inspectable in
execution history. Direct and eval child execution tools follow the same
presentation rules.
Each `execution-io` attempt records
its requested `yield_time_ms` and the
effective wait, making omitted or stale tool arguments visible without storing
stdin or process output. Terminal facts record PTY mode and preserve the raw
process exit or signal status. Canonical lifecycle state distinguishes
`queued`, `running`, `stopping`, and `completed`; Interrupt rejects queued work
that has not started, while Stop cancels it. There is no chunk ID: each
observation advances one private unread cursor and returns canonical execution
facts separately from the raw output. Unread ranges beyond
`niwa-execution-inline-output-limit` (40,000 characters by default) use the
shared newline-aware head-and-tail preview while the retained artifact remains
complete. This leaves room for the log link and status below the 50,000-character
provider limit. An ordinary Bash exit appends `[exit 0, 0.1s]` to the model's
output instead of repeating the command and all the facts. Running and
exceptional receipts keep structured state, including the handle when yielded.
The initiating bash row shows the first command line (truncated to 60 columns),
explicit running, failure, interruption or lost state, and elapsed time. Its
output disclosure starts collapsed while live and stays collapsed on settlement
unless the reader explicitly opened it; expansion shows the exact full command
above the bounded output. Execution ID, working directory, output counts, and
routine exit facts belong in expanded details; truncation remains visible.
Canonical live and terminal output is displayed verbatim, including lines that
resemble a model-facing exit footer or `<bash-execution .../>` envelope. Only a rendered tool
result whose hidden data marks an appended model-facing envelope has that
envelope removed from its expanded body.

Ordinary bash executions publish transient progress after two seconds: at most four
times per second while output arrives, and once a second while the command is
silent, which keeps its whole-second elapsed time current. Quiet updates share
whole-second clock ticks with housekeeping and elapsed metadata. The transition
from an output-driven update to that clock waits 250 ms to 1.25 seconds, preserving
the four-updates-per-second bound. A longer
`niwa-execution-progress-interval` slows both: quiet updates then come at
least that long apart, still on whole-second ticks. Output read while a remote operation binds the editor's timer
list away moves the pending event on the top-level list rather than arming a
second chain of events. Each event refreshes the row; callbacks due
together share a host wakeup. The existing bash row receives the
bounded live output tail and updates its status and elapsed time without
creating another output owner. A missed exit sentinel is noticed within a
second.
These progress updates live only in bounded view state and never create
transcript turns. Events carry the originating data buffer and durable tool-use
ID, so the matching main or agent view is selected directly. A progress or
terminal event replaces only that source-backed bash row. A missing view row
schedules an incremental recovery only when the transcript already contains
its source (or a compound call's source-owning parent). A call that has not yet
entered the transcript keeps its bounded progress cache; normal stream and
tool-boundary projection handle source arrival. Repeated progress does not
rebuild an unchanged transcript in search of an absent source.
Terminal settlement replaces the original row's hidden render-data side channel
in the authoritative transcript with the bounded whole-artifact head-and-tail
preview plus exit, outcome, duration, and omitted-output facts. The provider
scrubber keeps that durable UI state model-hidden, while transcript persistence
keeps it stable across cache turnover and resume. Parallel completion may beat
gptel's insertion of the original row; a bounded data-buffer queue retains that
terminal projection and retries it at tool and final-render boundaries.
Agent data buffers run the final-boundary retry even when no transcript view is
open.

Terminal delivery has one publisher. The yield boundary first reconciles an
already-exited child, so its initiating bash call receives completion instead
of a stale live handle. A yielded terminal result remains owner-pollable for 60
seconds; repeated polls return the same observation without publishing another
terminal event or mailbox message. If a yielded process exits independently,
or the user stops it outside the model tool, root-owned output is queued
synchronously in the root mailbox. A root result from a process that ended on
its own also wakes an idle model: the record carries a runtime-only wake mark,
and after it is saved the harness offers idle work. The wake starts one turn
whose model-facing prompt is fixed ("Background work has reported; its messages
follow. This is not a message from the user."); the view hides that prompt and
the turn's heading and begins with the background notice lines. The result
itself still arrives through the ordinary mailbox delivery (the native
inbox or the Claude Code turn-start batch). A stop by the user or the model
does not wake. A result the model already read, at its next step, through
`execution-io`, or through `execution-stop`, does not wake again, and several
completions while idle start one turn. The wake starts a new request and keeps
sticky Plan. It waits like a queued follow-up (see [view](view.md) for the idle-work order and
holds); a failed save means no wake, and a wake that cannot start leaves the
mail unread for the next turn. After a restart the result is still delivered
but no longer wakes. An agent's own completion goes to its own mailbox
instead. If the agent already answered, a completion that ended on its own
continues that unsettled turn with a fresh request, in either arrival order; see
[agents](agents.md). Completions it never read are published to the spawn parent
as separate `EXECUTION` records alongside its final `RESULT`. Passive
progress/view subscribers cannot acknowledge delivery, and finished records never appear in
live execution listings.

Only commands that actually yielded produce a completion breadcrumb. The
one line names the command and terminal
outcome (completed, failed, stopped, or timed out) and links to the original
bash result; it has no expandable output copy or second metadata summary.
Foreground completions produce none. The durable
presentation identity is the session, owning agent, and execution ID, not
command text, so repeated polls, event retries, and later mailbox delivery do
not create a second breadcrumb, while concurrent identical commands remain
distinct. Recording checks older segments through their breadcrumb identities,
cached by each archive's content identity (published hash or file stat), so a
completion does not reread and parse every archive. The mailbox payload and model-facing
delivery remain unchanged; the
owner's own delivery renders nothing in its transcript, and other receiving
transcripts show a one-line background notice built from
the `EXECUTION`, `MONITOR`, and `MONITOR_TERMINAL` opening-tag attributes (see
[view](view.md)), never from payload text.
`Show result` reveals the source row in the current, archived, or agent
transcript as appropriate, expanding enclosing groups; when that row is
unavailable, a read-only retained-evidence view reports what is available or
explicitly identifies missing evidence. A parent receiving a child's forwarded
`EXECUTION` record shows it as a child-attributed notice alongside the agent
answer.

The view's **background work** panel lists active agents, yielded commands and
Monitors, with an execution's owner when it is not `/root`. A bash row shows
the call's `description` when the model gave one, else the command. Click or
RET expands one item locally, without navigating away from the composer; an
execution shows its bounded output preview. Explicit actions open full output
read-only, show the original conversation entry, or stop the live item.
Inspection never consumes model output. An expanded item remains after
completion until collapsed or replaced; other finished rows leave the panel.
`[Show all N]` expands an overflowing panel in place and `[Manage]` opens the
`/ps` cockpit. The original tool row remains the durable owner of execution
output and status.

Users have a separate session-wide control surface. `/ps`, `[Manage]` and the
session cockpit's `Background work` row open a tabulated list of active agents
and of foreground and yielded executions from every model owner. Execution
rows show kind, state, description or command, canonical owner (`/root` or a
retained agent path), elapsed time, and details: the opaque execution ID, PTY
mode and output bytes. Details include the bounded live tail
and current spool path. The user may send a PTY line, signal Ctrl-C, stop the
process group, or open the spool. `/stop EXECUTION_ID` stops directly; bare
`/stop` stops every live execution in the session. These user controls do not
widen model tool authority: `execution-io`, live status, and
`execution-stop` remain scoped to the calling owner and yielded handles.
Progress and completion refresh the table in place, and terminal rows
disappear instead of becoming tombstones.

Terminal facts preserve the raw exit code and derive a separate `outcome`.
For a final outer pipeline, bash also records `pipeline_exit_codes` and
one-based `pipeline_failed_stages`. A genuine stage failure makes `outcome`
`failure` even when the last stage and raw `exit_code` are zero; a short line
identifies the failed stages and their exit codes in the model's result.
Nonfinal SIGPIPE (141) is benign when a downstream
stage succeeded. Each identifiable stage uses the same expected-status rules
as a simple command, so `grep` no-match and `diff` differences remain ordinary
observations in pipelines.

The snapshot runs after the source returns, without enabling `pipefail` or
installing traps. This preserves `yes | head && echo continued` and caller
shell options. Source that visibly installs traps or runs dynamic shell code
is left untouched, preserving the pipeline context available to user EXIT
traps. Plain parameter arguments (`$x`, `${x}`, `"$@"`) and plain `for` loops
are eligible, including `for f in *.el; do ... "$f" ...; done | tail`.
Variable and loop names must match `[a-z_][a-z0-9_]*`, except `_`; uppercase
and special shell variables are declined because some evaluate arithmetic on
assignment or read. The only special expansions admitted are `"$@"`, `$#`, `$?`.
Nested loops and pipelines inside loop bodies remain ineligible. A loop is one
conservative compound stage, not its last body command.
This does not make those commands read-only or grant execution authority.
Dynamic executable names, command/process substitution, arithmetic, array or
indirect expansions, parameter operators, function definitions, and builtins
that evaluate shell code or variable subscripts remain ineligible. Complex
expansion syntax is declined even when quoted or escaped; `printf` requires a
literal non-option format without `%n`.
EXIT traps installed by startup files or inherited shell functions
are not detected; the appended snapshot can change the `PIPESTATUS` they see.
The proof also declines arithmetic, subscript syntax, variable-targeting or
code-evaluating builtins (including `test`, `[`, `let`, and `declare`), and
`printf -v` or `%n` formats: these can evaluate a subscript taken from the
environment even without visible substitution syntax in the source.
Startup-file namerefs are likewise outside the source proof.
More generally, startup-file variable attributes (including integer attributes)
and shell functions are not inspected. This is conservative source observation,
not a security boundary or a proof about the inherited shell environment.
Explicit `exit`/`exec`, early shell exits, and pipelines hidden inside compound
commands can bypass or collapse the snapshot. Classification requires a sole
syntactic pipeline at the end of the source. Multiple pipelines, including
sequential or conditional lists, make stage identity ambiguous: captured exit
codes remain in the execution facts, but
`pipeline_classification="unavailable"` leaves the shell outcome unchanged.
This is final-pipeline observation, not an audit of every earlier command.
Both local and TRAMP execution explicitly launch bash, independent of the
target's default login shell; a missing bash executable is a launch failure.

Without a classified pipeline, zero is `success`. Exit one is `no-match` for
one proven simple `grep` or `rg` command, `different` for `diff`, and `false`
for `test` or `[`. These outcomes
are successful tool observations rather than execution errors. Exit codes two
and above, non-exit termination, path-qualified executables, and compound,
dangerous, complex, or unsupported analysis fall back to `failure`. Command
output is never prefixed or rewritten to encode the outcome. Model-visible XML
and UI render data consume the same canonical fact snapshot; the XML also
repeats the exact command so parallel same-name calls remain self-identifying.

Analyzer-proven read-only bash calls may overlap within one session. Unknown,
unparsable, and mutating calls use the exclusive lane. Admission is FIFO: once
an exclusive call is waiting, later readers wait behind it, preventing writer
starvation. Main and sub-agent owners share their session's scheduler, while
separate sessions remain independent. A command releases its scheduler lease
when it finishes, aborts, or yields; a yielded operating-system process keeps
running under its original owner and resource boundary without blocking later
admission. Before starting queued work, admission rechecks that a retained agent
owner is still active and settles rejected work without spawning a process.

A remote mutating bash command first acquires or verifies the session's portable
mutation lease and durably arms its unsettled-mutation latch before process
launch is attempted. Yield releases the scheduler lane, so more than one
mutating process can remain armed; one clean settlement cannot clear the latch
while another armed record remains. A post-attempt launch error, transport loss,
or failed lease compare-and-set remains unknown. A later target proof that the recorded process group is dead can clear the
block. A durable latch restored without process identity requires
`niwa-retry-target-readiness` and explicit acknowledgement before mutation
admission reopens.
Non-read-only tools are rejected while the latch is armed without a live
provable writer. Lifecycle teardown gives a final KILL one bounded proof
interval before it decides whether the latch can clear. Process records,
timers, and spools remain transient.

At most 64 managed bash processes may be live in one session. The sixty-fifth
is refused before spawn without evicting existing work. Foreground work remains
owned by its initiating request; yielding detaches it from later request aborts
without changing its session, model owner, or working directory.
Shell-native background operators are rejected because
they would bypass this lifecycle. Remaining descendants are terminated when
the managed shell exits: the captured process group is signalled once and then
force-killed after a single bounded cleanup interval, and the record settles
only after that. Run a service that must outlive its command outside managed
bash.

Execution lifetime follows ownership rather than transcript visibility. Agent
termination synchronously discards only that canonical agent's bash and native
helper children; data-buffer teardown, package uninstall, and Emacs exit do the
same for every child in the session, including queued scheduler work and
process-group descendants. Record-owned teardown also releases helper scratch
directories when normal callbacks are suppressed. Ordinary yielded completion
still uses the captured owner context and never launches an unsolicited model
request. bash, eval, and filesystem helpers all resolve that owner through the
same request-first execution-context resolver.

### Real transport acceptance

`test/test-niwa-execution-remote.el` has opt-in cases for each supported
transport. Set any combination of `NIWA_TEST_SSH_ROOT`,
`NIWA_TEST_DOCKER_ROOT`, and `NIWA_TEST_PODMAN_ROOT` to existing writable
TRAMP directories; authentication and target/container startup remain external
to the suite. Unset transports skip independently.

```bash
NIWA_TEST_SSH_ROOT=/ssh:user@host:/srv/project/ \
NIWA_TEST_DOCKER_ROOT=/docker:container:/workspace/ \
NIWA_TEST_PODMAN_ROOT=/podman:container:/workspace/ \
npx @emacs-eask/cli test ert test/test-niwa-execution-remote.el
```

The loss cases discard this client's transport and refuse reconnection while
the execution settles, so the target keeps running and the outcome is
genuinely unprovable. They require an unknown outcome plus the
mutating-execution block, then reconnect, identity-check the bounded
descendant that survived, and clean its process group.

For a disposable local matrix, the repository provides one OCI target image
used by Docker, Podman, and SSH.  The launcher builds it, starts one container
per runtime, routes SSH through the Docker instance, temporarily installs the
pinned bash tree-sitter grammar when absent, runs the acceptance file, and
removes its containers, grammar, and temporary credentials.  It deliberately
supplies no `--privileged`, capability, or security-profile override; the same
default-run core transport matrix is a CI gate:

```bash
test/run-remote-acceptance.sh
```

## monitor

`monitor` runs a watcher whose repeated stdout lines should reach the root model
as events. For a single eventual result, use bash (for example, an `until` loop)
and let its completion wake the model instead. Both built-ins defer `monitor`
to live eval. It is hidden from retained agents and rejected by the handler
for any owner other than `/root`.

The required arguments are `command` and a non-empty `description`, shown on
every event. `timeout_ms` defaults to 300000 (five minutes) and must be an integer
from 1000 to 3600000. There is no `tty` argument: stdin is closed at launch.
monitor launches directly, like bash, and uses the same shell startup rules.
Any stdout emitted by the selected shell's startup is event output.

After scheduler admission and launch, monitor yields immediately, releasing its
scheduler slot. The initial result contains execution metadata, not a second
copy of stdout. The process continues across model turns under its captured
owner and execution boundary, with its timeout measured from launch. monitor's
deadline does not add a deadline to ordinary bash.

Only stdout becomes events. Native separated stderr joins the retained output
file but never triggers a line event. Local and direct-async launches separate
it through a native stderr pipe. A remote monitor that runs through TRAMP's
shell adapter (no direct-async channel, or a command over its length limit)
cannot use one: that adapter serves `:stderr` through a FIFO on a second
connection, and the cleanup it installs on the process sentinel issues remote
commands from inside whatever command is already running on the host, which
corrupted a concurrent `process-file` result in testing. There a target-side
wrapper appends stderr to a temporary file on the target instead. Result
delivery, which already waits for an idle transport, moves the file into the
output file within the same 64 MiB cap and deletes it; registry cleanup
deletes an uncollected file. On that path stderr joins the output file only
when the monitor ends, after its stdout. Each pipe stage in a watcher must flush
its output; buffering inside the command delays events. Filters should match
failure states as well as success. The harness frames split chunks into lines,
normalizes CRLF, and retains a final partial line on settlement. Each line keeps
up to 2000 characters plus a truncation count. A single 200 ms timer batches
pending lines; a batch holds at most 8 KiB and reports extra lines omitted from
the event body. The output file remains subject to the managed 64 MiB spool cap.

Each framed line of a batch is its own durable `MONITOR` mailbox record bearing
the execution ID and description, with a runtime-only wake mark; omitted lines
are summarized on the last record (`omitted` attribute plus the model-visible
note). Events carry the framed lines (`:monitor-lines`, `:monitor-omitted`) so
consumers never split a payload. It follows the same idle-wake holds
and delivery path as background bash completion above. Event text is tool
output, never a user instruction. More than 100 lines in a rolling 60-second
window, or more than 64 KiB of that monitor's unread mailbox events, stops the
process with termination `flood`.

Settlement cancels pending timers and publishes pending lines as `MONITOR`
records followed by exactly one `MONITOR_TERMINAL` record whose opening tag
carries `event_count`, `termination`, `outcome` and `exit_code` and whose body
is the terminal notice. Natural exit
reports the exit code; expiry says to re-arm explicitly; flooding says to
restart with a tighter filter. These notices wake the idle model. A deliberate
stop through `execution-stop` or the user controls folds pending lines into a
non-waking terminal notice. Teardown discards pending publication instead of
reviving a closed owner.

`sessions://current/executions/` includes live root-owned yielded monitors. `execution-io` with
empty `chars` polls their combined stdout/stderr spool, not just event lines;
ordinary input is rejected. Ctrl-C can signal the process, but does not promise
termination or a non-waking completion. Use `execution-stop` to stop the watcher
with the non-waking stop semantics. Observing a terminal result clears its
pending wake.

The initiating tool row, status zone, and `/ps` identify a monitor as
"Watching" with its description. Details show the event count and fixed expiry
timestamp (unknown until launch), not an elapsed-time ticker. Quiet monitors
skip periodic progress redraws while retaining lost-process detection. A live
monitor holds the sleep inhibitor when sleep inhibition is enabled.

Monitors exist only in the current Emacs runtime. Session teardown, clear, or
close stops them; resume and fork never restart them. Transcript facts remain,
with prior live executions shown as lost. Resume adds a terminal mailbox
notice identifying each lost monitor by execution ID and description. These
notices and saved event mail are read on the next turn; neither starts a
request after restart.

## schedule

`schedule` lets the root conversation wake itself later with a note for its
future self, or run a prompt unattended in new sessions on a
[workspace schedule](#workspace-schedules)
([ADR 0135](adr/0135-wake-sessions-through-schedules.md)). Both built-ins
defer `schedule` through the `util` group. It is hidden from retained agents
and rejected by the handler for any owner other than `/root`; a child agent
asks the root to schedule.

`action` is `create`, `change` or `cancel`. `create` requires `when` and a
non-blank `note` of at most 4,000 characters. `when` is a duration (`20m`,
`1h30m`; units `d`, `h`, `m`, `s`, optionally prefixed by `in`) or a local time
`YYYY-MM-DD HH:MM[:SS]` for one wake-up; an ISO 8601 offset or `Z` selects
another zone. A recurring wake-up takes `every` and a duration of at least a
minute, timed from the previous run, or a 5-field cron expression (minute,
hour, day of month, month, day of week) in local time with values, `*`,
ranges, steps and lists; day of week 7 is Sunday like 0. As in cronie and
Vixie cron, a day field starting with `*` (including `*/2`) is unrestricted,
and when neither day field is, a day matching either fires. Cron names, `L`,
`W` and `?` are rejected. The optional `expires` is a duration or local time and must
be later than the wake-up's first time; a recurring wake-up expires 7 days
after creation by default and an explicit expiry may be at most 30 days away.
`expires` `never` means no expiry, which only a one-shot wake-up may have.
Unparseable timing, an impossible date, a zero duration or sub-minute
interval, a time not in the future, a cron expression that never fires, an
expiry not after the time or beyond the recurring cap, and a 51st pending
wake-up are tool errors. `cancel` removes one wake-up by `id`, pending or
expired. `change` takes a pending wake-up's `id` and only the fields to
change (`when`, `note`, `expires`, `model`, `effort`), checked as at creation;
a new `when` is timed from now, while the 30-day cap still counts from the
wake-up's creation, so changes cannot extend it.
Every result is JSON carrying the affected entry
with `id`, `time` (the next run), `repeat` (`every 20m 00s`, the cron
expression, or null), `note`, `expires` and `status`, plus the current local
time as `now`. Read `sessions://current/schedules/` for wake-ups and
`workspace://schedules/` for workspace jobs.

The same root can [inspect schedules](address-to-resource.md#schedules)
with read, glob and grep. Follow a workspace job's `runs/` link to see
outcomes and available execution sessions. Changes still require `schedule`.

Local times follow one daylight-saving rule for one-shot and cron timing: a
time in an hour the clock skips fires at the first valid minute after the gap
(02:30 on a spring-forward night fires at 03:00), and a time in an hour the
clock repeats fires once, at its first occurrence. Fire times are stored as
absolute seconds, so a later zone change does not move a computed run.

A polling wake-up can run cheaper: `create` also takes an optional `model` (a
tier or `BACKEND:MODEL`, as for `agent-start`) and `effort`. Both are
checked at creation against the model that would run, so an unavailable model
or an unsupported effort is a tool error, never a silent fallback. The result
shows the resolved `BACKEND:MODEL` and effort where they differ from the
session's (a tier such as `fast` is not shown as written). The woken turn
runs on them as a request-local override: the session's saved
selection and preset are untouched, and the next turn
uses the session's model again. A turn answers its unread mail as one request,
so the override applies only when every unread root record is a wake-up asking
for the same model and effort; any other mail in the batch keeps the session's
selection.

When a wake-up comes due, one `WAKE_UP` record enters the root mailbox:
`<agent-message type="WAKE_UP" sender="/root" recipient="/root"
schedule_id="..." scheduled_at="..." fired_at="...">` followed by the note,
with `overdue_by` added when it fired at least a minute late, as after sleep.
A recurring wake-up stays pending after each firing with its next run computed
from the actual firing time, so runs missed during sleep or while the session
was closed arrive as one overdue record, never as a burst.
When that next run would fall after its expiry, the firing records the
wake-up as `expired` at once, freeing its pending slot.
Like a background command's completion it wakes an idle root through the
background-event path, holds for a running turn, pending
decisions, queued or paused follow-ups and recovery blockers (not for an unsent
composer draft), coalesces with
other unread mail, and uses the session’s tool catalog. A
woken turn finishes quietly like other turns the user did not start, so the
The `schedule` prompt directs the model to use [notify](#notify) when the user should
hear the result. A failed wake-up is not quiet: it records the failure and
sends one `failure` notice. On the third consecutive failure, the same notice
says that the recurring wake-up is paused. A successful run or a manual resume
resets the count. If the user starts a turn that reads the wake-up's mail,
that turn's outcome does not count against the wake-up.

Open the background-work cockpit (`/ps`) to inspect a session's wake-ups and
their recent outcomes. Missed repeats appear as a skipped span, not a series
of catch-up turns. An interrupted wake-up is also skipped; neither kind counts
as a failure. A wake-up past expiry is recorded as expired without running a
model. The session retains its 20 most recent terminal entries (expired,
failed or skipped). Use `r` on a paused wake-up to resume it or `k` to cancel
the selected wake-up.

One Emacs-wide timer is armed for the earliest pending wake-up across open root
buffers and closed saved sessions, and re-armed on every create, cancel,
firing, resume and close; nothing polls while idle. A delivery whose mailbox
commit fails keeps the wake-up pending, warns, and retries that session after a
minute. A wake-up of a closed session reopens it without a window, also after an
Emacs restart; the index, startup restore and lease rule are described under
[sessions](sessions.md#session-identity-and-display-names).

### Workspace schedules

`create` with `target` `workspace` makes a workspace schedule. By default
(`mode` `fresh`), each run starts a new session with `note` as its first message.
It also requires a one-line
`name` of at most 80 characters and takes the same `when` forms as a wake-up.
There is no default expiry; an optional `expires` drops runs after it, and
`expires` `never` on a change removes it. The schedule stores a base `preset`.
When omitted, `niwa-unattended-default-preset` selects `niwa-minimal` by
default; setting the option to nil selects `niwa-standard`. This also applies
when enabling the watchdog. Changing the option does not change existing jobs.
The schedule also stores one implementation policy in the strict shape
accepted plans and Goals use: the
exact `BACKEND:MODEL` and effort resolved at creation from `model` and
`effort` (default the session's selection). A workspace holds at most 50 active
or paused schedules, including a change that reactivates a finished or expired
one. The store checks the limit under its lock.
`change` takes the `id` and only the fields to change; a schedule keeps its
timing and next run unless `when` is given, and a change that raced another
one is refused. `cancel` with a workspace schedule's `id` deletes it and its
run history.

The workspace state holds the schedules
(`.niwa/schedules/ID/schedule.eld`) and one record per run
(`runs/SECONDS.eld`, keyed by schedule and scheduled time). Every change is
one target program under a lock on `.niwa/schedules/` that proves the bytes
it read before writing, so Emacs instances sharing the workspace never lose
each other's updates. A firing exclusively creates its run record in the same
program that moves the schedule to its next time: exactly one Emacs fires each
run, and it is recorded before the session starts. A firing records
`expired` past the expiry, `skipped` while the previous run is still working,
and otherwise starts the run. A run open here blocks the next one while
its first request awaits admission or its session is busy. A run open
elsewhere blocks while its first request is unsettled and the lease is
current. An expired lease lets the next firing proceed; it does not prove
the old run failed. When a run starts, the session is
created without a window, its preset, model and effort set to the schedule's
choices, saved, and the prompt submitted as a quiet
`workspace-schedule` turn (annotated when it starts at least a minute late).
Every later turn in the session, such as a wake-up, monitor or Goal turn,
therefore uses those choices too, until someone changes the
selection in that session; global defaults and other sessions are untouched.
The record then holds `launched` and the session id, or `setup-error` with the
error when the session could not start. A one-shot schedule is `finished`
after its run; one whose next run would pass its expiry is `expired`. While a
run's first request is in flight, [notify](#notify) receipts belong to the
schedule, so identical text from consecutive runs is suppressed for 24 hours.

Choose `mode` `bound` to reuse one conversation. Give the owner's saved
`session_id`, or omit it to create and bind a session on the first firing.
Preset, model and effort are used when creating a session; an existing session
keeps its own selection. Each firing delivers `note` as `WAKE_UP` mail at the
next supported boundary, with at most one unread firing per job. The run
history shows `mailed` while the wake is pending and records how the wake turn
settles, or `coalesced` if an earlier wake is still pending. If the turn cannot
start, the run fails but the note stays unread. The next firing retries that
note and counts as a separate attempt. Restart offers only unsettled firings
and never wakes a paused job. An active binding leaves a pin in the session
itself. The Sessions chooser marks it “kept by schedule pin”. Expiry never
removes pins. If an interrupted update leaves one behind, explicitly delete
the session or bind the job to it again and then pause, rebind, or delete the
job.

Do not share an absolute `niwa-sessions-directory` between independent
workspace copies that include the same `.niwa/workspace-id` and schedule
store. Their copied jobs share pin keys, so deleting or unbinding a copied job
can release the original's pin. A workspace rename or accessing the same
checkout over TRAMP does not create independent copies.

Unread mail prevents cleanup even after a job is paused or cancelled. An
unreadable or unwritable target holds the firing
for retry; confirmed deletion pauses the job. See the reason in Standing jobs
or schedule results. Restore the target or `change` the `session_id`, then
resume a paused job from Standing jobs. Resume refuses a target that cannot
be pinned. A hold never starts a replacement.
A job's mode is fixed at creation.

A run is unattended and uses the deployment’s normal tool access.

Use `M-x niwa-schedules-list-open` (Standing jobs in the workspace menu)
to see the cadence, run time, expiry, status and delivery mode. A one-time job shows its
scheduled time once; a repeating job shows its next run when one is scheduled.
Cron rules with a fixed time and `*` in both the day-of-month and month fields
also show their configured host hour, even when paused or expired.
Dates and times use Emacs's local zone. Open a row for its history: each run
shows when it fired, the outcome, and a link to the run session if one was
created. `notified` means the run issued a failure notice or a non-duplicate
`notify`; it is not a delivery receipt from a desktop or phone. A duplicate
`notify` alone leaves the run `quiet`. `p` pauses, `r` resumes, and `d` asks
before deleting the schedule and its history. The idle cleanup sweep after
session activity removes settled run records older than `niwa-session-max-age-days`
(default 30; `nil` disables expiry). It keeps unsettled runs and the records
needed to decide whether the next run would overlap. Removing a history
record does not delete its saved session.

Standing jobs also lists **Session wake-ups**, grouped by session, including
closed sessions in this workspace. These read-only rows show the note and
its actual due time. Unlike a bound workspace job, a session wake-up is owned
by the session that set it. Restoring the pending index doesn't open the
session to list it.
The session heading shows its latest confirmed late delivery and the host-local
date and time, even if nothing else is pending. This notice survives restart
and drops off on the first open or refresh 24 hours after delivery. The session
history is unchanged.

A failed launch or first request records `failed` with the error and issues
one failure notice. After a restart, an unfinished run is marked failed only
if its holder is known to be dead (including after a reboot of the same
machine) or its session lease was released without a reserved transfer.
If a run was claimed but never launched, the next firing can mark that
claim `skipped`: the former claimant can no longer submit it. Cancelling
a run while its request awaits admission also records `skipped`, not a failure.
The third consecutive failure pauses an active recurring job and says so in
that same notice. A successful run resets the count; skipped runs do not
change it. Resuming clears the count and the pause reason.

### Workspace watchdog

`M-x niwa-watchdog` enables one bound **Watchdog** job for this workspace. It
is off by default. Before offering models, Niwa checks that the unattended
preset can reach `read`, `apply-patch`, `agent-start`, `wait-for-mail`,
`send-message`, `interrupt-turn` and `notify` natively or via Eval. Both
built-ins qualify. The check uses inherited declarations and default extras,
not the current chat's additions or preset hooks. It grants no tools and
does not override restrictions at execution time.
Choose its model at enable time; if available, an alternate
provider from the launch menu is recommended, not required. Set
`niwa-watchdog-recommend-other-provider` to nil to default to the fast tier instead.
Run the command again, delete the job in Standing jobs, or use `schedule(cancel)`
to discard queued ticks and stop its active local tick. Owner-started turns and
the saved session are left intact.

The job appears in Standing jobs. It skips a quiet workspace rather than
starting a model turn. By default it checks unattended `delegate`, workspace
schedule and Inbox tasks, plus infrastructure errors in the workspace chat.
An unreadable saved chat outcome holds the check for retry rather than
counting as quiet. A queued tick held by an unreadable job does not block
other eligible mail for the same session.
Set `niwa-watchdog-scope` to `workspace` before enabling to watch other roots
too; user turns are still protected. The activity window also applies after
owner steering is consumed or an accepted follow-up is withdrawn.
`niwa-watchdog-interval` defaults to
`every 15m` and `niwa-watchdog-window` to 1800 seconds.

For stalled work it can nudge by mail, interrupt with a recorded reason,
then notify you and leave it alone until its state changes. The watchdog does
not reassign work: an interrupted `delegate` task goes back to the workspace
chat for that decision. Work awaiting user input or recovery is not woken
past the normal holds. The watchdog job itself keeps trying through provider
failures and issues one failure notice until a run succeeds.

## inbox

`inbox` changes routing, not assignments or reply permission. Use the exact
`workspace://inbox/CONNECTION/threads/ID` link from a stored thread or Router
offer as `thread`. A complete ordinary thread read can suggest applicable
actions and input limits for a
native or live eval call. Reading is optional; Niwa checks access and thread
state at execution. The tool is unavailable to child agents and in Plan.

- `bind`: the owner's workspace chat or current Router can attach an existing
  `task_session` to an unbound thread. Use `delegate start` for a new task.
- `hand_back`: the responsible task passes the current `binding.generation`
  as `generation` and a short reason in `text`. Workspace chat gets the
  reason. A stale generation cannot release a replacement binding.
- `subscribe` and `unsubscribe`: a root can change its own
  [read-only subscription](workspace-providers.md#read-and-reply-authority)
  without being a delegated task. Only the current Router can subscribe a
  different session via `task_session`. After a crash an observer may see an
  event twice.

## delegate

`delegate` hands work from the owner's stable workspace chat to an independent
root session and brings back one addressed report.  Open the chat with
`M-x niwa-coordination-workspace-chat` (it is created once and keeps its
address); `M-x niwa-coordination-status` lists requests with buttons that open
the same live chat and task roots.

The slice-1 acceptance contract is:

> Only the owner can open or steer workspace chat. Niwa sends a worker the
> assignment and deliberately shared context, not a copy of that chat. However,
> the worker’s existing tools may let it read saved workspace history. Anything
> it can read may influence its answers.

Direct bearer shares are the exception to "only the owner", by design.  A view
link shows the chat's earlier discussion and future reports and can neither steer
nor launch.  A full link queues prompts and launches tasks from the owner's
configured menu. An owner link is the owner only when it authenticated as one.
`/collab` and the share panel warn what access forwarding a link grants. Once
work is admitted, the sender does not change the tools available to the turn.

**Who has it.** Assignments and reports are limited to the workspace chat
and its delegated tasks, and fail closed if the coordination record is
unreadable. The tool is unavailable to child agents. Find stored threads at
`workspace://inbox/`. For a new task, pass the returned link as `thread`,
for example `workspace://inbox/forge/threads/issue%3A7`. Only a threadless
Router offer takes `connection` and `event_ref` instead. For follow-ups,
use `task_session` alone as the destination. Use [inbox](#inbox) for routing
and subscriptions.

**start** resolves new launches through `niwa-launch-resolve` (`niwa-launch-policy.el`).
`niwa-launch-menu` lists the `BACKEND:MODEL` labels the owner allows per preset.
With an explicit menu, the requested preset or `niwa-launch-default-preset`
must be on that menu. Without a menu, a configured task default or hosted
profile allows only the effective task and worker providers on
`niwa-launch-default-preset` (or `niwa-minimal` if unset). Without either
source of allowed providers, Niwa refuses the launch.
Niwa applies the destination preset in a fresh buffer, independent of the requester, and rejects unavailable providers without creating a session or sending mail.
A follow-up uses `task_session` to address a task this session launched that owes no report.
It keeps its own setup; if the saved model disappeared, the assignment fails rather than going to a fallback model.

**report** addresses the requester on the task's open request, not a caller-supplied route.
`progress` updates the record silently.
`blocked` requires an open question.
A new or changed blocker notifies the live requester without closing the request.
`ready`, `failed` and `dropped` close the question and send a final report.
Read `workspace://requests/` to inspect shared assignments and reports without sending anything.

**Storage and delivery.**
Requests and reports survive closing and reopening as mail (`request:ID`, `report:ID`) in the recipient's durable root mailbox.
The protected `.niwa/state/coordination.eld` stores the route, launch details and status, plus the assignment or report body while delivery is pending.
Agents can read it but not edit it.
Reopening the requester replays unfinished deliveries:

- For `launching` and `delivering`, committed mail or a receipt confirms delivery (`awaiting` for an assignment, `delivered` for a report).
  Otherwise replay retries the saved body with the original mail ID when it can access the recipient.
  An unresolved `unknown` status blocks `/clear`; inspect the task session rather than duplicating the request.
- `reported` means the report is saved but not delivered, for example after a failed mailbox commit.
  Replay retries it; a deleted requester or one outside this workspace instead leaves the report `undeliverable`.

A report addressed to a closed requester waits unread without starting an unattended turn.
Opening workspace chat through `niwa-coordination-chat`, the status buttons or an owner lobby link offers the turn; other resume routes leave the report for the next prompt.

**`/clear`** in the workspace chat refuses while any request is `launching`,
`awaiting`, `reported`, `delivering` or `unknown`.  The refusal lists the tasks
in `*niwa tasks*` beside the chat with buttons that open them, without touching
the draft, point or window of the chat.  After a confirmed receipt `/clear`
works and the chat keeps its address.  Session start runs the named hook
`niwa-coordination--on-session-start`, which does nothing in a workspace that
never delegated.

**Lobby.**  The owner chat and delegated tasks are listed and opened only on an
owner link.  View and full links neither list them nor open a guessed id, and an
unreadable record hides every session from them.

**Admission.** The host rechecks admission before a queued prompt starts.
Attribution records where input came from; it does not set a tool ceiling.
See [Tool execution and access](permissions.md).

**Handoff and access.** The workspace is not a confidentiality boundary
between the owner and a worker. Delegation does not authorize an external post.
Controlled gptel and ACP
fixtures show that Niwa does not automatically include the owner's private
marker in the handoff.  A separate synthetic fixture shows that ordinary
workspace reads can recover a marker from saved input history and session
metadata.  That is an accepted limitation, not an isolation test.  Delegate
does not publish replies.

## eval execution scope

Use live eval for editor state or to compose Niwa tools. Use batch eval for
separate Lisp computation and bash for shell commands. Neither eval mode is
sandboxed. See [eval process and state](tools/execution.md#eval-process-and-state).
