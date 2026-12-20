# Hooks

Hooks run configured automation at niwa lifecycle and tool boundaries.
Use them for policy checks, formatting, linting, context injection, and
notifications. Command handlers receive JSON; native Elisp handlers receive
a niwa event plist. The [architectural rationale](adr/0066-hooks-follow-lifecycle-boundaries.md)
explains the event boundary and ordering choices.

## Hook execution flow

```mermaid
flowchart TD
    A[Stable niwa lifecycle event] --> B[Collect configured hook layers in precedence order]
    B --> C[Match event and target]
    C --> D[Run handlers in order]
    D --> E{Decision returned?}
    E -- No --> F[Continue]
    E -- Block or deny --> G[Surface reason and stop supported operation]
    E -- Context or rewrite --> H[Apply allowed mutation]
    H --> F
    F --> I[Record hook log]
    G --> I
```

## Event set

Supported events and their control effects:

| Event | Fires | Matcher | Control |
| --- | --- | --- | --- |
| `SessionStart` | root context epoch begins | source (`startup`, `resume`, `clear`, `compact`, `rewind`, `restore`, `fork`) | add context only |
| `UserPromptSubmit` | before a root or retained-agent task input is sent | none | block, add context, rewrite prompt |
| `UserPromptExpansion` | before a user `$skill` expansion reaches the model | none | block, add context, rewrite prompt |
| `PreToolUse` | after validation, before execution | tool name | deny, stop the turn, add context, rewrite args |
| `PermissionDenied` | once after a final tool denial | tool name | add feedback/context only |
| `PostToolUse` | after handler and result shaping | tool name | stop the turn, add context, replace result, mark feedback |
| `PostToolUseFailure` | after a handler reports or signals failure | tool name | stop the turn, add context, replace result |
| `PreCompact` | before manual/automatic compaction | trigger (`manual`, `auto`) | block, add context |
| `PostCompact` | after compaction completes | trigger | notification/logging |
| `SubagentStart` | once before a retained-agent identity is published | agent role | block, add context |
| `SubagentStop` | after each retained-agent turn reaches terminal status | agent role | notification/logging |
| `Stop` | after a successful top-level assistant turn | none | notification/logging |
| `StopFailure` | after an errored or aborted top-level assistant turn | none | notification/logging |
| `SessionEnd` | once per live root session epoch: data buffer killed or Emacs exits | reason (`kill-buffer`, `exit`) | notification only |

## Config shape

Persistent hook configuration accepts Lisp data and JSON.  Lisp is
idiomatic for Emacs users and can name Elisp functions naturally; JSON is
natural for shell-heavy hook configs and easier to share with other agent
tools.  When both files are present in the same layer, load and merge both
additively in documented order.

Lisp shape:

```elisp
((PreToolUse
  ((:matcher "bash"
    :hooks ((:type command
             :command ".niwa/hooks/block-rm.sh"
             :timeout 10
             :description "Block destructive rm")
            (:type elisp
             :function my-niwa-bash-policy)))))
 (PostToolUse
  ((:matcher "apply-patch"
    :hooks ((:type command
             :command ".niwa/hooks/format-changed-file"
             :timeout 30))))))
```

Configuration sources:

- `niwa-hook-rules`: user defcustom, Emacs-local.
- `~/.agents/hooks.el`, `~/.agents/hooks.json`,
  `~/.niwa/hooks.el`, and `~/.niwa/hooks.json`: user files,
  shareable across projects on one machine.
- Activated plugin manifests may contribute hooks only after the user
  approves them in the workspace trust review or explicitly in `/plugin`.
  Niwa reads the Codex default `./hooks/hooks.json` when the manifest
  omits `hooks`, or the manifest `hooks` field when present. That field
  must be a single path.
- `<workspace>/.agents/hooks.el`, `<workspace>/.agents/hooks.json`,
  `<workspace>/.niwa/hooks.el`, and
  `<workspace>/.niwa/hooks.json`: project hooks, trusted per
  workspace.
- Skill frontmatter `hooks`: scoped to a command invocation. Project skill
  declarations require exact workspace/path/content trust. Instruction
  preparation ignores this field. In fork commands, a local `Stop`
  declaration is normalized to `SubagentStop`.
- Agent definition `:hooks`: scoped to invocations of that registered
  agent.  A local `Stop` declaration is normalized to `SubagentStop`.
- Session/request/invocation hook lists: transient programmatic layers.

Hook handlers run from lower-precedence roots to higher-precedence roots
so later rewrite fields preserve the package-wide resource precedence.
Layers merge additively in this order: `niwa-hook-rules`, user
`.agents/hooks.el`, user `.agents/hooks.json`, user
`.niwa/hooks.el`, user `.niwa/hooks.json`, enabled plugin hooks,
trusted project `.agents/hooks.el`, trusted project `.agents/hooks.json`,
trusted project `.niwa/hooks.el`, trusted project
`.niwa/hooks.json`, session, request, and agent invocation. Command-skill
hooks are folded into the owned request or agent invocation. Deny decisions
remain restrictive across all layers.

Within a file layer, `.el` runs before `.json` when both exist.  Ordering only
matters for hooks that rewrite tool input or results, so this order is kept
deterministic.

JSON shape:

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "bash",
        "hooks": [
          {
            "type": "command",
            "command": ".niwa/hooks/block-rm.sh",
            "timeout": 10,
            "failClosed": true
          }
        ]
      }
    ]
  }
}
```

## Matching

`matcher` is event-specific.  For tool events it matches the niwa tool
name (`bash`, `read`, `apply-patch`, `agent-start`, MCP names when wrapped).
For agent events it matches agent role.  For compaction it matches
`manual` or `auto`.

When upgrading, replace `ApplyPatch` with `apply-patch` in your own hook
matchers (including alternatives and regexps) and command checks of the tool
name. Check user, project and plugin hooks before allowing edits: a stale
matcher skips the command even when `failClosed` is set. Session migration
does not rewrite hook files, Lisp configuration or custom role definitions.
It does update exact tool matchers in saved agents. See the
[complete name mapping and refusal rules](sessions.md#explicit-session-migration).

Matcher rules:

- nil, empty string, or `"*"` matches all.
- strings containing only letters, digits, `_`, `-`, and `|` are exact
  names or pipe-separated exact alternatives.
- any other string is an Emacs regexp. Tool events match case-sensitively;
  other events inherit the current buffer's `case-fold-search`.
- a regexp that does not compile is dropped with a warning naming its event,
  so a typo cannot abort the lifecycle event the group was configured under.

Handler-level `:if` predicates are unsupported.

## Handler types

`command` runs a shell command with JSON input on stdin and captures
stdout/stderr.  Execution follows the configuration resource's origin:

- trusted project-file commands run on the session target from the workspace
  root through the target's Emacs file handler;
- user defcustom commands run locally from `user-emacs-directory`, user-file
  commands run locally from the directory containing the user hook file; and
- plugin commands keep their origin's execution target, but use the captured
  event `:cwd` as their working directory. If unavailable, they fall back to the
  session working directory, then the workspace root, then the plugin origin
  directory. Each candidate must belong to the plugin's execution target;
  candidates on other targets are skipped. A client-local plugin in a remote
  session therefore remains local in its plugin root.

Plugin origin validation is independent of working-directory selection: a
workspace cwd cannot make a foreign-target plugin valid. Project-file and user
hooks keep the working directories listed above.

Commands executed on a remote session target inherit that target's shell
environment.  Niwa does not forward the client's `process-environment`;
project plugins receive only their deliberate compatibility variables in
addition to the target environment.  Client-local user and plugin commands
continue to inherit the client environment.

Loaded handlers retain `:source-file` and `:source-root` metadata so dispatch
does not infer origin from the event cwd or copy executable code between
machines.  Project-relative commands such as
`.niwa/hooks/block-rm.sh` therefore resolve consistently regardless of the
session cwd.  A command handler without trusted project, user, or plugin
provenance is refused before launch.  Default timeout is 30 seconds with a
global cap, armed as soon as the child exists rather than after its stdin is
written. Remote commands acknowledge startup before niwa writes JSON: this
prevents the preceding transport shell from reading ahead into input and
discarding it on `exec`. Waiting for that acknowledgment uses the same timeout
and cancellation ownership; the internal acknowledgment is not hook output, and
event payloads remain on stdin rather than in process arguments.
Whatever settles a command handler — exit, timeout, request
cancellation, or a failed stdin write — leaves no child running and writes
one log entry. If the child exits before the stdin write, its exit status
determines the decision. A cancellation logs status `cancelled` and closes the
event's telemetry span without running the remaining handlers or the
caller's continuation, because the request that owned them is being torn
down. Cancellation also stops command startup before preparation or launch;
resources returned after cancellation during yielding startup are released.
`Stop`, `StopFailure`, and `SessionEnd` handlers remain independent of request cancellation
and retain their own timeout. Command completion waits for idle transport before
advancing the handler chain when its sentinel interrupts remote I/O. The first terminal result is
retained, the child is released immediately, and request cancellation remains
effective while that continuation is queued. This applies to local predecessors
too, because a later handler may be remote. Remote command exit handling runs
after TRAMP drains stderr; local command exit handling drains its separate
stderr pipe up to the output cap or a 50 ms drain budget, so a surviving writer
cannot monopolize exit handling even with truncation disabled. Both preserve final diagnostics before logging
or building a block reason. Each
stdout/stderr stream is capped by `niwa-hooks-command-output-max-chars`
before parsing decisions or writing log previews, so noisy hooks cannot
inject unbounded output through `updated_result` or block reasons.

Other commands dispatched while writing a hook's input keep their own
environment. Only the plugin command receives these compatibility variables:

- `PLUGIN_ROOT`, `CLAUDE_PLUGIN_ROOT`, and `NIWA_PLUGIN_ROOT` point at
  the plugin root.
- `PLUGIN_DATA`, `CLAUDE_PLUGIN_DATA`, and `NIWA_PLUGIN_DATA` point at
  `<workspace>/.niwa/state/plugin-data/<plugin-name>` and are created before
  the command starts.

Plugin scripts and bundled resources must be located through a plugin-root
variable, for example `"$NIWA_PLUGIN_ROOT/scripts/check.sh"`, not a relative
installation path. The working directory identifies the conversation's work;
it does not relocate the plugin root or change the root/data environment values.

For a project plugin on a remote target, all six values use target-native
paths.  A plugin root naming another execution target is refused before the
command process starts.  The model sees only a fixed reason; the host and
path details stay in the hook log.

A client-local plugin in a remote session receives the three root variables
but not the three data variables: its workspace data is authoritative on the
target, and a local command cannot consume a TRAMP file name.  Target identity
and target-native workspace facts remain available in the JSON event input.

Codex plugin `apps` and `mcpServers` manifest fields are not loaded by
the hook subsystem. They are unsupported plugin components.

`elisp` calls a function with one event plist argument.  Functions may
return nil or a decision plist.  Elisp hooks are trusted in-process code
and should usually be configured by the user, packages, or skills rather
than accepted blindly from untrusted project files.

Native abnormal `*-functions` hooks and declarative `elisp` handlers enter
one ordered handler engine. Native functions are represented as Elisp handler
records ahead of the declarative layers while retaining Emacs buffer-local,
global-inheritance, and hook-depth ordering. The shared engine owns decision
normalization, one log record per handler, serial payload mutation, decision
merging, error policy, and event-specific terminal short-circuiting. Normal
zero-argument `niwa-session-start-hook` and `niwa-session-end-hook`
remain notification hooks outside this decision engine.

Only `command` and `elisp` handlers are supported.

## Input and output

Every event plist includes these keys; values can be nil when no session or
turn is available:

- `:hook-event-name`
- `:session-id`
- `:transcript-path`
- `:cwd`
- `:workspace-root`
- `:model`
- `:turn-id`
- `:origin` (`/root` or a canonical retained agent path)

Tool events add:

- `:tool-name`
- `:tool-use-id`
- `:tool-input`
- `:raw-result` for post events, before persistence/truncation and
  render-data shaping
- `:result` / `:tool-response` for post events, containing the current
  result with UI-only render data removed and media represented for hooks.
  Provider output persistence/truncation happens afterward.  Both names are provided; `:tool-response` is the documented
  hook payload field, while `:result` is kept as an Elisp convenience.
- `:error` for failure events

Prompt events add:

- `:prompt`: the user prompt about to be sent
- `:display-text`: optional view-facing text used when the actual prompt is
  generated from another source, such as an inline skill invocation
- `:skill-name` and `:arguments` for `UserPromptExpansion` when the prompt
  came from a `$skill` invocation

Compaction events add:

- `:trigger`: `"manual"` or `"auto"`
- `:tokens-before`
- `:aggressive`
- `:instructions` for `PreCompact`
- `:summary` and `:tokens-after` for `PostCompact`

Sub-agent events add:

- `:agent-path`
- `:role`
- `:description`
- `:transcript-relative-path`
- `:prompt` for `SubagentStart`
- `:status` and `:terminal-reason` for `SubagentStop`

Top-level terminal events add:

- `:status`, currently `completed`, `error`, or `aborted`
- `:terminal-reason` for `StopFailure`

Command handlers receive the same data encoded as JSON with snake_case
keys.  Their `cwd`, `workspace_root`, and `transcript_path` values are
target-native paths.  Remote file names nested in `tool_input` are target-native
too, while ordinary strings such as bash command text are unchanged.
`execution_target` contains the session's structured target identity.  This
lets a local user or plugin hook reason about a remote event without receiving
a client-specific TRAMP prefix or pretending to have a remote process cwd.
Elisp handlers receive the plist directly, with Emacs-qualified paths and
`:hook-handler` holding the normalized handler metadata for declarative
handlers.

Decision plist fields:

- `:continue nil`: stop processing where supported. From a tool event it ends
  the turn at the current tool boundary (see below).
- `:stop-reason`: user-facing reason.
- `:system-message`: user-visible warning/status.
- `:additional-context`: developer/model context to inject into the next
  request or current tool feedback, depending on event.
  For `PreToolUse`, delivery is in the eventual tool result, after the current
  attempt. Use denial or input rewriting when the current action must change;
  a textual instruction cannot retroactively constrain execution.
- `:permission-decision`: `deny` blocks a `PreToolUse` call.
- `:permission-reason`: model-facing reason for a denied call.
- `:updated-input`: replacement prompt text for `UserPromptSubmit` and
  `UserPromptExpansion`, or replacement tool args for `PreToolUse`.
  Prompt rewrites create a hook audit surface attached to the submitted
  user turn.  The audit surface records the hook event, optional
  system-message/reason detail, and original versus submitted text;
  it does not need inline diff review UI.  Tool argument rewrites create
  a hook audit surface attached to the affected tool attempt, recording
  original and updated args.
- `:updated-result`: replacement result for post-tool events.
- `:suppress-output`: unsupported; returning this field produces a hook error.

Command exit code handling:

- exit 0 with empty stdout: success, no decision.
- exit 0 with JSON stdout: parse as decision.
- exit 2: deny/block/continue according to event, using stderr as reason.
- other non-zero exit or termination by signal: hook failure. Log it and fail
  open unless the handler is explicitly configured as fail-closed.

Handlers may set `:fail-closed t`.  For those handlers, timeout,
unparseable required output, or non-zero failure blocks the triggering
operation with a hook-failure reason.  That reason is a fixed niwa message,
such as the timeout or exit status; raw output, parse errors and exception
text stay in the hook log.  The default remains fail-open so a
broken formatter or notification script does not strand normal work.

## Pipeline integration

The tool pipeline shape is:

```
validate
-> PreToolUse hooks
-> normalize paths and prepare addressed resources
-> native state and draft checks
-> capture mutation coverage and optional snapshot
-> handler and render transform
-> PostToolUse / PostToolUseFailure hooks
-> provider projection: hook/repair context, oversized-output persistence,
   Goal warnings, and render/media attachment
```

`PreToolUse` sees validated arguments and may block the call, add advice,
or rewrite arguments. Rewritten arguments are validated again. bash command
review is opt-in: configure a `PreToolUse` hook for bash. It can block the call
or advise the model; it does not mediate arbitrary live Lisp.

`PostToolUse` runs after the handler and render transform, before provider
projection, and receives `:raw-result`, `:tool-response`, and `:result`.
The latter two contain the current feedback; subsequent provider projection
can add context or persist oversized output. `:raw-result` is available
for audit, formatting, redaction, or repair hooks that need the handler's
original output.  Post-tool hooks cannot block already-completed tool side
effects; they may replace feedback with `:updated-result` or add context.
For `skill` inside live eval, rewrite the `skill` child's result to change
both the Lisp value and the independently delivered guidance. Rewriting the
outer `eval` result changes the expression output, not completed child deliveries.

A `:continue nil` decision from `PreToolUse`, `PostToolUse`, or
`PostToolUseFailure` stops the turn, matching Claude Code's `continue: false`.
`PreToolUse` still denies its tool call. The turn then ends at the current
tool boundary: the batch's tool results are recorded and the turn settles
normally instead of sampling the model again. On a root turn an active Goal
is paused with the stop reason, because continuation would otherwise restart
the stopped work. An agent's stop ends only that agent turn, and its result
ends with `[Stopped before a final answer: EVENT hook stopped the turn:
REASON]`, so the parent can tell the stop from an answer and send the agent a
message to continue. A fail-closed handler's failure, including its timeout,
is such a decision too. When several handlers run, any
stop wins: a later `continue: true` does not cancel it.
A Claude Code agent's stop that Emacs never decided gets the same note: when
Emacs does not answer the native hook bridge in time, the bridge itself
returns `continue: false` and Claude ends the turn. Claude reports that
decision in its `hook_response` receipt (`includeHookEvents`), and niwa
labels the agent's result from the receipt's `stopReason`. The bridge still
stops whenever Emacs cannot answer; only the label is new.
If the root is carrying out a delegated assignment, it sends the stop reason
to the requester as that assignment's report. Retrying the turn does not
send a second report for the same assignment.
Only a handler execution reaches a post-use hook: canonical success emits
`PostToolUse`, while explicit or signaled handler failure emits
`PostToolUseFailure`.  Validation, native-check, and aborted-interaction
failures emit neither.
`PostToolUse` and `PostToolUseFailure :additional-context` attach their
hook audit surface to the affected tool transcript result because that is
the feedback they modify.  The hidden audit block is stripped at
`gptel--parse-tool-results` before any model-bound tool result is built.

Hook steps must read session/workspace/default-directory from the pipeline
context, matching the existing rule for all post-handler steps.
The hook owner supplies tool-context accumulation, audit construction, and
dispatch in the captured buffer. The pipeline and native tool checks both use
those operations.

## Lifecycle integration

`UserPromptSubmit` runs in the data buffer context after any deterministic
skill plan has fully prepared its bodies, placeholders, and hidden instruction
context, but before the view renders or forwards the prompt to `gptel-send`.
Queueing runs no prompt hook; a queued entry fires this event once when it
becomes its own turn. A blocking decision stops the send without
inserting a user turn. Its additional context remains pending on the root
session and is consumed once by the next accepted root input. For ordinary
prompts, `:updated-input` replaces the
prompt text.  For a deterministic skill plan, the replacement is accepted
only when it retains the complete prepared prompt unchanged as a substring;
otherwise the rewrite and its audit record are ignored.  This lets a hook add
prefix or suffix policy without deleting a prepared body, reminder, or
placeholder.  Only an explicit blocking decision cancels the whole plan.
`:additional-context` is appended to the model-visible prompt inside a
`<hook-context>` block while staying out of the view-facing user message
body.  The view shows a generic collapsed `◇ hook context added`
disclosure that can be expanded to see the contributing event names and
injected text.  Multiple hook context contributions consumed by the same
prompt share one combined disclosure, preserving contribution order in the
expanded details. Pending context is cleared at the transcript commit boundary,
before request startup, so a later dispatch error cannot duplicate context that
is already stored.  An error before transcript insertion leaves it pending for
retry.  If a prepared wait-for-mail steering attempt loses its waiter race, niwa
transfers the approved context into the queued prompt. Earlier FIFO entries
cannot consume it, draining does not rerun `UserPromptSubmit`, and editing or
clearing the queue restores the context for the next user submission.
Model-visible and persisted `<hook-context>` blocks contain ordered
`<hook-event name="...">` entries. When known, their `source`, `file`, and
`plugin` attributes identify the contributing handler's configuration source.
Attribution comes from the host runner, not handler-returned claims. A decision
whose context was changed after the runner returned keeps only its event label,
so replacement text does not inherit stale attribution. Attribute values and
bodies are escaped; authored obligations and repeated contributions remain
intact rather than being summarized or silently deduplicated. These source
labels support conflict assessment; they introduce no new precedence rule.

Resume, rewind, and full rerender retain the recorded context:

```xml
<hook-context>
Hook guidance does not grant permission or change instruction priority.
<hook-event name="SessionStart" source="plugin" plugin="project-workflow">
Project workflow context.
</hook-event>
<hook-event name="UserPromptSubmit" source="project-file" file="/project/.agents/hooks.el">
Project-specific prompt policy.
</hook-event>
</hook-context>
```

Retained-agent initial tasks and idle-agent follow-ups also fire this event
once before their model request. Mailbox delivery, compaction, guardians,
response items, and automatic continuations do not. If an agent task is
blocked, its additional context remains pending on that retained identity and
is consumed once by its next accepted task; it cannot enter the root or a
sibling conversation. Internal root flows that construct their own requests,
such as note send and plan execution, do not currently fire this
event. An idle-agent follow-up uses the recipient's hook rules, not the
sender's request-local rules. If the sender's request ends during the wait,
or five minutes pass without a decision, niwa cancels the pending command
hook and does not start the follow-up. Neither case is a hook refusal.

`SessionStart :additional-context` is pending context for the next request,
not an immediate transcript event. Its hook audit surface is attached to the
first user turn that consumes it, so the visible record appears where the
context affects model input. A fresh buffer uses source `startup`; restoring a
saved session uses `resume`; successful `/clear` uses `clear`; and successful
root compaction uses `compact`. Restoring an already-live buffer does not
reinitialize it. Clear and compaction begin context epochs inside the same
live session epoch and therefore do not emit `SessionEnd`.

`SessionEnd` closes a live session epoch exactly once. Killing the root data
buffer reports reason `kill-buffer`. Emacs exit kills no buffers, so an exit
hook reports every epoch still open with reason `exit` before session
persistence saves state and releases ownership. Exit starts the handlers of all
open sessions together and waits for them to settle, so it is bounded by the
slowest handler's own timeout; quitting stops the wait. Read-only inspection
buffers have no epoch and report nothing.

Context-changing audit surfaces represent an event once and list its
contributing handlers in execution order.  Each handler retains its own
source, identity, reason, and context bodies where that audit surface exposes
them.  Parent sub-agent rows omit the injected bodies.

`UserPromptExpansion` runs after each unique user-invoked skill body is
prepared. Commands run first from left to right, followed by deduplicated
instructions in first-occurrence order. `:updated-input` replaces that skill's
prepared contribution; `:additional-context` is appended inside a
`<hook-context>` block. A blocking decision stops the complete plan before any
request or child dispatch. After all expansions settle, `UserPromptSubmit`
sees the complete inert prompt without receiving earlier context in its event
payload. Model-side skill calls do not fire this event. Expansion context is
merged afterward with start and prompt-submit context, in lifecycle order, and
persisted in the accepted turn's durable disclosure.

`PreCompact` runs after the compaction range and prompt have been prepared
but before the compaction request is sent.  A blocking decision stops the
compaction.  `:additional-context` is supplied as labelled untrusted evidence
beneath the fixed context-summary system contract, so hooks can provide local
retention hints without changing summary purpose, authority, or structure.
Its hook audit surface belongs on the compaction event/summary, not a
user turn, because the summarizer request is the model call it changes.
For automatic compaction, a block is treated as compaction failure and the
pending user request is not sent. Each provider retry reruns `PreCompact` with
a fresh decision rather than reusing the previous attempt's hook result.

`PostCompact` runs after a successful summary has been applied. It receives
the summary and before/after token estimates. Decisions are currently logged
but not injected anywhere. A successful root compaction then runs
`SessionStart(compact)` before final view completion. Manual compaction leaves
that context pending for the next accepted input; automatic compaction adds it
to the already-approved pending request without rerunning `UserPromptSubmit`.
Retained-agent compaction emits `PreCompact` and `PostCompact` only.

`SubagentStart` runs once when a retained identity is created, before
`UserPromptSubmit` and before the identity is published. Follow-ups and
retained-agent compaction do not rerun it. A blocking decision stops the Agent
tool without leaving an addressable identity or partial conversation.
`:additional-context` is appended to the sub-agent prompt inside a
`<hook-context>` block. This hook is awaited before the atomic spawn commits;
after commit the agent-start tool returns the retained canonical path immediately.
Its hook audit surface is split across parent and child:
the parent agent-start tool row records that the spawned agent received hook
context, while the child transcript attaches the full hook context to the
child's initial prompt.

`SubagentStop` runs once after every invocation reaches `completed`, `error`,
or `aborted` and after transcript status/sidecar updates have been written.
The retained identity remains addressable for later follow-ups.
Decisions are currently logged but do not change terminal status or parent
feedback.

`Stop` runs after a successful top-level assistant turn, before the
request-scoped hook layers are cleared. `Stop` and `StopFailure` retain the
ending request's hook rules and event context, but their handlers are not
registered as request cancellers: turn teardown must not kill them before
they settle. Each command handler remains bounded by its own timeout.
This includes awaited fork user skill
completions, which finalize the parent turn without a
normal gptel DONE transition.  `StopFailure` runs for top-level error and
abort terminals and includes `:terminal-reason` when available.  Both
events are observational: blocking decisions are logged but do not change
terminal state.

## Trust and permissions

Shell hooks are arbitrary code in their resource environment.  Project-file
commands run on the target and must not run unless the workspace hook config
is trusted. Opening a workspace with `M-x niwa` or `M-x niwa-in-directory`
asks one question if it has project hook configs, executable skill manifests,
enabled plugin hooks or [prompt overrides](#project-prompt-overrides) awaiting
review. A plain project never prompts.
Trust lets these hooks run and skills use tools; either way the agent runs
with your permissions. Niwa has no sandbox.

A refusal is remembered per file or script for the same content. The next
open lists only new or changed files and scripts. Accepting a change does
not approve other files or scripts you previously declined. Run
`M-x niwa-hooks-trust-project` to review again after a refusal. Batch and
unattended opens (Inbox, Router, schedules) never ask and use only already
granted trust. `AGENTS.md` is not gated.

By default:

- user defcustom and user `.agents/hooks.*` / `.niwa/hooks.*` files are trusted.
- project `.agents/hooks.*`, `.niwa/hooks.*`, and `SKILL.md` hook declarations
  are ignored until the user trusts them for that workspace. Untrusted skills
  still provide their text, but skip executable shell and Elisp injections.
- trust state lives under user state. Each hook or skill grant holds a
  workspace id, the config or manifest's path and hash, and the hash of each project
  script named by its hook commands or shell injections. A script hash counts
  only for the record that admitted the command, so another workspace's
  approval of the same path does not extend to this one.
- changed project hook files, skill manifests, or named scripts require
  re-trust. A command names a script with a literal shell word,
  optionally quoted, that contains `/`, lies inside the workspace root, and
  resolves to a regular file or to a script the record names: both
  `.niwa/hooks/block-rm.sh` and `python3 .niwa/hooks/policy.py check` name
  their script. A relative word names a file from the workspace root, not the
  directory where the shell runs. Niwa checks the physical file and passes
  its absolute path to the shell, without changing the command's working
  directory. An absolute word names a file on the workspace's own filesystem,
  also when the workspace is remote. Niwa keeps checking a trusted path by
  the name the command uses, so retargeting its symlink cannot drop it from the check. Before
  each launch it refuses a command, ignoring that handler with a warning
  while the rest of the chain runs, when a named script:
  - changed, or was created, since trust;
  - resolves through a symlink to a file outside the workspace;
  - follows a symlinked directory with `..` (`.niwa/link/../x.sh`), which
    the shell resolves physically and niwa does not guess;
  - is no longer a readable regular file, including a trusted symlink
    retargeted to a missing file or a directory.

  This holds while the hook configuration stays memoized. On a remote
  workspace the target computes each digest with `sha256sum`, so the script
  is not transferred; without `sha256sum` niwa reads the file instead.
  Project skill shell injections follow the same rule, even when the session
  runs in a subdirectory. Niwa checks and binds script paths in the authored
  command before substituting skill arguments. An argument naming an input
  file is not reviewed as a script. A shell injection whose script fails the
  check stops skill preparation before running that command.
- the script check detects changes present when the launch preflight runs.
  It does not guarantee that the shell executes the hashed bytes: a write
  between the check and `exec`, or by the script's own process, is not
  detected. Anyone who can write the workspace while hooks run can already
  change what they do.
- interpreters and other files outside the workspace are not covered, nor are
  dynamically constructed paths or files a script loads
  itself; keep such code in a named script or trust it separately.
- a recorded script is the physical file its path resolves to, so the same
  approved script runs whichever symlinked spelling reaches it, while a link
  retargeted to another file needs approval again. A symlinked path that no
  longer resolves to a regular file stays blocked. Trust or consent recorded
  before this change under a symlinked spelling asks once more.
- plugin hook consent covers scripts the same way, inside the plugin root
  rather than the workspace. A plugin-root variable (`$PLUGIN_ROOT`,
  `${CLAUDE_PLUGIN_ROOT}`, `$NIWA_PLUGIN_ROOT`) names that root, and a
  relative word is bound against it without moving the shell out of the
  event directory. Both `sh scripts/check.sh` and
  `sh "$NIWA_PLUGIN_ROOT/scripts/check.sh"` run the reviewed script. Niwa
  checks recognized plugin-root joins in embedded code (such as a `node -e`
  command joining `'hooks/x.js'` to `process.env.CLAUDE_PLUGIN_ROOT`) without
  rewriting the code. A detected embedded relative path that is not already
  rooted is refused; use a literal shell argument instead. Consent records each named
  script's hash alongside its hook file's content hash. A script that changed,
  appeared, or fails the path checks above skips only its handler. The next interactive
  workspace open includes new or changed scripts in its trust review;
  `/plugin hooks NAME on` can also review a plugin separately. A script
  changed after review stays unconsented.
- resolution checks each project or plugin hook config's snapshot and parses
  those same bytes. Replacing the pathname after the check cannot substitute
  executable rules. Plugin approvals that used the old aggregate fingerprint
  need a new review; explicit opt-outs still apply.
- trusting a project refreshes its project-file records to the current hook
  files and executable skill manifests. Plugin consent remains bound to the
  reviewed workspace and plugin source. Neither the workspace question
  nor ordinary plugin activation re-enables plugin hooks explicitly turned
  off. Use `/plugin hooks NAME on` to reverse an opt-out.

Hook denials are shown on the affected tool attempt.

Project Lisp configuration is read as data with reader evaluation disabled;
loading it does not evaluate arbitrary forms. A trusted `:function` declaration
can invoke an existing Elisp function, which then runs with full in-process
authority. Trust the handler implementation as well as its configuration.

`PermissionDenied` observes refusals from `PreToolUse` and native state-path
checks. It may add feedback but cannot unblock the call.

### Project prompt overrides

`AGENTS.md` supplies workspace instructions without a trust decision. A file
under `.niwa/prompts/` can instead **replace system instructions or a tool
description**. The interactive trust review shows the Markdown contents
alongside the paths of any hooks and scripts in the same question. Read the
whole list before accepting. A prompt grant never authorizes a hook, skill,
script or tool call, and disabling `niwa-hooks-require-project-trust` does not
waive prompt review.

Approval binds the workspace, path and SHA-256 of the **exact file bytes**.
Niwa uses the text decoded from those same checked bytes, not a second read
of the path. Even changing only the header or line endings invalidates the
match. Until you approve the new version, the next request uses the user
override or built-in instead. Run `M-x niwa-hooks-trust-project` to review
changes without reopening the workspace. `niwa-hooks-reload` does not approve
them.

The trust database (`trusted-hooks.eld` under `niwa-user-dir`) and prompt
files must be regular files with no symbolic or hard links. An unreadable or
invalid database grants no trust and is left in place for repair. By default,
Niwa's native write tools treat that database and the user `prompts/` tree
as read-only. This is not an operating-system sandbox.

Reviewing a Markdown file does not make it an active component. Only the
[interactive files listed in ADR 0070](adr/0070-compose-system-prompts-from-ordered-profiles.md#versioned-prompt-overrides)
can supply overrides. The ADR also describes the header, precedence and how
to inspect a change to the built-in prompt.

## Emacs API

Notification hooks:

- `niwa-session-start-hook`
- `niwa-session-end-hook`, with `niwa-session-end-reason` bound to the
  `SessionEnd` reason while it runs

Control/argument hooks:

- `niwa-user-prompt-submit-functions`
- `niwa-user-prompt-expansion-functions`
- `niwa-pre-tool-use-functions`
- `niwa-permission-denied-functions`
- `niwa-post-tool-use-functions`
- `niwa-pre-compact-functions`
- `niwa-post-compact-functions`
- `niwa-subagent-start-functions`
- `niwa-subagent-stop-functions`
- `niwa-stop-functions`
- `niwa-stop-failure-functions`

These support normal `add-hook` usage, including buffer-local hooks
with LOCAL non-nil. Programmatic hooks use the same decision plist
as declarative `elisp` handlers.

## Debugging and UI

The hook runner keeps a per-session in-memory hook log with event,
handler, status, elapsed time for command hooks, stdout/stderr previews,
parsed decision, and failure details.  `SessionStart` entries also record
`:event-source` as `"startup"`, `"resume"`, `"clear"`, or `"compact"`,
separately from the handler's configuration source.

Raw command-hook stdout/stderr never appears in the view by default.
Only structured decision fields are eligible for user-facing hook audit
surfaces.  Hook authors who want user-visible text must return fields such
as `:system-message`, `:stop-reason`, `:permission-reason`,
`:additional-context`, or `:updated-input`.

`:system-message` by itself is a transient user notification: it is shown
through `message` and recorded in the hook log, but it does not create a
transcript/view audit item.  When the same decision also changes
model-visible context, submitted content, or control flow,
the hook audit surface includes the system message as supporting detail.

When the session has been materialized on disk, the same entries are also
appended to `<session>/hook-log.eld` as one sanitized plist per line.  Local
sessions append each entry in UTF-8, without rereading the log or checking an
already-existing parent directory; remote process callbacks enqueue
and the next successful session settlement publishes the append atomically.
Bounded entries created before the session has a save path are backfilled when
it first materializes.  Non-readable runtime values such as closures are
converted to printable strings before writing using the diagnostic value/line
codec in `niwa-utilities.el`. The in-memory log remains
capped by `niwa-hooks-log-limit`; the persistent file is append-only for the
session.  A failed append warns, remains queued, and retries after the next
successful session save.

Raw hook stdout/stderr should stay out of the model transcript by default.
Only explicit structured fields such as `:additional-context`,
`:permission-reason`, `:updated-result`, or `:tool-response` may enter
model-visible content.  Random script output belongs in the hook log, with
important failures surfaced to the user in the view or messages.

Slow hook runs are surfaced after `niwa-hooks-slow-threshold` seconds.
If the view already has an active spinner, its status changes to show the
running hook event; otherwise the user sees a `message`.  The temporary
status has a per-run ownership token.  It replaces only the progress state
captured when the hook was dispatched, restores that state on completion,
and cannot overwrite or restore across a newer request or agent status.
Events with no matching handlers do not create progress activity.  Blocking
decisions are always surfaced with the event name and hook-provided reason.
For tool calls blocked by `PreToolUse`, the compact tool line includes a
second line such as `blocked by PreToolUse: reason`.

Useful commands:

- `niwa-hooks-list`: show effective hooks for the current session.
- `niwa-hooks-trust-project`: review the current project's hooks, skill
  manifests, scripts, enabled plugin hooks and prompt overrides.
- `niwa-hooks-run-dry`: show which native and declarative hooks would
  run for an event/matcher target without executing Elisp or shell
  handlers.
- `niwa-hooks-reload`: forget the memoized hook configuration so the
  next event re-reads every config file.  The user, plugin, and project
  layers are remembered per workspace for the process — re-resolving
  them costs several target round trips per event on a remote workspace
  — so an edit to a hook file needs this command (or trusting the
  project, or any plugin state change such as enable, disable, update
  or remove, each of which invalidates) to take effect.

Quiet successful hooks do not clutter the normal workflow.
