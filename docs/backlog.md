# Project backlog

Canonical home for concise future-work requests and unresolved defects.
Detailed plans, investigations, and review reports belong in `work://shared/`.
Read this before planning work in any listed area.

Use the inbox for ideas that have not been investigated yet. Promote an
item to a detailed entry when its scope and current status are understood.
Remove items when they are implemented, obsolete, or no longer valuable.

## Inbox

- **Optional host lobby and scoped invitations.** On hosted and desktop
  Emacs, keep new workspaces out of host invitations by default. Make sharing
  and unsharing a workspace easy in Emacs and the browser. Show which host
  invites gain access and which direct links remain. Let owners label and
  revoke individual host or workspace invitations. Show scope and tier;
  a workspace link must not grant host access. Check daemon-wide account
  controls and revocation through open sessions, saved links and reconnects.
  Browser scope does not confine tools.
- **Browser-first onboarding for hosted GitHub work.** Give each user a
  dedicated Niwa container and private owner link. Let them sign in with their
  own model subscription or API key, choose **Connect GitHub**, install a shared
  public GitHub App on selected repositories and try a first mention without
  SSH or key handling. Bind each installation and repository to the right
  workspace, isolate credentials and state, and show whose quota tasks and
  delegated workers use. Test revocation and cross-user isolation.
  - **Sign in from the owner lobby.** Show a prominent **Sign in** button
    when no account is configured. Keep **Account** accessible without
    creating or opening a session. Explain that signing in affects the whole
    daemon. Test an empty lobby on desktop and mobile.
- **Workspace chat, routing and model settings in Emacs and the browser.**
  Give owners a visible way to open or create **Workspace chat** from Emacs
  and the browser lobby, even in an empty workspace. Explain that this chat
  acts as the Router. Show which admission rule matched, then whether the
  connection started a task directly, asked the Router or reused a bound task.
  - Show the effective preset, backend, model and reasoning effort for the
    Router, each session and delegated workers. Explain each choice: workspace
    default, preset, workload tier or explicit override. Distinguish what ran
    from what a new task would use.
  - Let owners inspect presets and configure routing, chat and task defaults,
    model teams and session overrides in both interfaces. Show which settings
    affect existing sessions versus future launches. Respect the host's allowed
    choices. Verify that changes made in either interface appear in the other.
  - Support switching providers and switching back for each role or an entire
    preset, e.g. GPT → DeepSeek → Claude → GPT. Preserve each provider's model
    and effort choices and flag unavailable options before switching.
- **Hybrid forge webhooks.** For hosted GitHub and GitLab connections, let
  verified webhook deliveries wake the existing connector, not start tasks
  directly. Route by installation and repository/project, coalesce bursts,
  and reconcile missed deliveries with slower polling. Keep polling alone
  for desktops without a public endpoint. Check duplicate and forged events,
  recovery after downtime, and API budgets shared across repositories.
- **Always-on niwa: validate on a real deployment.** The workspace super
  agent is integrated: GitHub and GitLab connectors feed the durable Inbox,
  the Router assigns threads, and schedules, the watchdog and the Outbox
  support unattended work and public replies with receipts; see
  [Workspace provider connections](workspace-providers.md). Next, run one
  report-only workflow on a real deployment, such as Dependabot PR triage.
  The earlier prototype's pilot found model-only filtering unreliable: give
  the session bounded inputs and base-aware CI results. Recheck the
  providers' subscription terms before relying on unattended use. Unattended
  sessions are the first candidates for lean guidance and tools; see
  [Work-mode tool sets](#work-mode-tool-sets). Design references:
  [Building always-on agents](https://claude.com/resources/articles/building-always-on-agents)
  and [Exploring super agent design](https://ghost.p2lab.com/exploring-super-agent-design/).
- **Native reviewed PR/MR publication.** Repeat the GitHub pilot through Niwa
  without manual host commands. In Emacs and the browser, let the owner review
  the diff, tests, exact commit and destination in the Outbox. On approval,
  publish the feature branch and open a draft PR/MR. Keep write credentials
  outside the agent. Verify rejection publishes nothing and approved follow-up
  commits update the same PR/MR by source project and branch without creating
  a duplicate. Keep the pilot merge human-only. Reporting, publishing,
  merging and dispatching CI each need their own approval; none implies
  another. Bind a merge approval to the forge, repository, PR/MR, head and
  target, and reconcile an uncertain write instead of resending it. GitLab's
  merge `sha` pins the source head but not the target, so test stale heads,
  retargeting and replay.
- **Keep issue and PR/MR work in one task.** In the GitHub pilot, the first
  PR mention started a second session in the issue task's checkout. It lacked
  the original conversation, and concurrent edits could overwrite each other.
  When Niwa opens a PR/MR, bind its thread to the originating task and worktree
  using the publication receipt. Route eligible comments and inline reviews
  there without another mention. Test simultaneous issue and review feedback:
  serialize edits in that task and isolate unrelated tasks in separate worktrees.
- **GitLab connector parity with GitHub wherever supported.** Run the same
  acceptance tests on a disposable GitLab project, including self-managed
  instances: issue mentions, follow-ups, screenshots, reviewed replies and
  draft MR publication, inline feedback, branch updates, merge notices and
  binding release. Document gaps by server version, API and permissions.
  Explain unavailable actions without weakening access or approval checks.
- **Classify sessions by origin.** Mark each session as user-created or
  auto-created (timers, schedules, workspace chat, Router workers, Delegate
  tasks). The browser lobby groups or filters auto-created sessions to cut
  clutter, and cleanup uses separate ages: short for routine automatic
  sessions such as a Dependabot status check, long or never for user
  sessions. `niwa-session-max-age-days` currently applies one age to all.
- **Stranded agents: detect, recover and prevent.** In one session tree
  with about 20 retained agents (2026-12-01), turns repeatedly stopped
  without anyone noticing: a fail-closed PreToolUse hook timed out under
  event-loop lag and stopped the turn; a pending session publication blocked
  every tool tree-wide; mail sent to a running agent was not acted on; agents
  exhausted their context mid-task. `ListAgents` still showed them as
  `running`, so stalls surfaced only after 40-90 minutes, by checking for
  live processes and recent file changes in their worktrees. Consider: an
  agent-level liveness signal (last tool call or model output time) shown in
  the roster; a built-in watchdog that reports stalled turns to the parent;
  a resumable "turn stopped by hook" state instead of a silent stop; and
  backpressure that limits concurrent agents by Emacs event-loop lag rather
  than by a fixed `agent-turn-capacity`.
  A nested grandchild reviewer (`/root/fix-3de/review3e-dispatch`) stayed
  `running` for about 11 hours after its parent had finished, keeping the
  sleep inhibitor active and blocking standby. It had no worktree, so a
  worktree-based watchdog never saw it. Consider ending or flagging a child's
  descendants when the child's own turn completes.
  It recurred the next day with `/root/fidelity-a/gateway` (3 hours, after its
  parent had already reported); interrupting it woke the finished parent again.
  The workspace watchdog (`niwa-watchdog.el`) now recovers stalled unattended
  workspace sessions. Retained agents now show `quiet_seconds` in
  `ListAgents`, and a child's descendants end once its parent consumes its
  final result, and a turn quiet for `niwa-agent-stall-report-minutes` sends
  its parent one notice, and an agent stopped by a niwa hook ends with a note
  naming the stop so the parent can resume it (2026-12-12). Turns the Claude
  Code hook bridge stops after its 30 s wait are now labelled from Claude's
  `hook_response` receipt, and a workspace-wide lag gate (`niwa-admission.el`)
  delays new agents, agent mail starts and background root turns while
  Emacs lags (2026-12-12). Ask is no longer offered to unattended roots or
  their agents until the owner sends a turn, nor in a turn that took up Router
  mail; blocked tasks report their question instead (2026-12-12). Still open:
  Ask has no timeout; and agent reports to a chat the user is watching wait behind the lag
  gate like other background turns.
- **Micro-VM execution for unattended tasks** (needs planning first): run
  Inbox, Router and scheduled sessions in a local micro-VM such as
  [Gondolin](https://github.com/earendil-works/gondolin) (libkrun/QEMU; see its
  [Pi extension](https://github.com/earendil-works/gondolin/blob/main/host/examples/pi-gondolin.ts)).
  Main appeal: secrets stay on the host and are injected only into requests to
  allowlisted hosts, so the guest sees placeholders; egress follows a host policy.
  This would make "deployment is the boundary" real for forge tokens. Likely
  shape: a wrapper around tool calls, or the VM as another SSH execution target
  (`vm.enableSsh()`). Holes to plan for: live Eval runs in the host Emacs, so
  VM sessions need Eval off or batch Eval in the guest; unsaved buffers are
  invisible to the guest; Alpine-only custom images for toolchains (Emacs, Eask,
  Node); HTTP/1.1-only egress, no HTTP/2/QUIC/UDP; a read-write `.git` mount
  lets the agent rewrite history (keep Rewind snapshots outside the mount);
  no CPU/memory governance. Compare first with the existing Podman target with
  no network plus a credential proxy.
- **Structured Delegate report** (implemented 2026-12-13, see
  [ADR 0140](adr/0140-report-delegate-work-as-structured-state.md)): states,
  summary and one open question; progress and blocked records are visible to the
  owner and send no mail. Open: wake the requester on `blocked`.
- **Per-message hand-back** (adopted 2026-12-12; needs a design pass and a new
  ADR): let a task hand back or drop one Inbox message while it keeps the
  thread binding. Today `Delegate hand_back` releases the whole thread
  binding. This changes the per-thread epoch and binding routing in the Inbox
  (see [Workspace provider connections](workspace-providers.md)). No ADR
  covers thread binding today (ADR 0139 covers admission only), so a new ADR
  records per-message routing. Idea "per-message hand-back" from DeepSeek's
  dsh-superagent-prototype.
- **Overridable, composable and versioned prompts** (decided 2026-12-12):
  prompts and their components, at least the system prompt, must be
  overridable or composable. Today overrides exist only in Lisp (a preset's
  `:system`, redefining a component or profile, per-preset tool `:description`
  copies). There is no file-based override, no way to change one built-in
  component without copying it, the effective-prompt inspector knows only
  `niwa-implement`, and nothing records a base revision. Land file-based
  overrides together with versioning: workspace `.niwa/prompts/`, then the
  user directory, same relative path as the built-in; tool prompts resolved at
  call time. Store the base hash; flag "Default updated" with a diff in the
  component report and inspector for any preset; drop an override identical to
  the default; key the prompt cache on the override hash. Needs an ADR
  extending ADR 0070. Idea "versioned overrides" from the same prototype.
- **Prompt-file and tool-surface hygiene** (agreed 2026-12-12): decide in
  CODING_STANDARDS whether `prompts/**` use one sentence per line, then apply
  it once; add a drift test over model-facing tool descriptions and prompts;
  have tool descriptions cross-reference prompt sections instead of repeating
  rules.
  Idea "prompt-file and tool-surface hygiene" from the same prototype.

## Defects

- **Work that stalls the main thread long enough to have caused OOMs.**
  Since October the main Emacs was OOM-killed seven times: 10-24,
  11-12 (twice), 11-23 (twice) and 12-12 (10:10 and 11:08, both about
  51-54 GiB, growing about 3 GB a minute while unresponsive). The GC
  suppression is fixed: since 8967bf88 the native lag heartbeat's timed
  wait bound `gc-cons-threshold`, and Emacs swaps that binding at thread
  switches without running its watcher, so any long non-yielding
  main-thread work ran without GC while the heartbeat waited. A same-size
  kill on 2026-09-02 (about 55-58 GiB) predates 8967bf88, so a second
  growth source is not excluded. Both 2026-12-12 kills began as live Eval
  opened a loopback GPG passphrase prompt, but that prompt is one trigger,
  not the cause, and a fenced `emacs -Q` with niwa did not stall on it.
  The non-yielding work itself is still unknown. If it makes only
  garbage, it should now be a stall with flat memory that ends in a lag
  row naming it; if it accumulates live data, memory still grows. If it
  never ends, capture a Lisp backtrace with SIGUSR2 (`debug-on-event`)
  and keep the watchdog log.
  Later on 2026-12-12: in both kills the last telemetry record was the
  start of the first command hook spawned while the prompt was pending.
  That hook process was locked to the live Eval worker thread and never
  finished; hook, Bash and other waited processes are now unlocked, live
  Eval refuses minibuffer prompts and uses pinentry mode `error`, and
  TRAMP operations from live Eval run on the main thread. Fenced
  reproductions of that chain (TTY and GUI, real hook, redraw pressure)
  stayed below 250 MB, so the allocating loop itself is still unidentified.
  Unbounded printing (`%S` on shared structure) is now bounded in hook
  payloads and diagnostics; printing inside an Eval form is not.
- **Fresh worktree with an empty index.** Twice on 2026-12-12 a worktree
  created for a sweep branch (`git worktree add`, then
  `scripts/bootstrap-worktree.py`) had an empty index, so `git status`
  showed every file as deleted and untracked; `git reset -q` in that
  worktree repaired it. Other worktrees created the same way were fine.
  Find whether the bootstrap script or a concurrent git command in the
  main checkout empties it, and make the bootstrap verify the index.
- **Tool row growing at the transcript end does not follow on its own.**
  After the 2026-12-12 Back-to-bottom fix, new turns follow, but a tool-row
  refresh at the end without a turn start was not tested and its writer may
  not keep the end visible.
- **Order-dependent view test.** `niwa-view--buffer-substring-filter/test@6`
  fails with `(wrong-type-argument integer-or-marker-p nil)` in the
  partitioned affected tier selected by a `docs/backlog.md` change (2026-12-06,
  worker 4, failed twice in a row). It passes when its file runs alone, so a
  test that runs earlier in the same worker probably leaves state behind. Find
  the leaking test and make the case independent of order.
  Not reproduced on 2026-12-12: 7 runs of all 1,110 cases at `1760d1c5`,
  4 runs of all 983 cases at `dff7b191`, all 72 predecessor-target pairs of
  the reconstructed worker 4 in fresh Emacs processes, and 2,093 instrumented
  reruns after single predecessors passed. Removing the `Home` button
  property yields the reported error, but no real predecessor does. Without
  the original partition file and backtrace, wait for a recurrence and keep
  its `N-partition.json`.
- **Unidentified lock holder behind idle stalls.** On 2026-12-12 an
  idle-scheduled task froze the event loop 29 times for up to 17 s while
  another process held a control lock. Scheduled background work now tries
  control locks instead of waiting and retries with backoff, so the freeze is
  gone, but neither the task nor the holder is known. Lag rows now name the
  deferred task (`niwa-transport--idle-attempt>...`) and count active turns.
  When contended retries or a stall reappear in telemetry, identify the
  holder and check whether it holds the lock longer than it needs to.

## Harness guidance and work-mode tool sets

Follow-ups from the Freehand paper ([arXiv 2612.02442](https://arxiv.org/abs/2612.02442),
Dec 2026). Freehand gives the model a descriptive prompt of about 200 words,
one `bash` tool with model-set timeouts, an editable transcript, and a
per-turn meter of context, tokens, cost and time. With frontier models
(GPT-6-astra, Claude Opus 5.5, Gemini 4 Carbon at high effort) it beat the
first-party harnesses by 5.1 points at 49% lower cost. With lower-tier models
(GPT-6 Sol, Claude Sonnet 5.5, DeepSeek V4.1 Flash) the first-party harnesses
won by 5.1-6.7 points. In its ablations, restoring Codex's prompt and tools
raised cost by 53-68%. Replacing self-management with threshold compaction left
accuracy unchanged and raised cost by 7-19%. This matches the
[deep harness](https://github.com/FrauH0lle/niwa.el/blob/master/CODING_STANDARDS.md#deep-harness) rule: cut guidance that
depends on model capability, and keep the mechanics (permissions, execution
lifecycle, persistence, review). The paper's claim that safety boundaries
belong in the execution environment rather than in prompts is not tested by
any of its experiments.

### Harness benchmark

Compare Codex CLI, niwa presets (default, Bash only, Bash with Eval, minimal
prompt with Bash) and Freehand on Terminal-Bench through Harbor, with the same
model, effort and tasks. The paper reports no per-task Terminal-Bench results,
so every baseline must be rerun. Start with `html-js-filter`, where the paper
reports Claude Code 0/5 and Freehand 5/5. Use `gpt-6.2-sol` as the main model
and `gpt-6-astra` at high effort to anchor to the paper. On the vals.ai
Terminal-Bench 4.0 leaderboard, where every model runs under one harness,
GPT-6.2 Sol scores 60.6% at $1.13 per task and GPT-6 Astra 59.6% at $9.58.
The paper's tier labels do not track that score: Claude Sonnet 5.5 scores
64.1% there, yet the paper counts it as lower tier and Claude Code beat Freehand
with it. Measure the crossover per model and harness instead of inferring it
from tier names. Record tokens (including cached), turns, elapsed time and
reminder deliveries per trial. These results are the evidence for the items
below.

First results (2026-12-06/07, `html-js-filter`, effort high, one run per cell
unless noted). Every harness passed with GPT-6.2 Sol and failed with GPT-6.2
Astra, and each model wrote the same kind of filter in every harness, so this
task separates models, not harnesses. With Codex session routing
(`niwa-engine--codex-cache-key`), niwa reached 94% cached input, against 92-93%
for Codex, and became the cheapest harness at list prices: $2.21 on Sol against
$3.11 for Codex and $3.25 for Freehand, which sends no cache key and got no
cache hits. niwa's first request carries 13.2k tokens against Freehand's 0.8k:
59% tool definitions, 21% context reminders and 18% system prompt. Two slimmed
presets each passed twice on Sol. Bash, ApplyPatch and Read with niwa's role,
task-policy and tone prompts (first request 3.7k tokens) cost $1.84-1.87 and
took 588-597 s. Bash with a five-sentence prompt (1.2k tokens) cost $1.14-1.97
and took 382-588 s. Default niwa took 521-622 s. With caching, output makes up
57-71% of each niwa run's cost and stays near 25k tokens in five of six runs,
so trimming saves cached input and context window more than time. Requests per
run varied from 8 to 22 within one setup; separating presets needs more tasks
and runs. Next: Bash only with niwa's prompt against the short prompt, and
effort high against medium.

Matrix results (2026-12-12, 8 Terminal-Bench tasks, six balanced rounds, 48
trials per cell): 665 of 672 first attempts passed. Total list-price cost per
cell, implement against Bash only: GPT-6.2 Sol high $5.78 against $3.11, Astra
medium $12.24 against $5.66, Astra high $15.82 against $8.52, all 48/48. The
lean preset lost one or two passes per model. With Bash only on Sol, the short
prompt cost 12% less than niwa's core prompt at an equal score. Every preset
scored near the ceiling, so these tasks show the cost gap but cannot establish
that the lean presets are as capable. Next: harder tasks that separate pass
rates.

### Context meter

After each root turn, show the model its context size against the window, its
cumulative tokens (with the cached share), its cost and the elapsed time, as one
compact line. niwa already counts tokens for compaction and telemetry, but does
not give these numbers to the model. The paper never measures the meter apart
from self-editing, so judge it with the harness benchmark.

### Guidance audit

Measure the reminders delivered per task and the extra turns that follow
them, then apply the deletion test to base prompt components and recurring
reminders. Evidence from the paper: Claude Code injects 38-199 reminders per
task, roughly doubling model turns. Codex's system prompt alone caused false
refusals of a benign task in 10 of 10 runs. Codex averages 11.6 terminal polls
per task, against 0 for Freehand. Also count WriteStdin polls per task, to
confirm that wake-on-completion keeps models from polling.

Measured 2026-12-12 over 76 Terminal-Bench trials (single-turn tasks only):
no reminder arrived after the first request, and only 3 WriteStdin polls
occurred in 13 `implement` trials, all after the model chose a 1-second yield.
So reminder cadence and polling guidance stay unchanged. The `implement`
preset's first request is 9,997 tokens larger than the lean preset's, and that
fixed prefix explains the whole cost gap. The cuts the data supported are
applied (2026-12-12): empty first deliveries are skipped, the Skills roster
uses aliases, the Tools list keeps names only and Resources detail moved to
`niwa://tools/resources.md`; first-delivery reminder text fell from 5,041 to
2,165 characters in a fixture session. Still open: cuts to task-policy or
tone, and checking with interactive or skill-using tasks that models still
find specialists and resources through ToolSearch and the manuals.

### Model-directed context pruning

For the gptel engine, give the model a tool that removes or shortens
transcript spans by id. The harness keeps tool calls paired with their results
and keeps the full history on disk. The model would curate its own working
context instead of relying only on threshold compaction. This changes the
retention rule of
[ADR 0115](adr/0115-retain-delivered-conversation-fragments.md) and needs a new
ADR. The Claude Code engine keeps its own history and is out of scope. Expect
cost savings rather than accuracy gains, concentrated in work that produces a
lot of output such as screenshots and simulator logs. In the paper, models
edited their transcript 23-25 times per task on OSWorld but left history
untouched on 99.8% of AutomationBench tasks.

### Work-mode tool sets

Choose the tool selection by work mode instead of offering one catalog
everywhere. Test a minimal preset for unattended Delegate tasks against the
interactive preset before changing the defaults.
Keep the default interactive presets unchanged until the harness benchmark
shows a gain.

Decided 2026-12-12: new workspace schedules default to `niwa-bash` through
`niwa-unattended-default-preset` (nil restores `niwa-implement`; an explicit
preset wins). The watchdog stays on `niwa-implement`; interactive defaults
and stored schedules are unchanged. Delegate and Router launches stay
owner-configured through `niwa-launch-default-preset` and `niwa-launch-menu`,
where the docs recommend `niwa-bash`. Open: a worker-chat default outside the
launch menu, if one is needed. Next, consider `niwa-lean` as the new
interactive default; first confirm on harder tasks and on other models (such
as DeepSeek) that pass rates hold.

Unattended tool set (open): Ask is already hidden from unattended roots and
their agents (see [Agents](agents.md)). The remaining gap is an owner chat
acting as Router, which keeps Ask. Revisit that, and a smaller unattended
preset, when presets are re-derived from the
[harness benchmark](#harness-benchmark).

Guidance should follow the work mode too. niwa's main prompt is written for
interactive collaboration: updates before tool work, a final report, nested
`AGENTS.md` lookups, failure handling, Emacs citation links and
design-review checks. In the [harness benchmark](#harness-benchmark), the
five-sentence Bash preset used fewer requests than the three-tool preset with
niwa's prompts in both pairs (8 and 14 against 12 and 17), but tools and prompt
changed together and two runs are too few. Autonomous sessions of the
always-on super agent, such as Delegate tasks and standing assignments, are the
place for a short prompt profile with a small tool set; interactive sessions
keep the full collaborator guidance. `niwa-define-prompt-profile` and presets
already allow this without engine changes.

## Hook extensions

### Task transition events

Consider a task transition event when notifications or tracker synchronization
need to observe every completion. A hook matching `TaskWrite` misses automatic
completion by `niwa-tool-task-finalize-owner` in `niwa-tool-task.el`.
When that integration is needed, observe one completion transition in
`niwa-tool-task.el` covering creation as completed, update to completed, and
automatic owner finalization.
Defer until a concrete integration needs that coverage.

### Deferred extensions

- HTTP, prompt, MCP-tool, and agent handlers: revisit when a named workflow
  cannot be served adequately by command/Elisp handlers. Define permission,
  cancellation, and recursive-hook behavior before adding a handler type.
- Handler-level predicates: keep conditions inside handlers unless repeated
  workflows or measured launch cost justify declarative filtering. Prefer an
  event-specific matcher where sufficient, such as skill-name matching for
  `UserPromptExpansion`, rather than a general predicate language.
- Configuration, cwd/files, tool-batch, and shell-environment events: add
  individually when a caller needs a boundary existing events cannot express;
  define the event's scope and control effects before implementation.
