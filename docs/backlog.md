# Project backlog

Canonical home for concise future-work requests and unresolved defects.
Detailed plans, investigations, and review reports belong in `work://shared/`.
Read this before planning work in any listed area.

Use the inbox for ideas that have not been investigated yet. Promote an
item to a detailed entry when its scope and current status are understood.
Remove items when they are implemented, obsolete, or no longer valuable.

## Inbox

- **Always-on niwa**: event sources and a gateway, a durable inbox, a
  dispatcher for event-triggered standing assignments, mandates with ceilings,
  and an unattended toggle. Goals and settled decisions are in
  `.scratch/always-on/map.md`, a wayfinder map whose open tickets are in
  `.scratch/always-on/issues/`. Design references:
  [Building always-on agents](https://claude.com/resources/articles/building-always-on-agents)
  and [Exploring super agent design](https://ghost.p2lab.com/exploring-super-agent-design/).
  The workspace super agent is implemented on branch
  `workspace-super-agent/integration` but not yet tested. Its autonomous
  sessions are the first candidates for lean guidance and tools; see
  [Work-mode tool sets](#work-mode-tool-sets).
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

## Defects

- **Order-dependent view test.** `niwa-view--buffer-substring-filter/test@6`
  fails with `(wrong-type-argument integer-or-marker-p nil)` in the
  partitioned affected tier selected by a `docs/backlog.md` change (2026-12-06,
  worker 4, failed twice in a row). It passes when its file runs alone, so a
  test that runs earlier in the same worker probably leaves state behind. Find
  the leaking test and make the case independent of order.

- **Sandbox bypass paths open without a prompt.** An audit (2026-12-08) found
  model-reachable paths around the Bubblewrap boundary that need no approval
  in any mode: EmacsManual accepts an absolute file as `manual` and reads any
  file through Info, including masked credential paths; WebFetch runs in
  Emacs and reaches any http(s) host, including localhost, the LAN and cloud
  metadata addresses; confined children inherit Emacs's whole environment
  (API keys, tokens; only `SSH_AUTH_SOCK` is removed); and the default
  credential mask misses `.authinfo`, `.netrc`, gh, git-credentials,
  `~/.codex` and `~/.claude`. Restrict EmacsManual to installed manuals,
  confine WebFetch or block private ranges, scrub the child environment and
  widen the mask. Further, less direct paths (file visits running mode hooks,
  symlinks into prompt assembly and snapshots, unconfined MCP servers) are
  listed in the audit on branch `lean-harness/design`
  (`handoffs/lean-harness/permissions/sandbox-bypass-audit.md`).

## Network domain allowlist

Confined network access is all or nothing per invocation. Autonomous tasks
often need only a package registry or a documentation site, and enabling the
whole network for them gives up the isolation. Build one domain-allowlist proxy
that every confinement backend shares, current and future. The confined
network namespace reaches only the proxy, direct egress stays blocked, and the
proxy admits only allowed hosts, checked by HTTP `CONNECT` target or TLS server
name. Make allowed domains part of the execution permission profile, so that a
remembered rule can grant `pypi.org` without granting the whole network. Show
denied hosts to the user and the model as ordinary failures with a way to
request them. Prior art: Anthropic's open-source sandbox runtime for Claude
Code routes confined traffic through HTTP and SOCKS proxies on the host.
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
[deep harness](../CODING_STANDARDS.md#deep-harness) rule: cut guidance that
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

### Large documents in Read

Read can deliver a whole PDF as a document, and that document is then resent
with every later request. In the paper, OpenCode's PDF read cost 9.09M input
tokens, while text extraction plus grep cost 1.16M for the same score. Check
whether Read's guidance should point large documents to text extraction and
targeted search.

### Work-mode tool sets

Choose the tool selection by work mode instead of offering one catalog
everywhere. niwa supports both the human in charge with the model assisting,
and the reverse. ApplyPatch and patch review exist so that a human can review
each change. When nobody reviews individual changes, a preset with Bash (and
possibly Read) may serve better. Task sessions launched by `Delegate` from the
workspace chat (branch `workspace-super-agent/integration`) are the clearest
candidates. They need to finish their assignment, and the human may join but
does not have to. Offer minimal presets in the launch menu. Tension to resolve:
Delegate starts every task in `ask`, so a Bash-only task would stop for
approvals. Edits already provides that boundary. Bash and fresh Eval run
without approval inside the required Bubblewrap confinement, which keeps the
host read-only, the workspace and configured roots writable, and the network
off. Only additional authority goes to the reviewer. Consider letting a
launch-menu entry start its task in Edits, but never in Full Access. The
paper's claim that environment boundaries can replace prompt rules is untested,
so check that the confinement holds for such sessions before relying on it.
Keep the default interactive presets unchanged until the harness benchmark
shows a gain.

Guidance should follow the work mode too. niwa's main prompt is written for
interactive collaboration: updates before tool work, a final report, nested
`AGENTS.md` lookups, permission-denial handling, Emacs citation links and
design-review checks. In the [harness benchmark](#harness-benchmark), the
five-sentence Bash preset used fewer requests than the three-tool preset with
niwa's prompts in both pairs (8 and 14 against 12 and 17), but tools and prompt
changed together and two runs are too few. Autonomous sessions of the
always-on super agent, such as Delegate tasks and standing assignments, are the
place for a short prompt profile with a small tool set; interactive sessions
keep the full collaborator guidance. `niwa-define-prompt-profile` and presets
already allow this without engine changes.

### Container confinement backend

Add an optional container backend for autonomous and Delegate sessions, beside
Bubblewrap. Run one long-lived rootless container per session, with the
workspace and writable roots bind-mounted at their host paths. Run each Bash,
Eval and helper child through the container engine's API with `exec`, while
Emacs keeps editing files on the host. Compared with Bubblewrap, it confines
reads, can limit CPU, memory and processes on cgroups v2, and gives each task a
reproducible, disposable environment. The tools inside come from the image, not
from the host, and the container needs the [shared domain allowlist](#network-domain-allowlist)
for network access. Measured on WSL2 with rootless Podman 4.9 and crun
(2026-12-06): Bubblewrap starts in 5-10 ms, `exec` through the API socket takes
100-200 ms, `exec` through the `podman` command line 400-600 ms, and a new
container 0.4 s through the API. Prototype it behind the existing confinement
selection (`niwa-sandbox.el`, launched by `niwa-execution`), then compare a
real session with Bubblewrap on latency and on the Grep and Glob helpers, which
also launch confined children. TRAMP `docker:` workspaces stay the option for
fully remote environments; they route every file operation through the
container and are too slow for everyday editing.

### macOS confinement backend

niwa confines children only on Linux. On macOS, Seatbelt (`sandbox-exec`
profiles) is the closest equivalent to Bubblewrap: host tools, writable path
lists, network denial and near-instant startup. Codex CLI and Claude Code's
sandbox runtime use it on macOS. Containers do not fit ordinary confinement on
macOS: Podman runs a Linux VM, so commands would not see the user's own macOS
tools, and the shared folders are slower than native ones. Windows users can run
Emacs inside WSL, where Bubblewrap works.

## Hook extensions

### Task transition events

Consider a task transition event when notifications or tracker synchronization
need to observe every completion. A hook matching `TaskWrite` misses automatic
completion by `niwa-tool-task-finalize-owner` in `niwa-tool-task.el`.
Observe actual state transitions across both paths rather than tool calls alone.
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
