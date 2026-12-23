# System reminders

System reminders are model-visible guidance injected into the request
stream as `<system-reminder>` blocks. `niwa-reminders.el` owns the
reminder struct, firing policy, session and agent scoped reminder
lists, the staging seam other modules deliver through, request-time
injection, and the hidden injection record the view renders. The base
system prompt teaches the model that these blocks are system context,
not user text or tool output.

Contextual reminders remain a valid delivery mechanism; neither their count nor
raw specialist-tool usage establishes whether guidance improved a task.

Keep reminder bodies specific to the firing state. Stable task and tool policy
belongs in its prompt component or tool contract, not another recurring copy.
Plan guidance includes authority limits and the proposal skeleton on its first
delivery, then references the retained contract and the recoverable
[Plan manual](plan-mode.md#proposal-guidance). The task nudge supplies stale task rows and ownership recovery,
leaving `task-write` field/status syntax to that tool's contract.

## Delivery and history

Deliver reminders only when their firing policy establishes relevance. Once
actually delivered, retain their complete content at that point in conversation
history until compaction removes the corresponding prefix. Later state changes
arrive as new context; old state descriptions do not override current settings.

Retention consumes historical context and local storage; sparse firing,
deduplication, and compaction control that cost. The rationale and prior delivery
behavior are recorded in [ADR 0115](adr/0115-retain-delivered-conversation-fragments.md).

Staged entries and turn events share this delivery contract. Unsent events remain
owner-bound and transient; cancellation must not manufacture delivered history.
Position-bound text such as read truncation notices, the `/btw` interruption
boundary and compaction summaries remains ordinary durable transcript content.

## Reminder flow

```mermaid
flowchart TD
    A[Session, agent, or runtime event] --> B[Evaluate reminder policy]
    B --> C{Should fire now?}
    C -- No --> D[Keep or throttle reminder]
    C -- Yes --> E[Stage typed entry or queue turn event]
    E --> F[Coalesce at the next WAIT]
    F --> G[Inject guidance, then the optional meter]
    G --> H[Write hidden injection record into the transcript]
```

Staged reminders travel as typed entries `(:type SYM :body STRING)`;
wrapping into `<system-reminder>` blocks happens once at injection, except
for the standalone [context meter](#context-meter).
At WAIT, one-shot events and ordinary changes follow the actual user message or
complete tool results. On a rebuild, current state instead precedes dialogue;
the durable record always stays at the delivery boundary. Neither placement
splits a tool call from its result. Observations produced while tools run are buffer-local and
bound to the active root request or retained-agent invocation.
Repeated observations with the same key coalesce and are injected at
the next WAIT owned by that same turn. They are discarded when the
owner changes and are never carried into the next user turn.
The compaction provider-dispatch wrapper is the final injection seam:
continuation auto-compaction may rebuild the realized payload first,
then reminders are injected, recorded, and committed against the
payload that is actually dispatched.

### Staging seams

- `niwa-reminders-stage-entry` appends one typed entry (plus an
  optional deferred commit) to the request's fsm info. Callable from
  any prompt transform and from WAIT-time handlers that run before the
  final provider dispatch: mentions (depth -90) and skills-input (-89) stage before
  the reminders transform (-80) collects session reminders;
  auto-compaction (-70) and the steering WAIT handler stage after.
- `niwa-reminders-stage-commit` defers a commit thunk alone, for
  consumable state whose payload rides the prompt text or the staged
  entries of the same request.
- `niwa-reminders-queue-turn-event` queues an owner-bound,
  key-coalesced observation for the current turn, delivered at the
  next WAIT after the tool results.
- `niwa-session-enqueue-pending-reminder` appends to the session's
  transient pending FIFO, consumed by the `pending-events` reminder on
  the next request. Survives a request boundary but not a restart.

### Commits

Consuming a reminder is a separate step from staging it. A content
function returns either its body or a `:body`/`:commit` plist. A nil `:body`
stages only the commit, for a silent acknowledgement of context already in the
prompt. Pending-event consumption, observed dates, external-change snapshots,
turn events, mention deduplication, and reminder firing marks commit only after
the final provider-bound payload exists at WAIT. A request that fails before
injection keeps that state eligible for a later attempt.

Hook context has two entry paths. Composer preparation consumes accepted hook
context when its user turn is committed to the transcript; a later dispatch
failure cannot redeliver text already stored there. Context still pending when
the prompt transform runs is reserved into that request's prompt text. Its WAIT
commit clears the reservation, and request teardown returns an uncommitted
reservation to the pending list. See [hook lifecycle integration](hooks.md#lifecycle-integration).

A trigger that mutates state has no commit channel, so a reminder
whose trigger consumes still reports once per attempt rather than once
per delivery.

When deciding whether to send a context update, both engines skip a first
empty observation for types including workspace-config, goal-policy,
active-goal, memory, and journal. If the recipient still has a previous
observation of that type, a later empty state sends "None currently
available or active." to supersede it
(`niwa-context-delivery-unchanged-p`).

At Roland's request for cache stability and engine parity, Claude delivers
the same selected observations as gptel through conversation reminders, before
dialogue on a fresh native ID, rather than rebuilding its native system prompt.
The Claude engine collects configured reminders once at prompt submission,
using the same session or invocation context and firing policy as gptel. Pending
root hook context joins that delivery. Like gptel's dispatch, root startup first
prepares `edited-file` diffs as helper processes, so an external edit reaches
the prompt with its diff rather than as a bare change notice; cancellation stops
a pending preparation. Mid-turn turn events, changed selected
observations, changed active direct children and mail ride native tool-batch hooks, and
native compaction restores current guidance. Exact SDK receipt, not submission,
commits firing marks, including silent commits, and consumes only captured
pending events and hook context; later arrivals stay pending. Receipt
boundaries, the hook size limit and continuation prompts are described in
[native context delivery](sessions.md#native-context-delivery). Local transcript
estimates do not produce context-pressure reminders for externally owned model
history.

Reminder eligibility is evaluated from current session state; delivered
observations remain historical context rather than current authority. Root and retained-agent queues
remain isolated.

## The injection record

Every delivery writes one trusted hidden record (`:type injected-reminders`,
phase `turn-start` or `mid-turn`) containing each entry's type and complete
body: a gptel injection when its payload is realized, a Claude delivery only on
exact SDK receipt. Claude records carry `:native`, the receiving resumable
conversation ID, so later adapter starts compare observations only against what
that conversation actually received. Isolated deliveries have no such ID and
cannot acknowledge observations for another conversation. All recorded
observation bodies travel on the wire as reminders, including the first turn;
native compaction restores every current observation. Bodies are not truncated:
the record supplies reconstruction as well as inspection. Missing insertion
markers or recording failures prevent
committing delivery; injection failures retain pending state. A Claude record
states delivered guidance, not that a gptel payload exists; mail delivered in
the same batch follows it as ordinary mailbox blocks. The Claude wire
correlation marker (`<!-- niwa-delivery:... -->`) never enters the
transcript, so the view, excerpts and engine transfer never see it.

The encoded record stays out of provider text. `niwa-history.el` decodes it
into provider messages during prompt preparation. In a live gptel conversation,
`:state-prefix` identifies the admitted snapshot; subsequent updates replay at
their delivery positions only when the trusted receipt chain, provider,
model, cache mode and serialized prior messages (including instructions)
still match. A changed history or cold rebuild renders one new snapshot
instead. Quoted reminders are dialogue, never evidence of delivery.
Summary evidence, preserved tails and native excerpts exclude typed state,
not events in the same record or quoted lookalikes. Local token estimates
count decoded guidance instead of encoded metadata. The record remains
excluded from collaboration projection and persists through session segments.

The view renders it as one grouped collapsed row -- `◇ N system
reminders (labels…)` -- above the user turn for turn-start injections
and inline in the assistant turn for mid-turn injections, expanding to
per-entry bodies. An injection of only the `context-meter` renders no row, since the
meter rides every turn; with other reminders the row stays and lists the meter.
The hidden record remains in the transcript and the model still receives the
meter. Inline `<system-reminder>` text (fork disclosures and the btw boundary) keeps the single-block
`◇ System reminder (N lines)` row.

## Agent requests

Agent invocations carry their own reminder roster (configured reminders and
max-turns warning), cloned at spawn. `niwa-reminders--agent-transform` runs in every agent
request's transform list and collects that roster with the invocation
as firing context; delivery, commits, and the injection record ride
the shared WAIT injector. The max-turns warning is instead evaluated at
every agent WAIT, where each model sample is counted, so it fires inside
long tool loops ([Agents](agents.md)). Turn events queue against the
invocation as owner exactly as on the root path.

On gptel, replay includes only the agent's own hidden reminder deliveries.
If the agent's task boundary is missing, none of those records can be
attributed to it. Ordinary inherited dialogue and tool results still replay.

Claude children use the same warning and final-sample producers at native
sample boundaries; see [Agents](agents.md) for their sample accounting.

## Implemented reminders

### Session workflow guidance (evaluated from current state)

- **Plan-mode workflow:** the first delivered `plan-mode` reminder
  describes read-only project inspection, unavailable eval, session-only
  apply-patch in standalone/sticky Plan, including note conversations.
  It retains exploration-first behavior,
  replacement semantics, exact proposal tags, and the preferred
  proposal shape. Subsequent turns, including continuation after compaction,
  use a one-line reference with exact tags and a recovery pointer to
  [Proposal guidance](plan-mode.md#proposal-guidance). A new sticky Plan episode
  rearms the template; feedback does not.
- **Fork provenance:** the sparse (interval 20) `fork-provenance`
  reminder regenerates a fork's provenance from durable session slots
  via `niwa-session-fork-provenance-body`: source session and, for
  worktree forks, worktree directory, branch, and base commit. The
  one-time worktree restore report (restored count, unrestored files,
  external shared paths, dropped state) is enqueued on the pending
  FIFO at fork time and delivered on the child's first request; the
  FIFO is transient, so a restart before that request drops the report
  detail while the provenance reminder keeps the durable facts.
- **Plan-file reference:** the one-shot `plan-reference` reminder
  surfaces bounded contents of the approved plan on later turns when
  it may still be relevant. Main-session compaction resets its fired
  mark (`niwa-reminders-rearm-plan-reference`), because the summarized
  prefix may have carried both its earlier delivery and the
  implementation prompt's full plan text; the reference then re-fires
  once with the plan address. The trigger suppresses it when an active Goal
  carries that exact accepted-plan reference, because the Goal's retained current-context
  delivery supplies the binding plan address. A Goal with
  no plan or a different plan does not suppress it. Standalone Plan Direct
  handoff does not use this reminder. Native Claude compaction restores an
  eligible reference immediately through the same producer; it does not wait
  for the next user prompt.
- **Plan verification:** `verification-suggestion` fires at most once every ten
  turns, only for an accepted plan with explicit pending verification. Ordinary
  Plan handoff does not set this flag. Editing multiple files does not trigger it.

Read-only role and report contracts live in the frozen agent prompt, restored
for every request even when the transcript is compacted. They are not repeated
as reminders. Explicitly configured role reminders retain their own lifetimes.

The retained specialist listing names callable specialists when enabled. It
updates only on change. Read `tools://` and follow a link for the current
contract and route. No generic availability reminder repeats each turn.

With the `tools` component, **Agent Choices** is a separate retained observation
when agent-start is callable natively or via live eval. It matches `tools://agent-start`
on first availability, replaces the whole list on change (including removals),
and returns after context loss. Losing access clears previously delivered
choices; an empty role list still allows general-purpose delegation.

Ordinary read/grep calls and open editor buffers do not trigger navigation
workflow advice; a registered tool alone does not establish that its backend
works for a particular file.

### Working context

Model-directed context is the default (`niwa-compaction` is `t`). Set the
option to `legacy` for automatic summaries instead. When available, live `eval` can use
`(niwa-context-buffer)` to edit a temporary Org copy of the conversation
through the last dispatch, even on the first tool call. It includes the current
question, reasoning available to Niwa, complete tool batches and deliveries
such as mail and meter readings. It excludes the system prompt, current state
and unfinished work. `(niwa-context-buffer t)` returns read-only originals in
the active segment, including previously omitted passages. Both copies expire
after that Eval. The editor requires live Eval in the filtered request. Plan
mode and segments with isolated shared-item turns do not get it.

Following [Freehand's prompt](https://github.com/microsoft/FreeHand/blob/f0e2395f46d07c3b55b51c285fd200db9df9979c/src/freehand/prompt.md),
eligible roots and retained agents get the `context-management` component
once in their system prompt, not as a recurring editor reminder. It explains
how to edit the conversation with live Eval, that the model must keep it
below its limit, and how the harness reports usage. All engines share one
text. It leaves out the automatic fallbacks, so that models do not wait for
them.

At launch a retained agent needs its own persisted task boundary, live Eval
in its effective roster and an editable transcript. Niwa checks the child,
not the delegator, even for default roles and skill forks. It freezes the
result, including whether `niwa-compaction` was `t` and so whether the prompt
carries the `context-management` section, for the agent's lifetime. Changing
the option later neither gives a running or resumed agent the editor and meter
nor takes them away; agents launched before the setting existed stay ineligible.
Roots follow the live option. On gptel, only known `input` or `messages`
providers qualify at launch. Dispatch still checks the actual payload and
filtered tools. This option grants no tools: agents without live Eval or
with unsupported payloads get neither the editor nor a fresh meter reading.

On Claude Code, edits can start a [fresh native conversation](compaction.md#working-selection-on-claude-code)
with selected text evidence. Native compaction can still occur.

On gptel, only `input` and `messages` support editing, not Gemini's `contents`.
Unchanged parts keep their roles once. Rewriting, splitting or duplicating a
part produces literal assistant notes, not new tools or user instructions. A successful edit affects the next request, not the
displayed conversation. After acceptance, a read without a demonstrably
retained result can return the file again. See [ADR 0142](adr/0142-edit-the-working-selection.md)
for the receipt and recovery rules.

Turning off editing does not restore omitted text. Both engines honor the
saved selection on rebuild. If the source changed or a region or topic
excludes part of it, Niwa stops rather than sending unselected history.
Retry from the full transcript without a region or branch, restore the
original transcript, or clear the conversation.

When the edit's replacement request is acknowledged and succeeds, a collapsed
row at the edit shows its effect: `✂ context edited · request ~331k → ~92k
tokens`. Claude Code adds
`· fresh Claude conversation`. Expand the row for kept and removed parts,
new notes and the measured input for that request, when available. Older
rows still report the size of the editable exchanges, not the request.

On gptel the estimates compare the previous selection and reminder chain
with the edited selection and consolidated state. Both include the same
new work, instructions, schemas, media accounting and staged deliveries.
Claude's before estimate starts at the last matching SDK input and adds
new work. The after estimate counts the assembled prompt, images and known
system and tool overhead, not hidden SDK instructions. Missing usage is
`unknown`. Measured input is the successful attempt's own, including cache
reads and writes, not output or usage totalled across retries.

An edit that does not apply shows `✂ context edit not applied: <reason>`.
A summary, failed request or unsent replacement gets no success row. On
Claude the row appears with the replacement's first usage sample, before its
reply, and stays if that reply later fails. The selection itself survives a failed replacement: a successful
Retry of that replacement still shows the row, a later fresh conversation
seeded from the selection does not. The row is a hidden `working-context-edit`
audit record: it survives save and reload and is never sent to a provider.

On gptel a request over the limit gets one automatic summary as a last resort.
The [dispatcher](compaction.md#user-model) runs it once before refusing, because the model cannot edit a request that has not been sent.
A switch to a model with a smaller window instead lets the current model
[trim first](compaction.md#user-model) when its context does not fit.

### Context meter

With the default `niwa-compaction` of `t`, chats send meter reminders to
models. The browser's read-only [Usage view](collaboration.md) also works
without reminders. Other chats load cached rates without fetching them
until an owner opens Usage.
Each engine shows its own compaction boundary. On gptel the denominator
is the usable input limit that Niwa's request size check enforces
(window minus response reserve). The reminder uses the incoming request's
captured backend, model and response reserve, including Plan or skill overrides
on a Claude-default chat. For an undeclared window the gate uses
`niwa-model-context-limit` or, if unset, 128,000 tokens before the reserve.
The first request has no reading. Subsequent gptel requests, including tool
continuations, end with a meter based on [Freehand's status line](https://github.com/microsoft/FreeHand/blob/f0e2395f46d07c3b55b51c285fd200db9df9979c/src/freehand/runtime/agent.py#L1703-L1712):

```
[harness] turn 2 | context 3,000 / 272,000 tokens (67% cached) | total in 53,000 (cached 2,000) out 200 | $0.42 | 2.3 min elapsed
```

Responses gets a separate developer message; Chat Completions gets plain
user text. The footer follows complete tool results and other reminders.
Each eligible agent has its own counters. An idle agent's next follow-up
can show its last reading without advancing the root meter. Reopening a saved
conversation replays its retained footers but starts new counters.

`turn` counts model responses in that conversation, not user prompts. `context`
reports its previous input including cache hits, not output or a forecast. A shorter
prompt therefore shows up one request later. On gptel, missing input reads as zero.

On both engines, `(67% cached)` means the last request read 2,000 of its
3,000 input tokens from cache. Input includes cache reads and writes.
Unlike the cumulative `total in` and `cached` counts, this share shows a
recent cache miss. A known zero shows `0%`; only a full hit shows `100%`.
The percentage is omitted if reads are unknown or input is unknown or zero.

Compaction summaries add to totals without advancing the turn or changing the
reading. The admission estimate is independent. Elapsed time starts at the first request.

Claude Code delivers the latest measured reading as a reminder at prompt
submission or a tool-batch hook. Only a receipt marks it delivered. It counts
top-level SDK samples and uses their input, cache creation and cache reads.
In a live chat, repeated sample IDs in the same native session update the
current prompt's counters but cannot count again on a later prompt. Another
native session has its own IDs. Reported final prompt totals still apply.
The denominator is Claude's resolved automatic compaction threshold, not
model capacity (`usage_update.size`). The adapter's `used` includes output
and can be a placeholder after compaction. Neither value sets the meter.
Keep the latest validated [policy read](compaction.md#working-selection-on-claude-code)
for the exact SDK model and `[1m]` selector across samples, queries and sessions.
Another Emacs learns a changed limit from its own next validated reading or
from the saved file on its next cold start, not from live file updates.
A switch uses Claude's acknowledged model, resolving pinned aliases before lookup.
Until the first such reading, use the model's window from the cached models.dev
catalog minus the 33,000-token reserve, or `/ unknown` for an unlisted model.
This stopgap can exceed Claude's real limit. If five samples of one query pass
without a policy read, Niwa warns once that the limit is only an estimate.
Native compaction or a fresh conversation also retires the input reading
until another sample, without resetting totals.
Missing input counters suppress the reading; incomplete totals and unavailable
prices are omitted. Isolated turns do not participate.

The `| $0.42 |` field estimates cumulative **API-equivalent cost in USD**,
not subscription spend or a live time-of-day tariff. Codex and OpenAI use
OpenAI rates. Claude Code and the Anthropic API use Anthropic rates. For a
Claude Code alias such as `opus` or `sonnet`, only the actual model ID on
each SDK sample determines its price. Cache creation uses the write rate;
cache hits use the read rate. A single context tier applies to the whole
call above its threshold. One call without complete usage or a matching
rate hides the dollar total for the rest of the conversation. This also
applies when Claude's final prompt totals differ from the priced samples.

Opening a metered chat loads `meter-pricing.eld` under `niwa-user-dir`.
If missing or older than `niwa-context-meter-pricing-max-age-days` (default
1), Niwa fetches the public [models.dev catalog](https://models.dev/api.json)
asynchronously and saves only model IDs, token prices and context windows. No prompt or usage
data goes to models.dev. Requests never wait for prices. Old rates stay in use until a refresh succeeds. A failed refresh,
including a catalog without usable rates for both providers, warns once and
keeps the previous file and rates. If both providers supply usable prices
but a listed model lacks an input or output rate, Niwa keeps that model's
entire previous price, including cache rates and context tiers. Models removed
from the catalog or using unsupported tiers become unpriced. Without a usable
cache, missing prices remain unknown. There is no manual
refresh: opening another chat retries.

For benchmarks, a nonempty buffer-local `niwa-context-meter-pricing` replaces
automatic pricing. Supply `(BACKEND MODEL COST)` rows for the exact gptel
backend objects and model symbols, including the summary route, or use
`claude-code` and the SDK model ID string. Use each model's `cost` object
from one pinned snapshot, decoded as a plist. `niwa-context-meter-cost`
prices normalized usage for both engines and offline scoring. Reads are
separate; writes are a subset of normalized input.

### Changing prompt observations

Named workspace guidance, environment/date, memory indexes, compact skill
catalogs, resource availability and active Goal facts are separate from the stable
system prefix. An update names only the entries or lines that changed when a
short note suffices. Otherwise it replaces that section in full. An explicit
clear withdraws the section; an unavailable notice does not.
Unchanged sections remain in retained history. Delivery is checked against actual
selected history; missing current observations can be redelivered after compaction,
filtering or restore. Both built-ins deliver `context-memory` automatically.
See [memory prompt inclusion](memory-curated.md#prompt-inclusion-and-delivery)
for index availability and role selection. Explicitly configured custom date
reminders remain available. See
[retained instruction context](architecture.md#retained-instruction-context).

Standard also delivers `context-skills`: available names and short descriptions,
not skill bodies. Changes to the visible catalog refresh just that section.
Minimal keeps [skill discovery](skills.md#catalog-delivery) on demand. Neither
selection changes explicit invocation rules.

### Runtime status and event reminders

- **Long-running work:** at the next model sample after each full
  `niwa-long-running-work-interval` since yield (default 15 minutes), a
  running bash or batch eval job shows its age rounded down to that step.
  Each conversation sees up to five of its own jobs. Unchanged listings
  stay in history; finishing the last listed job clears the observation
  when none remain. No timer, poll or wake is scheduled.
- **Task nudge:** when open session work has not been written for the stale
  interval (eight turns by default), the root receives task summaries
  with full owner paths. The reminder distinguishes retained children's tasks
  from root's own work and asks root to reconcile their RESULT or follow up
  before changing status. It fires at most once per stale interval, including
  when multiple requests collect reminders at the same turn count. Successful
  child settlement closes that child's open work; failed/interrupted turns
  leave it open for recovery.
- **Goal budget:** every Goal charge (root settlement or agent progress)
  reports each newly crossed 50%, 80%, or 100% threshold once, as a turn
  event for a still-running root turn or a pending reminder otherwise;
  budget changes queue one event with old and new limits. At each root
  tool-result boundary the pipeline also checks known in-flight usage and
  queues newly crossed thresholds as turn events delivered at the same WAIT;
  the fsm guard suppresses the settlement duplicate. Agents charged to the
  Goal receive a notice of the highest threshold reached at their next WAIT
  ([Goals](goals.md#token-budget)).
- **Mention expansions:** `@ref`/`@file`/`@mcp`/`@agent` contents and
  rejection notices are staged entries (typed by mention key).
  Deduplication commits only once the payload exists, so a cancelled
  request never marks content as shown.
- **Skill attachments:** inline user `$skill` bodies and recursively required
  authored `!$skill` bodies reuse staged entries of type `skill-attachment`.
  Required contributions are flattened dependency first into the same pending
  collection; no new reminder type or late hidden reminder path is used. The
  corresponding attachment placeholder stays in the prompt or parent body.
- **Compact file-reference:** manual compaction enqueues pending-FIFO
  reminders for file references whose contents were not retained; auto
  compaction stages a `compact-file-references` entry on the in-flight
  fsm instead, delivered at its next WAIT. Native Claude compaction has no
  gptel request to stage on and enqueues the pending-FIFO reminder.
- **Path-scoped workspace instructions:** a successful `read` below
  the session working directory queues changed `AGENTS.md` and
  `AGENTS.local.md` files as turn events, ordered broad to narrow and
  deduplicated by owner, path, and content. Delivery is acknowledged only at
  payload injection or exact native SDK receipt, so cancellation leaves the
  guidance eligible for retry. Each note conversation owns its session's hashes;
  another chat cannot suppress its guidance. Isolated item questions learn paths
  only for that request. Learned local paths are canonical (`file-truename`);
  remote paths keep their expanded form, so recovery never connects. Fork and
  rewind recover paths from retained deliveries under the canonical working
  directory or an earlier checkout, so a symlinked directory keeps its scopes.
  Saving a local session records its canonical working directory while it is
  knowable. Reopening a relocated checkout records the old working directory,
  stored and canonical (saved, or resolved if still present), as an earlier
  checkout and maps learned paths through it, even after a symlinked checkout
  and its link are gone.
  Save As carries learned paths but not acknowledgements. An unreadable path
  stops dispatch with a visible error, not a withdrawal. Local compaction, rewind, and
  cold resume reset the relevant local-history delivery acknowledgements.
  Native conversations keep their learned scopes across reopening; prompts
  re-send only changed instructions, and native compaction restores all of
  them ([native context delivery](sessions.md#native-context-delivery)).
  This post-read discovery helps subsequent model decisions: it is not an edit
  gate and cannot affect another tool already scheduled in the same batch.
  The shared task policy therefore still requires inspecting applicable project
  guidance before changing code. Resource reads such as session working-file
  `sessions://current/work/` addresses do not discover workspace policy.
- **Recovery reconciliation:** cold resume and abort of a live root
  request queue one warning that processes or tool effects may be
  partial.
- **User-revised patch:** the one-shot `user-revised-patch` reminder
  repeats the applied-content-is-authoritative directive on the turn
  after a user-edited apply-patch review.
- **Compaction availability**, **token usage**,
  **path-scoped skill activation**,
  **max-turns warning**, **edited files**: state
  snapshots and deltas, each regenerated from session or invocation
  state.
- **Hook outcome:** hooks record blocking outcomes through
  `niwa-hooks-record-session-reminder` as turn events; additional
  hook context still rides the prompt text as `<hook-context>`.

### What the edited-file reminder watches

The `edited-file` reminder reports every file in the workspace file cache
whose content moved outside niwa's tools. Two boundaries keep that from
turning into per-turn noise and per-turn cost.

niwa's own session bookkeeping never enters the cache. A session
directory holds append-only logs, transcript segments, and sidecars that
niwa rewrites every turn, so caching one would report niwa's own
writes back as external edits for the rest of the session, and let a
multi-megabyte telemetry log evict every cache entry describing real work.
Sibling sessions under the same sessions root are excluded too — reading a
second live session's files churns identically — each confirmed by its
sidecar rather than assumed from its location. The workspace artifact store
lies outside session directories and stays watched: its files are authored
deliverables, and an outside edit to one is worth reporting. The interaction
record is still written for an excluded path.

Content is bounded twice. A file the filesystem reports as larger than
`niwa-file-cache-max-file-bytes` is cached as a fingerprint — timestamps
and reported size, no content — so it is still seen to move but claims none
of the `niwa-file-cache-max-bytes` budget. Content past
`niwa-reminders-edited-file-max-diff-bytes` is not diffed at all:
`niwa-generate-diff` spools both sides to temporary files and forks
`diff`, which is not worth paying every turn for the
`niwa-reminders-edited-file-max-diff-lines` lines that survive. Both cases
report the change and its size and tell the model to re-read the file.

The diffs are prepared before the request is dispatched: the provider-wait
handler detects the changes, runs one `diff` helper per changed file, and
stages the reminder from those changes once the diffs return. The dispatch
does not block while it waits. A cancelled request stops a pending
preparation and ends the turn. A diff that fails leaves its file reported
without one, as does any evaluation of the reminder outside a prepared
dispatch.

Diff spooling explicitly uses UTF-8, encoding decoded text while preserving
literal bytes from the file cache. It never asks the user to choose a coding
system during prompt preparation, even when cached files contain non-ASCII text.

### PDF and large-attachment guidance

Large PDFs read without a `pages` selector receive an appended
`<system-reminder>` telling the model to prefer bounded
`read(..., pages="START-END")` requests (a read result rider, thus
positional). Large PDFs attached through `@file` get the same guidance
as part of the mention's staged entry.

### Edit diagnostics

The edit-diagnostics state machine is its own owner,
`niwa-edit-diagnostics.el`: the patch tool drives it, and the
reminder module only delivers what it queues through the generic
turn-event channel. Diagnostics are observed only after a successful
`apply-patch`. Before the first edit of a visited file in a request,
niwa captures that file's current Flymake and Flycheck diagnostics
as its baseline. After the edit, an unmodified stale buffer is safely
reverted, active checkers are started, and the tool callback waits on
Flymake report callbacks and Flycheck's completion hook, with a fixed
30-second timeout. A Flycheck buffer with no selected checker is
treated as immediately ready and never starts that timeout. Modified
stale buffers are never reverted, and rejected or failed edits produce
no diagnostic observation.

The first fresh result is compared with the baseline: new or changed
diagnostics are completion work, while pre-existing diagnostics are
context only unless they block the requested work. Later edits compare
with the last fresh result and do not repeat the pre-existing
category. Resolved diagnostics are telemetry only. Model-visible
output prioritizes new diagnostics, sorts by severity, caps output at
10 diagnostics per file and 30 total, and reports one aggregate
omitted count. Telemetry records counts and outcomes, never diagnostic
text or file paths.

Default session reminders are installed idempotently through
`niwa-reminders-install-defaults`. Lifecycle events use the session
pending-reminder FIFO and `pending-events`; observations use the
owner-bound turn queue.
