# Project backlog

Canonical home for concise future-work requests and unresolved defects.
Detailed plans, investigations, and review reports belong in `workspace://work/`.
Read this before planning work in any listed area.

Use the inbox for ideas that have not been investigated yet. Promote an
item to a detailed entry when its scope and current status are understood.
Remove items when they are implemented, obsolete, or no longer valuable.

## Inbox

- **Prune overlapping skills.** Review local and bundled skills for obsolete or
  duplicate workflows. Check references before removing any. Flag overlap with
  plugin skills without editing plugin files. Keep this separate from changes
  to skill discovery and invocation.
- **From an annotated screenshot to a draft PR/MR.** Give a vision-capable
  model the actual issue image, not just its URL. Test “move this button here”
  with an arrow marking the target. Verify the change in a browser on desktop
  and mobile. Let the owner preview and approve the exact before/after images
  and reply text before any upload or post. Respect attachment access controls
  and verify that the screenshots render for the intended audience.
- rename tools, ApplyPatch -> apply-patch? More Emacsy?
- **Tool rendering: a pretty header and body for every tool call.** A
  specialist called through live Eval shows as `Eval (niwa-call-tool "WebFetch"
  ...)`; it should read `WebFetch <url>`. Give every tool a readable header
  and a readable expanded body. A few plain exceptions, such as `WaitAgent`,
  may stay.
- **Browser-first onboarding: live rehearsal.** The host lobby, scoped
  invitations, owner sign-in, GitHub App onboarding, reviewed replies and
  draft PRs, and the browser guide ([Getting started in the
  browser](browser-start.md)) were built and tested with local fixtures and
  offline Podman hosts (2026-12-14). Still to do: on a disposable host run the
  guide end to end with real sign-in, a real App installation on the playground
  repository, a reviewed reply, a draft PR and an inline review. Check it on a real iPhone
  in Safari. Only then invite the colleague, with GitLab after GitHub. The
  AI can read the GitHub App key and tokens until micro-VMs land (see [provider
  setup](workspace-providers.md)).
  The rehearsal must also show: two isolated owners with their own accounts,
  quota and no cross-triggering (the offline kit checks only volumes, links
  and files); the run from the owner link at desktop width and 375×629
  through sign-in, connect, reply, share, board and PR update, not the
  simulated sign-in and connect of the browser tests; a restart between a
  real issue and an unmentioned follow-up, then logout and repository
  withdrawal with queued and admitted work; and her chosen engine
  implementing an edited board, not code reading the revision text.
- **Shared GitHub App key: solve before wider use.** The pilot trial hosts
  share the `niwa-playground-bot` App private key. That is accepted for
  trusted pilot testers on disposable repositories, but whoever holds the key
  can act on every installation of the App. Solve it before more people use
  it. Recorded alternative: device-flow user tokens can be refreshed without
  `client_secret` (GitHub docs, "Refreshing user access tokens": the secret
  is required unless the token came from the device flow; user token 8 h,
  refresh token 6 months), so a host may need only the public client ID.
- **Move GitHub-specific setup into the GitHub connector plugin.** Core still
  holds GitHub setup: `niwa-github-onboarding.el`,
  `relay/viewer/viewer-github.js`, and the GitHub parts of
  `niwa-collaboration-lobby.el` and `viewer.js`. Define a generic
  connector-setup contract (setup steps, status, panel, disconnect) and move
  those parts behind it, so a GitLab connector reuses it. The Python helpers
  already live in `connectors/github/connector/`.
  Today's onboarding is shaped by the GitHub pilot: one shared App, the
  playground repository and GitHub-only panels. That is acceptable for the
  pilot, but generalize it before a production release.
- **Browser onboarding: deferred decisions.** Agreed, built partly or not yet.
  - *Installation capabilities.* Show the bot, repository, verified user and
    read, reply and PR capabilities before starting, and offer a recheck for
    pending or declined grants. Gap: the connector returns the installation
    permissions and core discards them; organization approval looks the same
    as a missing installation.
  - *Repository choice.* Any authorized repository must be selectable, and a
    delayed approval recoverable. Gap: the helper returns only the first 100
    choices, and Check again appears only for an empty list.
  - *Private checkout sync.* After a private clone, fetching must keep
    working. Gap: nothing refreshes the checkout with the App; only the
    first clone uses it.
  - *Whose quota.* Show which account served a task and its delegated
    workers, from launch evidence, silent when unknown (no "account unknown"
    label). Gap: only a general warning; verify an actual worker.
  - *Watcher health.* Show live state after changes. Gap: "watching" means
    enabled, and the panel says "Only you" even when admission was edited.
  - *Pre-watch summary.* Before Watch, show who can start, how follow-ups work
    and which model runs. Gap: the panel shows generic text; models are on
    another page.
  - *Filters.* Owners set programmatic and semantic filters themselves.
    Gap: the panel says "edit matchers in Emacs".
  - *Project setup in chat.* Workspace chat sets up an existing project with
    ordinary Git, instructions and dependencies, but never creates a
    workspace. Gap: no handoff to the Connect panel, and an earlier file can
    block the clone.
  - *Host instructions.* Sensible host guidance reaches browser-created
    projects. Gap: the kit copies it only through its CLI; browser-created
    workspaces start empty.
  - *Issue, reason and model together.* A task shows the issue, why it
    started and the serving model. Gap: they sit on different surfaces.
  - *Board revision.* A board-driven task names the revision it read and
    flags a newer one, without live sync. Gap: review records code and text,
    not the board revision.
- **Link tiers: list them and decide who can do what.** Write down every link
  kind (host, workspace, session, artifact), each tier (view, full, owner) and
  named invitations (host and workspace scope only), with what each may open,
  edit, share, manage and be notified of, from `collaboration.md` and the
  code. Decided 2026-12-14: a workspace View link only lists sessions; only
  Full opens them, and tasks and Workspace chat stay owner-only. Revisit
  whether View should open ordinary sessions read-only, without broadening
  the reserved rooms. Also open:
  - *Owner-link replacement as recovery.* It should end old inherited access
    too. Gap: derived grants point to the literal parent `host`, with no
    rotation generation, so an old bookmark may survive; the kit test
    compares only primary hashes.
  - *One host rotation.* Rotate the primary owner link from Emacs and the kit
    alike. Gap: only the kit has it.
  - *Equivalent invitation management in Emacs.* Add Replace, list the
    remaining labels and tiers in the revoke confirmation, and open host
    management without a running workspace. Gap: the browser does all three.
- **Workspace chat and model settings: remaining gaps.** Workspace chat is
  reachable from an empty workspace, and Inbox task rows name the rule and
  whether the task started directly or via the Router. Still open: label a
  follow-up that reused a bound task; explain each role's effective preset,
  backend, model and effort (workspace default, preset, tier or override) and
  distinguish what ran from what a new task would use; verify that settings
  changed in Emacs appear in the browser and the other way round.
  Also: expose each role's effective preset and its source in both
  interfaces with the same setters (today only a Lisp API in Emacs); record
  routing facts (rule, reuse of an existing task) when the thread is routed
  and render only those, never infer reuse from `:created`; and say beside
  New threads that Workspace chat also routes incoming work.
- **GitHub and GitLab webhooks with polling fallback.** On hosted Niwa, use
  verified issue, comment and PR/MR events to wake the matching connector,
  not to start tasks directly. Route by GitHub installation and repository
  or GitLab instance and project. Coalesce bursts and reconcile missed events
  with slower polling. Keep polling alone for desktops without a public
  endpoint. Test both forges for duplicate and forged events, recovery after
  downtime and API budgets shared across repositories.
- **Bot mention autocomplete and highlighting on GitHub and GitLab.** In the
  playground, GitLab suggested the bot when typing `@project…` and highlighted
  the submitted mention. GitHub offered no completion for the App and showed
  `@slug[bot]` as plain text. Check both behaviors in issue bodies and comments
  without suggesting or linking an unrelated `@slug` account. Where native
  support is missing, let users copy the exact command from Niwa and see when
  it was recognized. Verify task admission separately.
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
- **Reviewed publication: merge approval and GitLab.** Reviewed draft PRs for
  GitHub (one approval per publish or update, write tokens minted outside the
  agent, review feedback routed to the originating task and worktree) are
  implemented; see [provider setup](workspace-providers.md). Merging stays
  human-only. If merge approval is added, bind it to the forge, repository,
  PR/MR, head and target, and reconcile an uncertain write instead of resending
  it. GitLab's merge `sha` pins the source head but not the target, so test
  stale heads, retargeting and replay.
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
- **Trace fresh worktree index loss.** Two sweep worktrees on 2026-12-12
  showed every file as deleted and untracked. [Bootstrap](development.md#worktree-bootstrap)
  now detects an empty index. An alternate `GIT_INDEX_FILE` during `git worktree add`
  can reproduce the symptom, but the original cause is unknown. On recurrence,
  capture whether that variable is set at creation and compare `git ls-files`
  with it unset immediately after creation and after bootstrap.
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

Revisit compaction as well. Models with small context windows, such as Codex
`gpt-6.3-astra`, compact very often. Survey how other harnesses handle it
(Freehand, the Pi harness and others), then consider letting the model
control compaction, keeping what it needs through files it can already write.
Measure compactions per task and the cost of each before changing the
default.

### Resource inventory and naming

Compare the [candidate inventory](#resource-address-candidates) with the
[existing resource families](address-to-resource.md#supported-families)
before adding more. Check each candidate's owner, lifetime, discovery,
read/write operations and user-facing name. Compare [mentions](mentions.md) with
addresses: `@mcp` attaches content, `mcp://` locates it. Share lookup where
possible without turning a reference into an action. Identify missing views
and redundant discovery paths.

Resolve the collision between `artifact://` (read-only session tool results
and execution logs) and [workspace artifacts](view.md#artifact-store)
(HTML, files, whiteboards and documents). Decide how to find and link a
deliverable across sessions, including `shared://` and remote HTML, versus
ordinary files and temporary `work://` notes. Check saved transcript links
and remote access before changing names.

#### Resource address candidates

These are possible reads, not new permissions or settled names. Prefer an
existing family where it fits. Keep useful filters and explicit actions.

| Area | Reads to evaluate |
|---|---|
| Discovery | `skill://` descriptions and `tools://` calling contracts for this caller; installed Info manuals and nodes (`info://`). |
| Session work | `tasks://` checklist and dependencies, `goal://` status and usage, links to draft and accepted plans under `work://plans/`. |
| Agents and sessions | `agent://` activity alongside results, `sessions://` workspace roots, `requests://` delegated work and reports. |
| Background work | `executions://` caller-owned live work and links to retained output; `schedules://` wake-ups, workspace jobs, runs and Watchdog status. |
| [Inbox](workspace-providers.md#look-up-an-inbox-event-or-thread) | `inbox://` connections, threads, subscriptions and event receipts. Distinguish stored facts from a fresh provider fetch. |
| [Outbox](workspace-providers.md#reply-and-execution-boundaries) | `outbox://` lists permitted replies (`outbox://replies/SEND-ID`) and [draft pull requests](workspace-providers.md#reviewed-draft-pull-requests) (`outbox://publications/ID`). Show review status, uncertain outcomes and receipts. Never approve, retry or send on read. |
| Deliverables | Workspace artifact index, files, assets and versions; `shared://` discussions, history, libraries and previews. |
| History and review | Turns, mail, attachments, forks, note drafts, patch and rewind previews; workspace, worktree and execution target. |
| Other scoped views | Roles, presets, models, quota, plugins, hooks, context, memory review, diagnostics, collaboration status and selected editor content. |

### Discover skills and tools through resources

- Replace the automatic skill catalog and `ListSkills` with “Read `skill://`
  for descriptions and available instructions.” List each enabled skill once
  by readable address. Let the model use plain guidance; keep
  `disable-model-invocation` on model-initiated `Skill` preparation, not
  discovery. Preserve explicit `$skill` workflows and shared preparation.
  Verify `$pair` works interactively and cannot stall unattended work.
- Try `tools://` for the caller's available tools and `tools://NAME` for a
  full calling contract. Reuse the catalog behind `ToolSearch`; retire the
  separate listing and search tool if discovery and recovery still work.
  Reading an address must never run a tool or change its availability.
- Compare with today's prompts on real tasks without naming skills or tools.
  Check spontaneous use of `implement`, specialist discovery, correctness,
  cost, latency and interruptions. Do not require a catalog read each turn.

### Work-mode tool sets

**Rethink presets:** limit permanent tool definitions, not access to other
permitted tools. Keep Read, Bash, ApplyPatch and Eval in `niwa-lean`, Bash
and Eval in `niwa-bash`. Reach specialists on demand through live Eval and
[resource discovery](#discover-skills-and-tools-through-resources). Use Read
via Eval in `niwa-bash`, not shell address substitution. Resolve `Skill`'s
native preparation requirement. Verify both engines, role restrictions and
unattended sessions (no `Ask`) before considering default changes.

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
their agents, and from any turn that took up Router mail, even in an owner
chat (see [Agents](agents.md)). Revisit a smaller unattended preset when
presets are re-derived from the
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
