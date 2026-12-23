# Conversation Compaction

Compaction reduces model-visible history while keeping the persisted
conversation recoverable. `niwa-compact.el` is the public command and
gptel gate. Token admission lives in `niwa-compact-estimation.el`,
transcript projection and tool-safe truncation in
`niwa-compact-evidence.el`, target application in
`niwa-compact-target.el`, and asynchronous settlement in
`niwa-compact-run.el`. Persisted segment rotation is handled by
`niwa-session-artifacts.el`. Model generation is delegated to the
stateless `niwa-context-summary.el` generator.

## Native Claude compaction

Claude owns compaction of its external history. Root and retained-child ACP
connections advertise session compaction support; `niwa-acp-compaction.el`
consumes its lifecycle and retained-summary events. It does not request another
summary from a model. A completed root compaction publishes a successor segment
with Claude's summary through the ordinary segment transaction. A retained
child uses its private transcript archive and keeps its task anchor; its
compaction never replaces root history. Note conversations own their root
session history and use its normal compaction path.

The boundary follows gptel's insertion marker when compaction starts. Output
received after that boundary is preserved as a tail after the summary, so a
mid-turn compaction loses neither intervening output nor subsequent tools.
Stream markers are reset after publication; the admitted turn keeps its native
identity, per-turn call identities and once-only settlement. Archived managed-command rows
use the same durable execution records as ordinary compaction. Queued, running
and stopping commands remain live archive records even without an open view;
their terminal events replace those records when the commands finish. The
composer draft survives the view rebuild.

A terminal summary supersedes streamed summary chunks. The live transcript
remembers applied compaction IDs by native session, so repeating the same
completion after a reconnect cannot archive the next question. History received
during session setup is not prompt output. A replay first received during a
prompt with a different ID is indistinguishable from a new compaction, and
the ID guard does not survive closing the buffer.

A local save error remains visible. If the root successor is committed or
staged for publication retry, or a child buffer has already been rewritten,
retry the save, not the compaction. A staged successor is not a committed
segment until publication succeeds. A rolled-back rotation can be applied again.
An agent reporting failed or cancelled compaction leaves the transcript
intact; completion without a usable summary fails the turn
visibly. The summary is labelled as Claude-authored and may refer to context
delivered through hooks. Publication does not itself acknowledge delivery of
instructions: [native context restoration](sessions.md#native-context-delivery)
has its own receipt. As after local root compaction, a published segment stops
earlier Reads from counting as duplicates; if touched-file contents were
omitted, the re-read reminder is enqueued on the pending FIFO for the next
prompt, since no gptel request exists to stage it on.

Native event ordering and cancellation follow
[ADR 0123](adr/0123-keep-turn-authority-in-mevedel.md); late callbacks cannot
rotate a replacement request's transcript. Isolated text
workloads have no transcript segments and do not advertise this capability.

### Working selection on Claude Code

With `niwa-compaction` set to `t`, an eligible root or retained agent can use
[live Eval](reminders.md#working-context) to select conversation
parts and add notes. After a confirmed stop at a tool boundary, Niwa
continues that request in a fresh Claude conversation in the same chat.
Niwa quotes the selected conversation and adds subsequent work, without
separately repeating the question. Retained user images come from verified
session media, not a fresh read of a possibly changed file. Missing or
changed media stops replay. Historical tools are text, not live calls or
image attachments. Earlier Reads can return their contents again.
The transcript keeps omitted results. A fresh conversation can lose cached
input and does not disable Claude's own automatic compaction.
If Claude compacts mid-turn, Niwa lets that turn continue natively without
another context edit. On the next turn the model can edit again; a fresh
conversation uses the retained summary and subsequent work, not the archive.
A retained agent's eligibility is fixed at launch; a later change to
`niwa-compaction` does not affect it.

An unconfirmed stop does not trigger a new prompt. If Claude reports a hook
stop but Niwa cannot confirm the handoff, the turn ends with an error. A
retained agent sends its parent one error result, not its unfinished reply.
If publishing the change fails, Niwa stops instead of sending without a
durable history reference.
See [ADR 0142](adr/0142-edit-the-working-selection.md#claude-code) for the
receipt and Retry boundaries. [Manual history recovery](sessions.md#external-conversation-references)
is separate and does not start a turn.

For eligible root and child meters, Niwa preloads `scripts/niwa-claude-policy.mjs`
with Node before the adapter's own entry point. The adapter has no policy
feed, so the preload depends on the internal v1 forwarding path of
`@agentclientprotocol/claude-agent-acp`. It accepts every adapter version:
pinning one silently disabled the reading after each update. Instead the
[meter](reminders.md#context-meter) warns when a query stays unread. On the first top-level
assistant frame per message ID in a query it forwards the frame and reads
`getContextUsage({detail: 'summary'})` on that query, except for the query's
first message ID. That read can precede the query's first inference and
return a provisional policy, such as a 1M window, with no field marking it,
so a fresh or resumed query keeps the existing model window instead. The
adapter does not wait for the read. Niwa discards results after 250 ms and
never requests full detail for the meter.

`_niwa/compactPolicy` reports the sample identity and policy fields, not
prompt content. Require the same session, query and model, observed API
usage, enabled automatic compaction and exactly one buffer. The SDK's input,
output, cache read and cache creation counts must all be nonnegative integers.
The threshold plus the buffer must equal the raw token limit. Buffers share
the latest validated threshold per SDK model and selector in this Emacs.
Each validation atomically replaces one cold-start file under
`niwa-user-dir/meter-windows/`. A failed write, timeout or invalid sample
leaves the live [meter window](reminders.md#context-meter) intact.
Duplicate frames can refine counts but cannot rearm a retired policy read.

## Compaction flow

The diagram follows automatic admission for a root session. Manual compaction starts explicitly
and leaves successful compacted context for the next accepted input.

```mermaid
flowchart TD
    A[Before send or tool continuation] --> B{Automatic threshold reached?}
    B -- No --> C[Continue request]
    B -- Yes --> D{Eligible writable context?}
    D -- No --> E[Warn once and continue]
    D -- Yes --> F[Run compaction]
    F --> G{Compaction succeeded?}
    G -- No --> H[End pending request with an error]
    G -- Yes --> I[Resume request from the new compacted segment]
```

Automatic failure does not send the original request with overflowing context.
Repeated failures disable automatic compaction for that session; see the failure
handling contract below.

## User model

`niwa-compact` manually compacts the current chat. Automatic
compaction is enabled by default for persisted sessions and runs when
the estimated context crosses the configured threshold. There are two
automatic gates:

- the pre-send prompt transform for ordinary user requests.
- the continuation WAIT gate before tool-result follow-up requests.

With `niwa-compaction` set to `legacy`, click **compact on/off**
in the chat's top status strip to toggle these
automatic gates for the open session. This overrides `niwa-compact-auto`
locally, not its global default or another chat's setting. Closing and reopening
the session restores the configured default. Re-enabling also clears the
repeated-failure latch. The toggle neither runs a compaction immediately nor
cancels one already in progress. With local model history, `/compact` still
works when automatic compaction is off. Claude Code instead shows the
non-interactive **compact provider** label and refuses `/compact`. Continue
the conversation; Claude compacts its own history automatically.

The default `niwa-compaction` of `t` gives root gptel chats
[model-directed context](reminders.md#working-context). Both automatic
gates are then off. **compact manual** is not a toggle. `/compact` still works,
including when the preset or mode does not offer the live Eval editor.
Switching back to `legacy` restores the automatic gates. It does not undo
a summary or discard an accepted working selection.

Retained gptel agents bypass their continuation summary gate only for
requests [eligible for the editor](reminders.md#working-context).
Other gptel agents keep their usual automatic policy, even when the root
uses model-directed context. Eligible Claude children can [edit their own
selection](#working-selection-on-claude-code) without changing the history
of a parent or sibling. Claude's automatic compaction stays on.

#### Realized request size

In both strategies the root and agent chat dispatchers check the realized
request, including staged reminders and tool results, against usable input.
Inside a tool loop the check starts from the last request's measured input and
output, adds an estimate of the later items the model did not write, and adds a
margin of 3,000 tokens or 2% of usable input, whichever is less. It estimates
the whole request at chars/4 for a turn's first request, without usage for the
last one, and when a context edit, summary or new header changed the prefix.
Replayed Responses reasoning ciphertext (`encrypted_content`) counts only after
the last user item, in the current tool chain; the provider drops reasoning of
earlier turns. An over-budget estimate records `context-refused` with the
estimated and usable tokens and, for an agent, `:agent-path`. It does not
record a dispatch or a new usage baseline. Even with model-directed context,
that conversation gets one automatic summary because the model cannot
edit before its request is sent. This is also the fallback after a switch to a
model with a smaller window, which is checked first (below). The summary needs
`niwa-compact-auto` and compactable history; a legacy
gate summary that just ran for the same dispatch counts as that attempt. Once
a request is sent, a later overflow in the same tool loop gets its own. The
rebuilt request is checked again. If it still does not fit, or no summary can
run, the request ends before transport with a visible reason that says whether
the summary ran, was skipped or did not start, without consuming
its reminders or undoing completed tools. The estimate is not a provider token
count. Compact manually or use a larger window; the summary request must also
fit its own budget.

On gptel, an overflow rebuild keeps the unsent question's images in the
request and checks the budget with those images included. A size refusal
names the attachments. Only model-directed context retains newly submitted
images for replay on later turns; legacy sessions don't resend them.

In telemetry, `compaction` spans distinguish `:trigger overflow` after a size
refusal from `:trigger auto` at the ordinary threshold. `:tokens-before` is
the buffer estimate, not the refused payload estimate. Both automatic paths
still report `"auto"` to compaction hooks.

A root conversation's switch to a model or preset whose usable input is below
both the current model's and the current context is settled at switch time.
The context is the current engine's last meter reading, so a switch from
Claude Code to gptel uses Claude's, else the transcript estimate. The model
and preset menus, `/model` and a Note's settings ask once, in this order:
trim first, where the current model gets one generated turn to bring its
working context below 90% of the new limit with `(niwa-context-buffer)` and the
switch follows when it settles; compact; or cancel. Compact between gptel
models runs Niwa's summary after switching. From Claude Code, native history
only becomes local at the first gptel request, so compact switches and that
request's overflow summary (above) runs before sending; without
`niwa-compact-auto` that choice only switches, and an oversized first request
stops until the user compacts. A Claude Code target compacts
natively on its next request. Trimming needs model-directed context,
so legacy compaction offers only compact or cancel. The trim turn is not Goal
work: it is not charged to an active Goal, though the Goal continues on the
new model once it settles. Stopping
the trim turn keeps the old model, while a failed one still switches. A trim
turn that cannot start, for example on a held model, switches at once and
leaves no prompt when readiness refuses it. Another switch while the trim
runs replaces the waiting one. A browser change asks only the owner connection
that made it, through a [remote interaction](collaboration.md#narrowed-interactions).
A newer selection in Emacs or the browser dismisses that question. If the
owner cannot be asked, the host refuses the change. After two minutes without
an answer to a presented question it follows the batch Emacs default:
trim when available and otherwise switch at once. A switch
that fits, one during another running turn and new agents or scheduled
sessions proceed without a question or extra turn. When trimming falls short,
the overflow summary above remains.

A retained agent whose turn ended this way is held: mail stays queued but
neither `send-message` nor a wake starts it, so it cannot resend the same
oversized request. `send-message` reports the delivery as held. The hold lifts
once its transcript is smaller, for example after manual compaction or
trimming, or once its configured model allows more input.

Manual `/compact` keeps an unanswered submission after the last completed
boundary verbatim in the saved successor, even with aggressive compaction.
It is not summary input. Send a follow-up to continue. With no completed
history to summarize, use a larger window instead.

During auto-compaction the view reuses the request progress row and
changes its status to `Compacting...`. When compaction completes, the
original request continues and the spinner returns to `Thinking...`.
The slash/manual command remains useful when the user wants to compact
with custom instructions.

While Niwa compacts a root gptel chat, `C-c RET` and `C-c TAB` put ordinary
messages in the existing follow-up queue, not in the summary or the current
turn. Each starts a separate turn in queue order once delivery is allowed.
A newer composer draft holds delivery until you clear or send it.

| Compaction outcome | When Niwa checks the queue |
|---|---|
| Manual success | After the compaction callback finishes. |
| Automatic success | After the original request resumes and its turn finishes successfully. |
| Failure or cancellation | Neither triggers delivery. Messages stay pending for a later delivery check or explicit Resume (`C-c C-r`). |

Standalone Plan's Here/Summary context uses the same aggressive root
compaction runner before implementation. It selects the full compactable
history with no preserved tail, changes generation to the handoff purpose, and
retains the normal hooks, bounded retries, rotation, persistence, and compact
context epoch. The generated background is anchored in the new segment and
cached in the Plan retry record before rotation persists the sidecar.

Worktree/Summary is the same compaction, run in the Worktree fork that carries
the planning conversation; the planning session itself is not compacted.

When `PreCompact` adds hook context, the hook audit surface is stored as
an ignored side channel next to the compaction summary, not in the
model-visible summary text.  The expanded audit detail shows the
`PreCompact` event and injected context that affected the summarizer.
Each summary request retry is a new compaction attempt and reruns
`PreCompact`; hook context from one failed attempt is not reused by the next.

After a successful root summary whose target opts into a new context epoch is
applied, niwa runs `PostCompact` and then begins a
`SessionStart(compact)` context epoch. Manual compaction leaves
the resulting context for the next accepted input. Automatic compaction adds
it to the already-pending request and resumes that same request without
rerunning `UserPromptSubmit`. Failed or blocked compaction runs neither event.
Retained-agent compaction runs `PostCompact` but no start hook.

Rebuilding a root tool continuation also restores the active Plan reminder
through the normal reminder injection transaction.
The workflow's proposal format and tool limits therefore remain explicit even
when the summary omits the reminder delivered earlier in the turn.

The first-compaction accuracy notice is controlled by
`niwa-compact-run-warn-on-completion`, enabled by default. It is emitted
as a plain `message`, not a `display-warning`.

## Trigger predicate

The effective context window comes from:

1. The active model's `:context-window` property, converted from
   thousands of tokens to raw tokens.
2. `niwa-model-context-limit` when model metadata is absent.
3. A 128000 token fallback.

For one-place diagnosis in the chat data buffer, evaluate
`(niwa-compact-estimation-context-diagnostics)`. It returns both the target
and summarization models' effective windows, provenance, actual reserves,
usable tokens, individual thresholds, configured ratio, and winning threshold.
The same fields appear in each `compaction-threshold-evaluated` telemetry
event, even below the trigger. `model-metadata` means a local gptel declaration
(`:context-window` in thousands of tokens), not independent provider confirmation;
`configured-fallback` means `niwa-model-context-limit`, and
`built-in-fallback` means the unverified conservative 128000-token default.
An unknown model therefore cannot silently look like a verified 128k model in
diagnostics. Check the provider's current model documentation and the loaded
backend's model declaration before correcting metadata; do not infer capability
from the fallback. Native Claude owns its own compaction trigger, so these
figures describe local admission and summary preflight, not its native trigger.

Usable context is:

```
reserve = min(max(niwa-model-reserve-tokens,
                  effective max output tokens),
              context-window / 2)
usable = context-window - reserve
```

The reserve cap keeps small-context models from collapsing the default
fractional threshold to a near-zero value.

`niwa-compact-estimation-token-threshold` is a float strictly between `0.0` and
`1.0`, default `0.80`.  Integer thresholds and invalid ratios are rejected.

Automatic admission resolves both the realized target model and the
`summarization` workload model.  It triggers when the estimate reaches the
smaller model's ratio-derived threshold.

Claude Code's backend-owned Sonnet, Opus, Fable and Haiku aliases declare
the current models' documented 1000000-token context window rather than
falling through to the generic 128000-token fallback. Explicit `[1m]` model
selectors declare the same window. `CLAUDE_CODE_DISABLE_1M_CONTEXT=1` reduces
both to 200000 tokens, matching the CLI's extended-context opt-out. Unknown
custom IDs without the suffix still use the generic fallback. Known full
model IDs carry their documented windows too. `ANTHROPIC_DEFAULT_*_MODEL`
environment overrides are resolved before assigning alias metadata: pinning
an older known model uses its window, and an unknown custom mapping retains
the generic fallback rather than assuming 1M. These budgets also apply to
the isolated summary request's size preflight; native summary
generation is not exempt from input limits. See Claude Code's
[model configuration](https://code.claude.com/docs/en/model-config#extended-context).

With the default 20000-token reserve and 80% ratio, a current Claude summary
alias therefore contributes a 784000-token threshold, instead of 86400.
The target model's threshold still wins if it is smaller: a 272000-token
target compacts at 201600 tokens. With extended context disabled, the Claude
summary threshold is 144000 tokens.

`niwa--compact-should-compact-p` also checks eligibility:

- `niwa-compact-auto` must be non-nil.
- auto-compaction must not be disabled by repeated failures.
- no compaction request may already be in flight.
- the session must be writable, persisted, and on the active segment.

If the threshold is crossed but the session is not eligible, niwa
warns once and lets the request proceed normally.

## Token estimate

Before a request is sent, niwa still needs a local estimate. It uses
a chars/4 scan when no API baseline is available, ignoring
regions marked `gptel 'ignore` and excluding file-local variables. Complete
retained reminder bodies count as model-visible content; their encoded records
and provider reconstruction metadata do not.

After ordinary non-summary requests, API-reported token usage from
gptel is recorded by the estimation owner as a buffer-local baseline.
Future estimates start from that measured baseline and add chars/4 only for model-visible text added
after the recorded marker, using the same metadata exclusions. Context-summary requests are explicitly excluded
from this baseline so generation never pollutes chat usage
estimates.

Starting a fresh segment (`/clear` or Plan's clean-context handoff) discards
the previous context's token baseline. Clearing an unsaved chat does the same.
The next request is estimated from its new prompt.

The baseline uses gptel's latest request token plist (`info :tokens`)
when it is present, positive, and no larger than the active model's
context window. Missing, zero, malformed, or over-window provider usage
falls back to a fresh chars/4 scan of the model-visible prompt. That scan
runs only for this fallback; valid provider usage records no fresh estimate.
Threshold telemetry reports the chosen estimate and the buffer size rather than
rescanning the transcript at every check. Reminder bodies are counted in their
wrapped provider shape without building that text.
`info :tokens-full` is retained only as cumulative usage telemetry; it
is never used to decide whether to compact.

Start and completion messages identify the conversation, root/agent path,
target backend/model, and summary backend/model. Their token counts are
labelled `buffer`: continuation admission estimates the complete realized
request, whereas these counts use the transcript's provider baseline and
local additions. A message can therefore report a buffer count below the
admission threshold. Values displayed with `k` are truncated to thousands.

Telemetry keeps the provider model, raw provider-context and cumulative usage plists,
their normalized counts, the provider baseline status, the fresh
visible-prompt estimate, the chosen source, the model context window,
the baseline marker, and the request identity. This makes provider
accounting anomalies diagnosable without allowing cumulative billing
usage to trigger compaction.

Realized request estimates are media-aware. Inline image payloads in
OpenAI data URLs, Anthropic base64 image blocks, and Bedrock image byte
blocks are not counted as raw base64 text. They are replaced with the
local `niwa-compact-estimation-image-token-estimate` heuristic, except PNGs in
Responses requests, which are charged [by dimensions](#exact-replay). This estimate
only decides whether to compact before a continuation request; the next
provider-reported usage baseline remains authoritative.

### Continuation estimate calibration

Keep the full-request estimate. Both alternatives reduced mean absolute
error on every model, but on Codex they turned many overestimates into
undercounts. On GPT-6.3 Astra, for example, using request growth increased
undercounts from 7 to 1,580 and the worst shortfall from 2,962 to 3,684
tokens. The historical median excess of 51,626.5 tokens reproduces on the
118 GPT-6.3 Astra root calls immediately before compaction on Dec 10–16,
2026. That selected sample does not measure overflow risk.

The Codex numbers below predate excluding earlier turns' reasoning
`encrypted_content` from the estimate (2026-12-19). That ciphertext added about
140k phantom tokens to one sweep agent, so part of the Codex excess may be
gone; rerun the replay before relying on them.

**What was replayed.** In 75 session logs (excluding backups), the shipped
admission predicate reproduced all 15,369 root continuation decisions from
recorded estimates, target and summary thresholds and eligibility: 15,128
below threshold, 237 admitted and 4 above threshold with auto-compaction
disabled. The recorded runtime revisions use the same media-aware chars/4
estimator as `bd8f0dca`. This is decision replay, **not exact request
replay**: [telemetry](telemetry.md#prompt-cache-efficiency) retains no
request bodies. The gate also precedes final reminder injection. The ACP
benchmark archives include Sonnet traces, tool exchanges and scripted
usage but no complete provider request pairs with measured usage. Claude
Code/ACP has no matched calls for any model, and agent calls have no
corresponding root gate.

**Matching.** In log order, match a non-compacting `compaction-threshold-evaluated`
with a request ID to the preceding root finish and next root start/finish
in the same session, request, backend and model. Match start to finish by
call ID and check the gate baseline against the previous usage. Require
successful, complete usage and positive input (uncached plus cached, not
cumulative). Exclude ambiguous matches and an interleaved Sol turn with
overlapping calls: adjacent estimates in that turn can differ by 70,885
tokens across streams. Do not score missing or zero usage: 28 root finishes
had no usage and four reported success with zero input. This leaves 14,798
matched calls in 39 sessions, Nov 21–Dec 18, 2026.

To reproduce the table, point the offline replay at a snapshot of the
sessions directory. It reads all `20*/telemetry-log.eld` directly below
that directory, not migration backups or nested copies. The figures here
use the 75 logs through Dec 18; later records change the sample. The Lisp
reader resolves shared request IDs (`#1="…"` and `#1#`) before matching.

```sh
emacs -Q --batch -l benchmark/niwa-continuation-calibration.el \
  --eval '(niwa-continuation-calibration "/path/to/sessions")'
```

For a like-for-like comparison, require two consecutive matched gates and
matched tool completions (13,979 calls in 38 sessions). Exclude tools with
a parent ID. Match receipts and finishes by tool-use ID, or by name and
count when IDs are absent. Unmarked nested work can inflate the proxy.

- **Full** is the recorded estimate `F` of the realized request at the gate.
- **Growth** is previous measured input plus `F − previous F`.
- **Results** is previous measured input and output plus the sum of
  matched `tool-finished` result characters divided by four, rounded down.
  This proxy misses material outside the recorded strings. It does not
  establish that the previous output was replayed exactly.

Signed error is estimated minus measured input tokens per call; negative
means undercount. Error columns show mean / nearest-rank p95, rounded to
whole tokens. The last column counts underestimates and gives the largest
deficit.

| Engine / model | Paired calls | Estimate | Signed error | Absolute error | Under: count / tokens |
| --- | ---: | --- | ---: | ---: | ---: |
| Codex gpt-6.3-astra | 9,273 | Full | +34,330 / +59,386 | 34,332 / 59,386 | 7 / 2,962 |
| | | Growth | +812 / +1,572 | 866 / 1,583 | 1,580 / 3,684 |
| | | Results | +196 / +891 | 352 / 1,056 | 2,314 / 3,455 |
| Codex gpt-6.2-astra | 1,220 | Full | +26,216 / +65,166 | 26,368 / 65,166 | 21 / 19,358 |
| | | Growth | +551 / +1,753 | 658 / 1,849 | 318 / 5,190 |
| | | Results | +93 / +717 | 362 / 1,124 | 368 / 12,472 |
| Codex gpt-6.2-sol | 3,366 | Full | +71,076 / +158,450 | 71,164 / 158,450 | 77 / 4,634 |
| | | Growth | +782 / +1,725 | 855 / 1,745 | 654 / 4,621 |
| | | Results | +123 / +597 | 306 / 998 | 738 / 4,683 |
| DeepSeek deepseek-v4-flash | 120 | Full | −2,300 / −1,054 | 2,300 / 4,102 | 120 / 5,020 |
| | | Growth | −103 / +470 | 216 / 947 | 104 / 1,134 |
| | | Results | +115 / +995 | 363 / 1,012 | 33 / 1,423 |

**What drove the worst misses.** Full can carry a deficit already present
in the previous request. Growth removes that deficit but misses increases
in token density or material not reflected in the gate delta. These are
the observed differences, not tokenizer or payload diagnoses:

| Model | Worst paired Full: previous deficit → current | Worst Growth: estimated → measured increase | Worst Results: estimated → measured increase |
| --- | ---: | --- | --- |
| 6.3 Astra | 2,946 → 2,962 | 4,232 → 7,916 (two reads and shell output) | 4,461 → 7,916 (same batch) |
| 6.2 Astra | 19,403 → 19,358 | 13,989 → 19,179 (four reads and shell output) | 2,278 → 14,750 (seven wrapped WebFetch results) |
| 6.2 Sol | 3,486 → 4,634 | 31,637 → 36,258 (tool search and four reads) | 31,575 → 36,258 (same batch) |
| V4 Flash | 4,946 → 5,020 | 705 → 1,839 (wrapped tool result) | 186 → 1,609 (wrapped agent wait) |

Including calls without a comparable predecessor raises the worst Full
deficit to **19,403** on 6.2 Astra (217,074 estimated vs 236,477 measured;
even the previous input was 233,884). The gate already exceeded 201,600
but auto-compaction was disabled. No matched input exceeded its target's
usable budget; the smallest margin was 10,884. This excludes the unsent
originals of compacted requests and cannot bound future misses. Flash's
128 matched calls reached only 53,724 of 980,000 usable tokens. Just 15
paired calls across models had zero cached input; cache hits do not prove
prefix identity. The logs cannot isolate encrypted reasoning, images,
prefix edits or late additions, or validate a missing-usage fallback.

#### Exact replay

Two GPT-6.3 Astra sessions recorded with `niwa-session-debug` on 2026-12-23
contain complete requests and their measured usage. The first is a coding
session at extra-high effort without images. The second, at low effort, read
synthetic text and six PNG images up to 250,005 of 252,000 tokens.

**Full** estimates the whole request, as the size check does for a turn's first request.
**Continuation** adds the previous request's measured input and output to an
estimate of only the new material. It needs an unchanged prefix, which held for
every follow-up with usage on both sides except one after a context edit.
Errors are estimate minus measured input, in tokens; negative is an undercount.

| Session | Estimate | Requests | Mean absolute error | Lowest | Highest |
| --- | --- | --- | --- | --- | --- |
| Coding | Full | 72 | 6,213 | -11,112 | +18,367 |
| Coding | Continuation | 70 | 186 | -2,411 | +1,619 |
| Near limit | Full | 28 | 2,676 | -6,229 | +725 |
| Near limit | Continuation | 26 | 262 | -427 | -20 |

The [size check](#realized-request-size) therefore uses continuation inside a tool loop, with a
margin above the worst undercount. The table charges images by tile and leaves
the margin out. With the former flat 1,844 tokens per image, continuation near
the limit was off by up to 2,676 tokens.

A PNG costs `1.2 * ceil(width/32) * ceil(height/32)` tokens, measured from
320x240 to 6400x3200 without downscaling. Other models, including Claude, are
not measured.

## Request flow

The first automatic gate is installed as a gptel prompt transform. It
runs after skill/model overrides, mention expansion, and reminder
staging. Reminders are delivered when the provider request is realized. This order matters:

- compaction uses the effective model/backend for threshold decisions.
- source segment rotation uses the original pending user text.
- the temporary request buffer is rebuilt after compaction and receives
  the transformed pending text, including expanded mentions, for
  the actual request.

The pre-send history boundary is the later of the last assistant response
and the last structurally parsed completed fork-point record. Tool/error
history through that record remains in the predecessor even when no later
assistant prose was emitted. The source and transformed prompt buffers each
compute this boundary from their own text. Explicit continuation boundaries
still protect the current tool batch; this is not a general classification
of all trailing incomplete history as unsent input.

The pre-send estimate starts from the source chat buffer's API-corrected
baseline when present, then adds the chars/4 delta introduced by prompt
transforms. Without a baseline it falls back to the transformed prompt
buffer estimate.

The second automatic gate wraps `gptel--handle-wait` in the preset FSM
handler chain. For a root continuation with pending steering, compaction
admission is decided before steering mutates the realized payload. Request-begin,
agent mailbox messages, and deferred tool injection still run before the final
gate. The gate then estimates the realized
`info :data` payload for continuation WAIT cycles, currently the
`TRET -> WAIT` path after tool results have been injected. If the
request is below threshold, it calls the original wait handler normally.
If it is over threshold and the session is ineligible, it emits the same
one-shot skip warning as the pre-send gate and lets the continuation
proceed. If eligible, it leaves steering pending, compacts the active persisted
segment, rebuilds `info :data`, injects the pending steering into that
post-compaction provider boundary, and then calls the shared provider wrapper.
That wrapper injects and commits reminders only after any rebuild, immediately
before calling the original wait handler, so staged events cannot be
committed into a payload that compaction later discards.

With an active [working selection](adr/0142-edit-the-working-selection.md),
root continuation compaction protects the current batch from its recorded
start. This can summarize more of the current turn than the ordinary last
response boundary. The summary includes the selection as a unit, even if a
moved exchange would otherwise straddle the retained tail. Notes enter the
summary as assistant evidence, not as Org controls. Archive ranges still refer
to the original transcript. When rebuilding the request, normalize pending
tool roles before checking retained provider fragments, just as on save.

Continuation compaction supports the active persisted session segment and a
persisted sub-agent transcript. With automatic summaries enabled, agent
compaction is considered only in the agent FSM's continuation `WAIT`,
after the preceding response and tool result
have settled and immediately before gptel would send the follow-up request.
Initial requests and streaming responses are never interrupted.

The shared compaction runner owns admission, source selection, tail rules,
retries, and hooks for both targets. The context-summary generator owns the
tool-free request, complete-request preflight, validation, and cancellation.
The runner also owns retry-backoff timers: settlement cancels the current
timer, and stale timer, `PreCompact`, summary, or application callbacks are
inert.  A successful target application is the commit point: cancellation is
then inert while `PostCompact` owns context and view completion, and its
callback settles the run once.
The private
target adapter supplies the protected transcript bounds and target-specific
persistence, display, continuation, and failure operations.  Agent hooks run
with the parent session, workspace, and invocation; their payload uses the
canonical agent path as `:origin`, the stable canonical transcript as
`:transcript-path`,
and `"auto"` as `:trigger`.  Model-visible `PreCompact` additions retain their
ignored audit record beside the summary.

For a persisted agent, the original `* Agent Task:` block remains verbatim.
The latest direct follow-up task or delivered MAIL from its immediate parent
also survives verbatim outside the generated summary. The harness selects it
from canonical transcript spans after the agent's own task marker, not from
inherited context, peer mail, quoted control text, or synthetic prompts that
wake an idle agent or continue a parked turn.
If the preserved tail or pending text already contains it, no extra copy is
inserted. This survives repeated compaction and transcript restoration without
another persisted state field. Native child compaction uses the same local
transcript preservation; Claude still owns its external history and summary.
Only older agent-owned history is summarized; parent goal state, session-wide
skill history, and touched-file reminders are excluded.  Before rewriting,
niwa synchronously saves the full live transcript and copies it to the next
unused sibling such as `explorer.compact-0001.chat.org`.  It then rewrites the
same canonical `.chat.org` file as task plus anchored summary plus configured
recent tail, rebuilds the pending request from that live buffer, and resumes it
once.  Activity temporarily reports `Compacting...` and then returns to the
ordinary continuation status.  Agent compaction emits neither the main-session
file reminder nor the long-thread accuracy warning.

An agent need not have emitted prose after its task to be eligible.  Tool-only
turns anchor the compactable body at the first reasoning or tool span.  During
a continuation `WAIT`, the tool-use ids still held by gptel identify the current
batch; that batch remains verbatim as pending text while older completed tool
cycles can be summarized.

A forked transcript can contain ancestor `* Agent Task:` headings before the
child's own task. The child's initial heading carries its canonical path in an
ignored Org property drawer; follow-up headings do not. Niwa marks the initial
heading at insertion and saves its body-relative offset in that agent's
sidecar entry. Only the marked heading with the matching path can anchor
selection or compaction. A literal drawer in inherited text cannot grant
access. On first compaction, inherited context enters the summary input
rather than the rewritten transcript. With a working selection, use only
selected content through the cut. Do not copy an omitted task, summary or
mail back from the original transcript. Retain the host's task anchor even
when the assignment text is gone.

Later continuation compactions update the existing anchored summary in place:
the previous summary is supplied as authoritative retained context, the latest
complete turns are merged into a replacement summary, and the original task
block plus configured recent tail stay intact.  Every pass archives the current
canonical transcript to the next collision-free numbered sibling, so a second
pass creates `compact-0002` from the post-first-compaction transcript before
rewriting the same canonical path again.

If agent summarization or application fails, the continuation is not sent.
The agent FSM enters its normal `ERRS` transaction so transcript finalization
and the terminal callback deliver the ordinary bounded, transcript-backed
error result to the parent exactly once.  The terminal transition clears the
temporary compaction activity before reporting `error`.

An ephemeral agent cannot satisfy the archive contract, so summarizer-only
pressure does not trigger compaction or termination.  It continues while its
target model remains below threshold and enters the same terminal error path
without rewriting its buffer at target pressure.  A persisted agent whose
protected task and recent tail leave no older prefix follows the same pressure
rule: continue below target pressure, terminate without sending at target
pressure.

Archive creation happens before any live-buffer rewrite.  Failure to create the
numbered archive leaves both the canonical transcript and live buffer intact;
if a later local application step fails, the complete pre-compaction archive
remains available for recovery.  These local eligibility, preflight, hook,
abort, and application failures are non-retryable.  Only summary request
failures receive the existing maximum of three identical attempts.

Portable agent eligibility uses publication or owned-staging membership on local
and remote targets alike, without requiring a fixed canonical transcript file.
Numbered agent archives retain their physical recovery copy before a rewrite.
They are recovery artifacts, not transcript identities.
They are deliberately absent from the session sidecar, session browser, and
retention index.  They remain owned by the original session directory and are
removed with it by normal session cleanup.  Session Forks copy only canonical
agent transcripts referenced by the fork's sidecar; they do not copy numbered
archives.

Context-summary requests disable tools, inherit the current session's streaming
choice, accept both streamed and one-shot provider delivery, and use the
`summarization` workload policy from the session's `niwa-model-workloads`.
Failures retry up to three attempts with exponential backoff. Every retry
reacquires current `PreCompact` policy before sending the otherwise identical
summary request. After three failed compaction runs (each with up to three
summary-request attempts),
`niwa--compact-auto-disabled` prevents further automatic attempts in
that buffer.

After `PreCompact`, niwa preflights the tool-capped summary body and the
complete system prompt, including hook additions, against the summarizer's
usable context.  A locally oversized request fails without gptel dispatch or
retry.  Ordinary gptel request failures still retry the identical request up
to three times.

The preflight uses a byte-aware estimate: it charges non-ASCII content more
conservatively than the ordinary chars/4 estimate while retaining that ratio
for the estimated ASCII portion. It is not a provider tokenizer and cannot
guarantee that an admitted request fits. A local refusal is classified `size`,
does not retry, and does not count toward disabling auto-compaction. A provider
context-limit refusal follows the ordinary request-failure path and can retry
the same oversized payload before the run fails.

If automatic compaction finds no old body to summarize because the threshold
is reached entirely by the protected tail, it sends the original request only
while the target model remains below its own threshold.  At target pressure it
blocks the pending request.

If automatic compaction fails, niwa warns with
`Auto-compaction failed; request not sent: ...`. For continuation WAIT
cycles, the overflowing follow-up request is not sent after a failed
compaction.

## Context-summary generation

The shared prompt lives in `prompts/context-summary/summary.md`. The generator
receives a frozen evidence string rather than transcript roles and does not
receive workspace configuration, environment, memory, tools, or main/agent
role content. Every continuation summary has these headings exactly once and
in this order:

- Scope
- Constraints & Preferences
- Work & Evidence
- Key Decisions
- Open Questions & Risks
- Critical Context
- Relevant Files
- Skills Invoked
- Next Steps

The generator also supports task-focused handoffs. A handoff shares the first
eight headings but omits `Next Steps`; it treats separately supplied focus data
as authority rather than turning unresolved source work into an assignment.
For Plan, the focus contains the exact accepted plan and implementation-only
instructions, while the projected evidence replaces the accepted proposal with
a labelled omission marker. An anchored continuation summary is ordinary
handoff evidence, not authoritative previous-summary state. Missing,
duplicated, reordered, unexpected, or purpose-inappropriate headings fail
validation.

The same request generator also accepts purpose `digest`, using
`prompts/context-summary/digest.md` and the four headings Done, Learned,
Surprised, and Unfinished. Digests are factual bullet lists, bounded to 16 KiB
of UTF-8 output, with at most 4,000 requested output tokens (or the configured
lower limit). Supported token-limit fields are clamped on gptel's final
provider payload. Providers without server-side token control, including Codex
OAuth, retain the client byte bound and caller-owned timeout; these are not a
server billing limit. Oversized
streaming output is aborted without retaining further chunks. Callers may
supply frozen model policy and receive completion after their source buffer
has died. Capture, persistence, timeouts, and retries remain caller-owned.
Digest generation does not replace or weaken continuation compaction.

Root compaction selects a durable completed-work checkpoint during preparation
and seals that exact checkpoint only after successful summary application.
The checkpoint contains pre-compaction evidence and local notes; sealing does
not inspect the replacement summary. A failed attempt leaves the checkpoint
unsealed. Agent compaction does not capture or seal root work. Journal storage
failures report separately and do not fail compaction. Success queues a
background digest opportunity after the caller returns; it does not wait for
the digest before settling compaction.

The transcript module preserves selected model-visible ordering as labelled
user, assistant, reasoning, tool-call, and tool-result evidence. It excludes
hidden UI and audit data, caps tool content while keeping structures balanced,
and replaces native media with textual kind/MIME/path placeholders. Transcript
text and hook additions remain untrusted evidence below the fixed prompt.
`skill` results are exempt from the ordinary output cap: they carry authored
instructions that must remain available as evidence after cold resume loses
the live invocation records. For live eval only the skill prefix identified
by that call's render data is exempt; the remaining Lisp output stays bounded.
Later user retirement/correction remains in its
original conversation order. Full instruction results count toward the existing
generator input-size gate; they are not promoted to summarizer instructions.

On first compaction the prompt asks the model to create a new anchored
summary. On later compactions it provides the previous leading summary
and asks the model to update it. The update prompt treats the previous
summary as authoritative retained context: still-true details must be
kept, stale or contradicted details removed, and new facts merged in.
This is important because older segment contents are no longer present
in the model-visible prompt except through the previous summary.

User messages remain ordinary conversation history. Unresolved requests are
retained as actionable next steps; once the history shows a request is
satisfied, later summaries retain only its resulting state, outcome, or
evidence under completed work. This rule also applies when updating an older
summary, so repeated compaction cannot revive completed steering as a standing
instruction. If the summarized history ends in an unanswered user-facing
question or imperative, its exact text is retained in Critical Context or Next
Steps so the next model can continue it unchanged. There is no separate
carry-forward path for raw or injected user
messages. Recent-tail preservation is unchanged.

Relevant skill invocation records from the target conversation are appended as
provenance evidence, including their recorded prepared bodies, source paths,
and conversation identities. Compaction does not reread a possibly changed
`SKILL.md`. Invocation records describe history, not current activation: the
summary must preserve applicable obligations and later user corrections or
deactivation without reviving completed or retired guidance. Missing bodies or
uncertain applicability remain explicit gaps.

These records supplement the transcript in a live session; the record list is
not persisted in the session sidecar. After cold resume, retention depends on
the restored transcript and its existing summary. Prepared bodies are not
silently truncated to fit; they count toward the generator's existing input
size gate, which can reject an oversized request. This preserves evidence for
the generator but does not mechanically guarantee a model's summary fidelity.

The durable Goal record remains the authority for Goal lifecycle state.
Fresh Goal context is derived from that record after compaction; delivered
context can remain in the transcript, but does not control the Goal. Summaries
preserve discoveries, constraints, decisions, progress, evidence, and unresolved
next steps rather than serving as a serialized Goal record.

## Tail preservation

Compaction summarizes only the old body and preserves a recent tail
verbatim. The tail starts at the newest complete turn boundary that fits
both constraints:

- target turn count: `niwa-compact-evidence-tail-turns`, default 2.
- budget: `niwa-compact-evidence-tail-budget` of usable context, default
  0.25.

The budget is a hard maximum, so preserved turns are dropped until the tail
fits -- including the last one. A single agentic turn is one turn no matter
how many tool calls it makes, and one that outgrows the budget on its own is
compacted rather than preserved: preserving it would leave the summarizer an
empty history region and fail the request with "No compactable history
remains at target pressure".

The text before the first turn start, such as a child's own task and the work on
it, is preserved only together with every later turn.

In a [sealed transcript](sessions.md#sealed-transcript-parts) the boundary and the
tail may lie in the parts. Compaction reads these from the newest backwards until
the budget is covered. A transcript without a response or completed fork point has
nothing to compact, sealed or not.

Response boundaries and preserved-tail turn starts are derived from
`niwa-transcript-segments`. A turn start is the first real
user prompt line after an assistant response, excluding gptel-owned
tool/reasoning/summary scaffolding, so clipped or restored org markers do
not create fake preserved turns.

Compaction consumes the transcript module's detailed structural types rather
than maintaining an independent control-form classifier.

Former directive turns in old sessions participate as ordinary conversation
turns in summary requests and preserved tails. There is no directive-boundary
filter or special turn identity.

Tool blocks in both the preserved tail and summary request body are made
structurally safe under character caps: persisted `#+begin_tool` /
`#+end_tool` markers stay balanced, large string arguments are shortened as
readable Lisp data, and visible result bodies are truncated by character caps:

- `niwa-compact-evidence-tail-tool-output-max`
- `niwa-compact-evidence-body-tool-output-max`

The current unsent prompt is kept outside the summarized body. For
auto-compaction it is reattached after the new summary and preserved
tail, then the original request proceeds. If touched-file references
were omitted, the current auto-compacted request also receives a
one-shot reminder to re-read files before relying on exact contents.
Auto compaction includes files touched during the in-flight turn --
they are stamped with the reserved turn number above the committed
count, and a mid-request compaction summarizes exactly their evidence
-- while manual compaction lists only files older than the preserved
tail. That reminder is current-request state injected while rebuilding
or realizing the compacted prompt; it must not be queued into the
session pending-reminder FIFO, which would deliver it to a later turn.

## Segment integration

Persisted sessions use split-on-compact:

1. Capture the current segment without the unsent pending prompt. File-workspace
   sessions save that predecessor before replacing the live buffer.
2. Advance `niwa-session-current-segment` and build the successor in a temporary
   buffer.
3. Publish according to the session's authority profile. Portable project sessions
   commit the finalized predecessor, successor, instruction artifacts, and sidecar
   together through one immutable publication head. File-workspace sessions
   publish the successor through a same-directory atomic rename, write the
   finalized predecessor, then commit the matching sidecar before saving
   instructions. Both profiles index the exact finalized predecessor text.
4. The publication helpers repoint the data buffer's complete visited-file
   identity. Restore the pending prompt only in the live buffer, outside the
   persisted contents.

For saved exchange citations, rotation records `NIWA_INHERITED` in the
successor drawer: the character count and SHA-256 of the summary and copied
tail, measured after the drawer. This identifies even a partial copy without
matching text or counting prompts. Only this verified prefix is skipped when
joining the original exchange. An identical later response remains evidence.

Rotation never saves through a dynamically rebound `buffer-file-name`.
Automatic compaction therefore cannot enter Emacs's interactive
supersession or backup-file prompt paths while publishing the successor
segment.

Manual and automatic root compaction mutate transcript segments only. The live
session retains pending steering, queued follow-ups, FIFO order, delivery
pause, and failure pause unchanged; the session sidecar persists them as usual.

Old segment files remain on disk and stay available through
`niwa-rewind`. The live view skips the leading summary block when
rendering the visible transcript and shows a collapsed
`--- conversation compacted --- ▸` row (`▾` while open) in its place, while the summary remains
model-visible for future requests. Expanding the row shows what the model
received: the handoff preface, including the native Claude label, and the
summary, without the block's wrapper lines. Its body is built only when
opened, and the fold state follows the ordinary source-backed rules. Every
engine writes the same summary block, so gptel, native Claude and agent
compaction share one row, and older compacted sessions need no migration.
Expanded tool rows surviving in the preserved tail
remain expanded after the view rebuild; rows archived with the old segment
do not transfer their disclosure state into the successor.
Agent compaction rewrites the agent's conversation buffer in place, so its
completion also rebuilds every open transcript view of that agent and
re-anchors live streaming to the preserved tail. A view left on its old
projection would otherwise treat the rewritten buffer as the in-flight turn.
Agent inspection shows the same collapsed row, retaining the task anchor, in
both live and saved transcripts. Summary discovery runs only during
full-history preparation; ordinary streaming does not rescan history for it.
Only producer-owned ignored wrappers establish an agent summary's ownership;
literal tagged summary examples in task text remain visible.

Continuation after compaction resets gptel's stream insertion state at the end
of the new transcript. Response, reasoning, and tool output therefore follow
the summary and preserved tail, even when rotation collapsed the previous
request's markers to the buffer start.

Copied Agent contexts read this effective live representation rather than the
segment archive. `all` copies the complete current buffer. A positive
last-N fork copies the leading summary anchor, including an agent transcript's
original task anchor, plus N recent live turns. `none` copies no conversation
context. Because the snapshot never reads finalized segments, summarized raw
turns cannot reappear in a child conversation.

Compaction does not stop or replace managed executions. Completion updates the
original bash row when that row survives in the preserved tail. If rotation
explicitly archives a completed row, the new segment receives a hidden durable
`execution-completion` audit record. A running row is replaced before segment
publication by a durable `execution-archive` record containing its structured
render data. `niwa-execution-transcript.el` owns this protocol for both
compaction and live terminal settlement; settlement atomically changes it to
`execution-completion`, while resume changes a stale archive to `lost`. The
captured owner mailbox continues to provide the model-visible notification.
Archive intent comes from the concrete tool rows removed by compaction, not a
session counter. Archive preparation gives live render data precedence and
reads retained archive records at most once per preparation, on the first
missing live row. Its lookup is local to that operation; later preparations
observe the current transcript afresh. This avoids decoding the full history
again for every tool without retaining stale execution state.
On resume or fork, a completion/archive record in a newer
segment also supersedes the historical running row left in its predecessor, so
the two copies cannot produce contradictory terminal states. A live archive
record removed by a later compaction is carried into the next segment again;
it remains durable across any number of rotations until terminal settlement.

Archived terminal settlement follows the session's authority profile. Project
sessions read the authoritative artifact and publish the completion with the
sidecar in one immutable head, through both local and TRAMP access. Their fixed
transcript paths are caches. File-workspace sessions use an atomic file write.
The live transcript changes only after persistence succeeds, and pending prompt
text in that buffer is not included in the persisted replacement.

Persisted summary blocks include a short model-facing handoff prefix
before the anchored Markdown summary. The prefix tells the resumed model
to build on the prior work and avoid duplicating it. When a later
compaction uses the leading summary as `<previous-summary>`, niwa
strips that prefix so the summarizer receives only the anchored summary
content.

Root summary detection checks only the first content after whitespace and the
optional initial property drawer. It scans drawer delimiters directly, so large
metadata and summary markers quoted later in a conversation cannot overflow the
regexp matcher or become the segment's summary.

## Defcustoms

Model context budgeting lives in `niwa-models.el`, because every
model-facing workload shares it:

- `niwa-model-context-limit` (default `nil`, fallback for missing model metadata)
- `niwa-model-reserve-tokens` (default `20000`)

Compaction-specific settings follow their owners:

- working context: `niwa-compaction` (default `t`)
- facade: `niwa-compact-auto` (default `t`)
- estimation: `niwa-compact-estimation-token-threshold` (default `0.80`)
- estimation: `niwa-compact-estimation-image-token-estimate` (default `1844`)
- evidence: `niwa-compact-evidence-tail-turns` (default `2`)
- evidence: `niwa-compact-evidence-tail-budget` (default `0.25`)
- evidence: `niwa-compact-evidence-tail-tool-output-max` (default `4000`)
- evidence: `niwa-compact-evidence-body-tool-output-max` (default `8000`)
- target: `niwa-compact-target-file-reference-reminder-limit` (default `20`)
- run: `niwa-compact-run-warn-on-completion` (default `t`)
