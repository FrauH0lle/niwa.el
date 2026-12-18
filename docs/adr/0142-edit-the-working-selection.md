# Edit the working selection, not the conversation

Status: experimental, opt-in. Extends [ADR 0115](0115-retain-delivered-conversation-fragments.md).

## Current decision

`niwa-compaction` selects `legacy` (default) or `t` before opening a root
session. The experiment couples the editor and meter. On gptel it disables
automatic summaries, rather than asking users to coordinate three independent
flags. Otherwise automatic rotation could retire the very evidence the model
is selecting. Manual summaries and the final estimated input limit remain
available in either strategy for root gptel chats. A retained gptel agent
bypasses automatic summaries only when its own request qualifies for the
editor. The final input limit still applies, including on the first request.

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
| Rotation | Summarize selected evidence, archive canonical history and retire selections whose sources were archived. |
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
edit. This lets retained gptel agents edit their own selection without
granting Eval or changing inherited history.
