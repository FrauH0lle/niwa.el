# Edit the working selection, not the conversation

Status: experimental, opt-in. Extends [ADR 0115](0115-retain-delivered-conversation-fragments.md).

## Draft revision for review: edit the conversation, refresh the reminders

**Compact discovery, current-state rebuilds, incremental delivery, durable replay, Claude seeds, full live editing and the request-size edit audit are implemented.**
The revision keeps the opt-in, admission, cancellation, publication and native stop contracts below.

A long Claude conversation reportedly restarted near 290k input tokens from
330k. Selecting tools alone could remove only about 38k. Conversely, making
workspace instructions editable would let a cut drop current guidance or
revive an old version. Use three inputs, in this order on every rebuild:

```text
stable system prompt   unchanged, outside the editor
current reminders      one fresh copy per selected section for this recipient
working transcript     edited sequence, then work and deliveries since the cut
```

The middle input uses conversation messages, not new system instructions.
Only the last input is editable. The user can still inspect the entire
original conversation, including every delivery, tool outcome and edit audit.
Editing cannot grant authority, change an agent’s assignment, mark delivered
mail unread, repeat a tool or change what a history link identifies.

### Model interface and trust

In live Eval, `(niwa-context-buffer)` gives an ordinary temporary Org buffer
in sent order through the last request. `(niwa-context-buffer t)` gives
read-only originals for recovering passages in the active segment.
Both expire with Eval. No tool exchange is required before editing. Describe
the boundary once in eligible prompts; the meter reports status, not a
threshold for pruning. The editor does not confer Eval access or relax Plan,
isolated-conversation or tool-roster restrictions.

Include user turns (even the current question), steering, assistant prose,
available reasoning, summaries, attachments, MAIL, RESULT, EXECUTION, hook
additions, meter readings and tool calls/results. A retained child can trim
its own task and the copy it received of inherited dialogue, never the
parent's history or an omitted ancestor reminder. Its identity and scope
come from the host, not a surviving heading. The unfinished response and
parallel batch containing Eval are not yet part of that snapshot; append
them intact once, followed by newly admitted deliveries.

Map dispatched parts to their canonical sources, including transformed
input not reconstructable from authored text. Use stable conversation and
part identities and role-sensitive digests, not heading text or writable
properties, as proof. Represent media and opaque reasoning by removable
references, not raw payloads. Keep native roles only for unique, unchanged
parts. New or rewritten text is literal assistant commentary, never user
instructions, signed reasoning, a developer meter, a delivery receipt or a
new tool call. Replay native groups only when complete and valid in their
new position for the provider, model and cache policy. Otherwise retain
selected visible text as commentary without signatures or orphaned results.

One trusted selection receipt records the covered source boundary, ordered
references and literal notes. An empty selection differs from no receipt.
Validate the previous selection, sources and live owner again when applying
an edit. Report a stale proposal without adopting it. A broken saved reference
blocks replay with a diagnostic; falling back to full history could restore
deliberately omitted material. Reopen, follow-ups, engine changes, child
snapshots and summary input use the same selection. Fork and Rewind take
the selection at their cutoff. Retire Read proofs for omitted results.

### Current state is not conversation history

On both engines, keep workspace configuration (including AGENTS.md), path
guidance, environment, Skills, Memory, Goal policy and facts, and other
current-state sections out of **both** editor buffers. Classify by trusted
entry type and recipient, not a wrapper or quoted heading. Split mixed
deliveries without losing adjacent mail, hook additions or meter samples.
Do not replay one-shot notices as current state.

At first delivery and whenever context is shortened or rebuilt, render the
recipient's current sections once from their owners, before retained dialogue.
Consolidate the base and all updates into this new snapshot on both engines.
Exclude old bases and updates from the selection, summary evidence, preserved
tail and new conversation seed. A child keeps its frozen component selection,
not its parent's roster or Goal. Rebuilding does not repeat delivery effects.
An ordinary continuation that retains its base is not a rebuild; neither is
a [storage-only seal](0119-keep-views-reconstructable-and-rendering-bounded.md#seal-source-without-summarizing-it).

A live gptel turn replays the admitted prefix bytes plus later updates. Cold gptel restore
starts a new prefix; native resume on the same ID keeps its receipts. Niwa
cannot remove state inside a provider-owned opaque summary.

### Incremental delivery (implemented)

Between rebuilds, compare each section with its last acknowledged effective
value, not just the previous wire fragment:

| Change | Delivery |
| --- | --- |
| Unchanged | Nothing. |
| Next change after eight consecutive patches to a section | Send that section in full to bound replay. |
| List | Name added and removed entries. A replacement removes the old entry and adds the new one. |
| Text | A short, scoped change note with the actual new value or withdrawn instruction, not just “changed”. |
| Update larger than about half the current full section, ambiguous change or missing base | Replace that section in full. Explicitly clear a removed section. |

Compare rendered lengths including update labels. A failed read is unknown,
not a removal. Record what was actually sent and the resulting section
identity. A delta requires a proven base and unbroken updates in the retained
gptel payload or receipts for that native conversation. Preserve the existing
delivery commit boundaries; a refused request or unacknowledged hook cannot
advance the base. On loss, send a full current section rather than guessing.
No Claude restart solely to remove obsolete state.

Each native compaction advances that conversation's delivery generation
once, whichever of its ACP update, SDK boundary or `SessionStart(compact)`
hook arrives first, and records a hidden `native-state-reset` (never a
reminder row). A signal kind the open compaction already had, a new ACP
compaction ID or the next delivery preparation starts another. Batches and
receipts carry the generation they were rendered in. An unsent continuation
from an older generation is re-rendered as a full rebuild (current sections
and learned path instructions) against the current base before sending; a
late receipt from one confirms only its events and never replaces a newer
base. Only a receipt for a batch carrying that full set ends the rebuild. A
tool boundary during an unacknowledged restoration renders against it and
joins a pending restoration continuation.

Each sparse receipt stores the rendered note, ordered line edits and digests
of the base and result, not a second snapshot. Reconstruct in delivery order,
checking both the note and the resulting text. Use full delivery again after
an unavailable notice; repeated identical notices need not be sent.

### Compact catalog discovery (implemented)

Skills shows canonical name and a trigger of at most 60 characters; keep
`[read to use]` where applicable. Memory lists linked titles without summaries in root
precedence order. Each group gives its readable root address once. Point once to `skill://` and `memory://` for full descriptions and exact
addresses. Keep essential memory-use guidance, visibility rules and explicit
invocation semantics; do not rewrite authored indexes or skills. In one
session, roughly 2,630 tokens for 67 skills and 3,415 for 62 memory entries
including guidance were projected to become about 1,330 and 870 without
links. Keeping relative memory links changes that estimate. With
workspace configuration (1,435) and environment (107), these four sections
cost about 7.5k tokens per full delivery and recurred five or six times each.
These are session estimates, not a retrieval result. Actionable titles help
discovery but can miss a cue found only in a description. Compare topic and
skill discovery, including ambiguous titles, not token counts alone.

### Applying and reporting the change

**gptel.** Replace the mapped prefix of the realized conversation array
after recording the current batch, before final size admission. Protect
system entries even inside that array. Reuse backend serializers and
validated fragments, including on cold replay. Require role and pairing
support for each payload shape before advertising editing. Commit only on
the accepting continuation; cancellation or no redispatch drops the proposal.
Keep the final emergency summary and input check. Never reinsert discarded
tasks or tool evidence through a verbatim compaction tail.

**Edit audit.** Show `✂ context edited · request ~331k → ~92k tokens` and
identify a fresh Claude conversation when applicable. Compare only this edit,
not the original segment or just editable characters. For gptel compare
complete next requests with the same tail, system, tools, media and staged
deliveries, without firing hooks twice. Include the old reminder chain before
and the consolidated base after. For Claude anchor the before estimate to
matching SDK input plus new work, and estimate the replacement from assembled
parts, images and known fixed overhead. Both engines share one request-size
estimator. Mark unknowns; separate projected sizes from the successful
attempt's measured input, cache cost and cumulative usage. Show the row at
the edit only after its replacement attempt, or that attempt's Retry, is
acknowledged and succeeds; a failed or unsent replacement leaves the durable
receipt and its error, and a later seed from that receipt is not measured.
Distinguish refusal and emergency compaction from successful edits.

**Migration and verification.** Convert legacy tool slots and native
selections offline to source references, retaining other dialogue and
historical audit meanings. Start fresh reminder bases rather than inferring
acknowledgements. Test the serialized continuation and reopened request on
both engines, including empty selections, identical text under different
roles, mixed deliveries, failed receipts, changed and removed observations,
mail during handoff and cancellation after publication. Assert that omitted
content remains inspectable but never returns on the wire.

## Current decision

`niwa-compaction` selects `t` (default) or `legacy` before opening a root
session. The experiment couples the editor and meter. On gptel it disables
threshold summaries, rather than asking users to coordinate three independent
flags. Otherwise automatic rotation could retire the very evidence the model
is selecting. Manual summaries and the final estimated input limit remain
available in either strategy for root gptel chats. A retained gptel agent
bypasses threshold summaries only when its own request qualifies for the
editor. The final input limit still applies, including on the first request.
If the realized request exceeds that limit, the model cannot edit it before
dispatch. Both roots and agents can get [one emergency summary](../compaction.md#user-model)
before the dispatcher checks the rebuilt request again.

### Durable selection on both engines

A hidden receipt names the covered parts of this conversation in order,
with role-sensitive digests, body-relative positions, selected references
and literal assistant notes. Positions help locate a part, but do not prove
its identity. The [live editor](#model-interface-and-trust) covers the entire
dispatched conversation, including the latest question. Keep later work once. An
explicitly empty selection drops the covered prefix; no receipt leaves it
intact. Record a changed user input alongside its authored source when Niwa
observes the transformation at dispatch. Rewrites inside a native provider
are not observable. Migration does not invent these variants.

Positions count characters from the start of the segment body, or a child
epoch's, not from the buffer, so they survive a [seal](0119-keep-views-reconstructable-and-rendering-bounded.md#seal-source-without-summarizing-it).
A receipt made after a seal names the sealed prefix as one source count and
the digest of the proof chain at a part boundary, followed by full proofs for
the remaining parts. A receipt made before the seal keeps its full proof list
and is checked once against the part indexes. Either form must reach the same
proofs, or replay is refused as for any broken reference. The check is
remembered per receipt and chain, so an unchanged send reads no part.

Reopen, transfer, inherited copies and summary evidence use the same
projection. Fork and Rewind take the last receipt at the retained cutoff.
After selection or rotation use retained skill content, not unlinked
registry entries which could revive omitted instructions. The original
history, citations and edit-size labels remain available. See the
[session format](../sessions.md) for the offline conversion and range index.

### Claude Code

Niwa cannot splice Claude's native history. Instead, a successful edit in
root or retained-agent live Eval can continue the same Niwa turn in a **new** conversation.
Native automatic compaction stays enabled. The [meter](../reminders.md#context-meter)
uses top-level SDK input counters, not the adapter's `used` (which includes
output). Model capacity can exceed the automatic compaction threshold.
Keep the latest [resolved threshold](../compaction.md#working-selection-on-claude-code)
for each SDK model across queries and sessions. Before validation, use the
catalog window less the compaction reserve, never the adapter's capacity. A fresh conversation retires the reading, not the usage totals.

| Boundary | Decision |
| --- | --- |
| Completed tool batch | Request a stop only for an eligible staged edit. Outstanding context or compaction takes priority. Queued steering does not: the first prompt of the new conversation delivers it. |
| Matching successful hook receipt → SDK `hook_stopped` → ACP `end_turn` | Revalidate ownership and source, then publish the selection and native detachment together. An ordinary reply can also end with `end_turn`; it must never replay the question. |
| Stop not confirmed | Do not adopt, detach or launch a replacement. If the SDK reports `hook_stopped` after our stop request, `end_turn` is not an answer: report an incomplete turn (one errored RESULT for a child). Otherwise preserve the ordinary outcome. The next root prompt can carry a missed-edit notice. |
| Detachment published, replacement not yet sent | The saved selection supports recovery. Publish the new ID before dispatch. Neither a deferred save nor a queued batch authorizes a prompt. |
| Replacement dispatched | Keep completed effects. Explicit root Retry of a failed replacement uses its selected input and discards only the failed replacement's prose and reasoning. |
| Native compaction publishes a new segment | Continue natively for the rest of this turn. The original prompt is archived, even if the SDK boundary or compact hook was absent. A later turn can edit again using the new summary and tail. |

Both saves require synchronous commit. Drain prior writes before changing the
native reference and refuse unrelated pending recovery. Exclude nested sidecar
writes: a sidecar alone could detach Claude while the saved transcript still
lacks the selection. A cleanup failure after a known commit
is diagnostic: rolling back the live selection would disagree with a cold
reopen. An interruption or unresolved publication stops the turn. Keep the
selection with its detachment if recovery may still publish them; recovery
does not send the prompt. Draining saves and assembling context can both run
cancellation callbacks. Recheck ownership after the drain before installing
the native ID and after prompt assembly before recording dispatch.

Native checkpoints bind a transcript epoch to the latest published receipt
on either engine. Within that epoch the verified receipt must match: losing
the newest edit cannot revive an earlier selection. Use the source address's
segment number for the epoch. Any forward root rotation, even a blank Plan
handoff, retires the old requirement. A seal keeps the segment number, or a
child's archive number, and therefore the epoch. A child needs both a newer archive
number and a producer-owned summary. Fork and Rewind keep the boundary at
the cutoff; a future segment cannot authorize an earlier transcript.

The 0.13 → 0.14 conversion binds only the newest existing native boundary
to the verified selection in its active file and invents no earlier proofs.
The report counts unedited histories separately. It warns if no child file
can be identified or an applied edit has no receipt. Invalid receipts still
stop the conversion.

The replacement receives fresh state followed by the selected sequence,
subsequent work and a neutral continuation cue. Historical roles are quoted
JSON text, not live calls or tool image replay. Include retained user text
and images once. Store submitted image digests with acknowledged transformed
dispatches and verify their session media on reconstruction. Retry and
detached recovery use this selection too. Unlike the former excerpt path,
never prepend a full excerpt or independently resend the original question.
The transcript and native files are not
rewritten to match the selection. This is not a segment rotation.

A retained agent can omit its task text without removing its host identity.
For both engines the host marks that heading and checkpoints its position;
text alone, including the correct path in an inherited example, is not proof.
Publish its private transcript and scoped detachment together. The same
invocation owns the sample limit, pending mail, cancellation and final RESULT
across both conversations. An interrupted handoff can resume from the saved
selection on the next follow-up without resending the original task as new work.
After a blocked publication recovers, retry pending terminal settlement,
not the replacement prompt. If a save hook fails before a new publication
exists, `niwa-session-publication-retry` can retry the staged settlement
alone. The terminal checkpoint publishes the restored
native reference and the single parent RESULT together.

### gptel

Root chats and eligible retained agents can use live Eval to edit disposable
Org copies through the last dispatch, even before a completed batch. The
stored conversation remains the source for display, recovery and replay. There is no second editable history file. Segments with
isolated shared-item turns and externally managed history are excluded.

An [eligible agent](../reminders.md#working-context) edits its own
copy of inherited dialogue as well as its task and subsequent exchanges.
Its invocation and request must match. The selection and meter belong to that agent, not the parent.

| Event | Effect |
| --- | --- |
| Successful Eval | Stage one edit against the dispatched prefix. |
| Tool batch recorded | Recheck the source and realized prefix. Apply before continuation admission; keep the new batch intact. |
| Staged edit cannot be applied | Notify the user and queue a notice for the same model turn, never for a replacement request. |
| Next response reaches tool preparation or completion | Record the selection if the same request and segment still own it. |
| Failure, cancellation or loss of ownership before acceptance, or agent tool limit without redispatch | Discard the provisional selection. No tools are undone. |
| Rotation | Summarize selected evidence, archive canonical history and retire selections whose sources were archived. Rebuild with the agent's frozen system prompt and a fresh state prefix. |
| Source no longer matches a saved selection | Refuse replay without changing the saved selection. Restore the original transcript or clear the conversation. |

Use the full topic without a region: an excluding topic, branch or region
cannot establish the whole selected sequence.
A cold agent follow-up cannot recover an unsaved edit or resume the live
meter counters. Disabling the editor still honors saved selections. Neither action
undoes a completed compaction. Manual recovery keeps a refused user submission
in the durable tail, not the live-only pending prompt: otherwise rotation can
leave the question in the archive but omit it from the next request.

## Rationale and consequences

Editing a raw prompt copy split a tool result into duplicate calls and
turned inserted prose into user text. Editing only the transcript also missed
the already realized continuation. Instead, only a unique, complete, unchanged
exchange can keep its native provider identity. Changing one parallel result
turns the rewritten batch into assistant text, not a new tool exchange.
On Responses, notes use the `commentary` phase on continuation and replay.
The standalone serializer would otherwise label them as final answers.
Provider-specific replay still requires matching backend, model and cache
policy. Live edits reject incompatible prefixes rather than inventing a conversion.

Editing cannot save the first delivery. Later inputs may shrink, but an early
change can lose cached input, and retained meter lines have a cost even without
edits. These tradeoffs do not justify enabling the experiment by default.

## Decision history

The editor initially excluded agents: a shared session does not identify which
tool batches a child owns. The persisted task path now bounds the child's
history, and the live invocation identifies the request that can accept an
edit. This lets retained agents edit their own selection without
granting Eval or changing inherited history.

Claude initially received only the meter because it owns its history. The
adapter exposes a distinct SDK termination reason for intentional hook stops.
That makes a guarded fresh conversation possible without editing native files
or enabling slash commands. It does not establish a quality or cost advantage.

Requiring a fresh policy for every sample made the denominator disappear on
resumption and between reads. Keep the last validated window until a matching
sample supplies a replacement, even when the model stays the same.

The edit row first estimated only the editable exchanges, at characters / 4,
before and after the edit. That omitted instructions, tool schemas, media,
the tool tail and reminder deliveries, so it misstated what the next request
saved. Rows now estimate the complete next request. Older rows keep their
editor-size meaning.
