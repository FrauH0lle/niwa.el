# Edit the working selection, not the conversation

Status: experimental, opt-in. Extends [ADR 0115](0115-retain-delivered-conversation-fragments.md).

## Current decision

`niwa-compaction` selects `legacy` (default) or `t` before opening a root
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

### Claude Code

Niwa cannot splice Claude's native history. Instead, a successful edit in
root or retained-agent live Eval can continue the same Niwa turn in a **new** conversation.
Native automatic compaction stays enabled. The [meter](../reminders.md#context-meter-opt-in)
uses top-level SDK input counters, not the adapter's `used` (which includes
output). Model capacity can exceed the automatic compaction threshold.
Keep the latest [resolved threshold](../compaction.md#working-selection-on-claude-code)
for each SDK model across queries and sessions. Before validation, use the
catalog window less the compaction reserve, never the adapter's capacity. A fresh conversation retires the reading, not the usage totals.

| Boundary | Decision |
| --- | --- |
| Completed tool batch | Request a stop only for an eligible staged edit. Outstanding context, steering or compaction takes priority. |
| Matching successful hook receipt → SDK `hook_stopped` → ACP `end_turn` | Revalidate ownership and source, then publish the selection and native detachment together. An ordinary reply can also end with `end_turn`; it must never replay the question. |
| Stop not confirmed | Do not adopt, detach or launch a replacement. If the SDK reports `hook_stopped` after our stop request, `end_turn` is not an answer: report an incomplete turn (one errored RESULT for a child). Otherwise preserve the ordinary outcome. The next root prompt can carry a missed-edit notice. |
| Detachment published, replacement not yet sent | The saved selection supports excerpt recovery. Publish the new ID before dispatch. Neither a deferred save nor a queued batch authorizes a prompt. |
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

The replacement receives labelled earlier evidence, the original user blocks
including images, and selected work on this request. Historical tools are text,
not live calls or image replay. Regenerate current editor and meter guidance
rather than quoting old readings. The transcript and native files are not
rewritten to match the selection. This is not a segment rotation.

A retained agent edits only exchanges after its persisted task heading.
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
Org copies of completed tool exchanges. The stored conversation remains the
source for display, recovery
and provider replay. There is no second editable history file. A hidden
receipt records a selection by batch identity and source digest, plus literal
assistant notes. It uses the existing transcript audit format. Segments with
isolated shared-item turns and externally managed history are excluded.

An [eligible agent](../reminders.md#working-context-opt-in) owns only the
exchanges after its initial task. Its invocation and request must match.
Protect the inherited prefix even when an ancestor and child have identical
tool exchanges. The selection and meter belong to that agent, not the parent.

| Event | Effect |
| --- | --- |
| Successful Eval | Stage one edit against the dispatched prefix. |
| Tool batch recorded | Recheck the source and realized prefix. Apply before continuation admission; keep the new batch intact. |
| Staged edit cannot be applied | Notify the user and queue a notice for the same model turn, never for a replacement request. |
| Next response reaches tool preparation or completion | Record the selection if the same request and segment still own it. |
| Failure, cancellation or loss of ownership before acceptance, or agent tool limit without redispatch | Discard the provisional selection. No tools are undone. |
| Rotation | Summarize selected evidence, archive canonical history and retire selections whose sources were archived. Rebuild with the agent's frozen system prompt and protect the new prefix for later edits. |
| Source no longer matches a saved selection | Replay without the selection, keep the ordinary compaction tail boundary and start the next edit from the remaining intact batches. |

Reopening uses the last saved selection only if its sources still match.
A cold agent follow-up cannot recover an unsaved edit or resume the live
meter counters. Disabling the feature uses normal history. Neither action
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
