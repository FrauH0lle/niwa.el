# Project backlog

Canonical home for concise future-work requests and unresolved defects.
Detailed plans, investigations, and review reports belong in `workspace://work/`.
Read this before planning work in any listed area.

Use the inbox for ideas that have not been investigated yet. Promote an
item to a detailed entry when its scope and current status are understood.
Remove items when they are implemented, obsolete, or no longer valuable.

## Inbox

- Make Usage also visible in browser
- Get inspiration for prompts and instructions from deepseek superagent prototype

- **Steer from the browser.** Let the browser send a steering message to a
  running turn, as Emacs can.
- **`/btw` during a running Claude Code turn.** `/btw` forks settled native
  history, so while the parent turn runs it refuses with "/btw needs settled,
  current Claude history; finish a parent turn first"
  (`niwa-claude-code-btw.el`). A side question is most useful exactly then.
  Fork from the last settled history, or the current one up to the running
  turn, so `/btw` works without waiting for the parent request to finish.
- **Live acceptance of the tool-name cutover.** The model-facing tool renames
  (2026-12-17) were verified only with offline gptel and simulated ACP
  fixtures. Run representative turns against live gptel providers and the
  Claude Code CLI. Check that models find and call the new names without
  retries. Test a remote handoff and migrate original closed sessions, not
  just fixtures or copies.
- **From an annotated screenshot to a draft PR/MR.** Give a vision-capable
  model the actual issue image, not just its URL. Test “move this button here”
  with an arrow marking the target. Verify the change in a browser on desktop
  and mobile. Let the owner preview and approve the exact before/after images
  and reply text before any upload or post. Respect attachment access controls
  and verify that the screenshots render for the intended audience.
- **Tool rendering: a pretty header and body for every tool call.** A
  specialist called through live Eval should show its own result when safe,
  as in `web-fetch: <host>`. Give every tool a readable header
  and a readable expanded body. A few plain exceptions, such as `wait-for-mail`,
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
  whether the task started directly or via the Router. Emacs and the browser
  share launch previews with `niwa://presets/`. Still open: distinguish what
  ran from those prospective settings in task views; expose each role's
  preset, backend, model, effort and sources with matching setters in both
  interfaces and verify changes in both directions. Label bound follow-ups;
  record routing facts (rule, reuse of an existing task) at routing time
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
  providers' subscription terms before relying on unattended use. Design references:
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
  `sessions://current/agents/`. Descendants end when the parent consumes the
  final result. A turn quiet for `niwa-agent-stall-report-minutes` sends
  its parent one notice, and an agent stopped by a niwa hook ends with a note
  naming the stop so the parent can resume it (2026-12-12). Turns the Claude
  Code hook bridge stops after its 30 s wait are now labelled from Claude's
  `hook_response` receipt, and a workspace-wide lag gate (`niwa-admission.el`)
  delays new agents, agent mail starts and background root turns while
  Emacs lags (2026-12-12). `ask` is no longer offered to unattended roots or
  their agents until the owner sends a turn, nor in a turn that took up Router
  mail; blocked tasks report their question instead (2026-12-12). Still open:
  `ask` has no timeout; and agent reports to a chat the user is watching wait behind the lag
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
  thread binding. Today `inbox` `hand_back` releases the whole thread
  binding. This changes the per-thread epoch and binding routing in the Inbox
  (see [Workspace provider connections](workspace-providers.md)). No ADR
  covers thread binding today (ADR 0139 covers admission only), so a new ADR
  records per-message routing. Idea "per-message hand-back" from DeepSeek's
  dsh-superagent-prototype.

## Browser verification

- **Run complete browser integration in CI.** Add a dedicated Chromium job
  for the full shared-editor suite and live local browser, relay and remote
  artifact scenarios. Exercise HTML **Discuss** under the actual response
  headers from Emacs and the rebuilt relay. Fail the job on missing prerequisites.
- **Split independent browser scenarios.** Give phone and desktop layouts,
  reconnect recovery and pending decisions independently runnable tests. Keep
  ordered steps together only when the transition is what the test proves.
  Verify that an early failure no longer masks later changed assertions.
- **Automate installed-package acceptance.** Provide one command that installs
  the Eask archive in isolation, starts a cold Emacs daemon outside the checkout
  and exercises `/browser` through its autoloads. Verify packaged viewer assets,
  chat and HTML without Node on the host path, and listener shutdown on stop.
- **Consolidate browser checks.** Give local development and CI one browser
  runner with affected and full modes. Report the suites selected, fall back
  to the full set for unmapped browser changes, and use the same commands in
  the development and scoped check instructions.

## Defects

- **Ask the browser user before a model switch trims.** A browser
  collaborator's model or preset change that no longer fits the context
  trims unattended (`niwa-model-switch`, 9f2b8450), because a
  `read-multiple-choice` would ask whoever sits at Emacs. Ask the person who
  made the change in the browser instead, with the same trim, compact and
  cancel choices through the existing remote interaction form, and fall back
  to the unattended trim only when nobody answers.
- **Confirm agent request estimates track the meter after the overflow fixes.**
  In the 2026-12-19 sweep, eight retained gptel agents (Astra, 252k usable)
  hit 15 context-limit rejections although their last meters read 42-68% of
  the limit. Two causes were reproduced from the transcripts and fixed: the
  size check charged replayed Responses `encrypted_content` from earlier turns
  at chars/4 (perf-harness-3: ~140k phantom tokens), and a rewritten
  `niwa-render-data` block invalidated recorded tool batches, so the next turn
  replayed the untrimmed transcript (lease-tramp 107k -> 386k, control-programs
  152k -> 479k). Mail no longer re-wakes an agent into the request that
  overflowed, and a refused request gets one automatic summary first. In the
  next sweep, compare `context-refused` estimates with the last meter; a gap
  beyond chars/4 noise means another counted payload part remains.
- **Tool results without a declared size limit skip the spill step.**
  Output spilling applies only to tools declaring `max-result-size`; `read`,
  `grep`, inbox, `wait-for-mail`, delegation and `skill` results enter a
  request unbounded. The 2026-12-19 overflows came from estimate drift, not
  from these, so bound them when a measured case appears.
- **Working-context edit fails with "no longer matches request".** A sweep
  agent (`control-programs`) trimmed twice, then its third edit failed with
  this error although it fetched and edited in one form. Reproduce from its
  transcript before assuming a stale cross-call buffer.
- **First Claude request after a `$skill` start can fail its context receipt.**
  On 2026-12-19 a fresh Claude Code root (Opus, `niwa-compaction` t) started
  with `$weekly-sweep` stopped at its first tool batch with "Claude did not
  acknowledge required context before continuing"
  (`niwa-claude-code-context-check`). A plain follow-up resumed it. Modules had
  just been reloaded into the running Emacs, so reproduce in a clean Emacs
  before attributing it.
- **Partially priced models.dev rows drop a previously priced model.** A
  catalog with every needed provider but one listed model missing a rate field
  replaces the cache without that model. Its meter then hides the dollar total
  (fail-safe, not a wrong figure). Keep the previous rate for a listed model
  whose new rate is incomplete.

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
- **Graphical view failures.** Two cases fail in the graphical test run on
  both master `26632c23` and the tool-name cutover (2026-12-17): a stale
  draft-wake assertion and a short-draft composer height. Decide whether
  the assertions or the behavior are wrong.
- **Journal concurrency flake.** A journal process-concurrency test failed
  once in a full run (2026-12-17) and did not recur under stress. The test
  now reports the competing client's output; capture it on recurrence.
- **Closed sessions keep runaway publication history.** Collection runs only
  for an open session after it publishes. A session that published 8,570
  generations on 2026-12-02, before the bounded collector (`1042d400`), still
  holds 17 GB in `.publications` because it has not been collected since.
  Collect closed sessions too, for example on open or from a command, with
  the same retention and proof rules.
- **Unidentified lock holder behind idle stalls.** On 2026-12-12 an
  idle-scheduled task froze the event loop 29 times for up to 17 s while
  another process held a control lock. Scheduled background work now tries
  control locks instead of waiting and retries with backoff, so the freeze is
  gone, but neither the task nor the holder is known. Lag rows now name the
  deferred task (`niwa-transport--idle-attempt>...`) and count active turns.
  When contended retries or a stall reappear in telemetry, identify the
  holder and check whether it holds the lock longer than it needs to.
- **Recovery-marker control programs on remote sessions.** Synchronous
  control programs blocked a long TRAMP session 14-26% of wall time on
  2026-12-19. Batching journal capture, collection and coordination reads
  and streaming large programs over a pipe removed most of it. Recovery-marker
  checks still run about 29 synchronous programs (about 1.0 s) per turn on a
  remote session. Batch them with the other turn-start reads or make them
  asynchronous.

## Harness guidance and work-mode tool sets

Defer the harness, repository and context benchmarks until after the weekly
sweep. Use evidence from the sweep for the [context default](#context-default).

Follow-ups from the Freehand paper ([arXiv 2612.02442v2](https://arxiv.org/abs/2612.02442v2),
Dec 2026). Freehand gives the model a descriptive prompt of about 200 words,
one `bash` tool with model-set timeouts, an editable transcript, and a
per-turn meter of context, tokens, cost and time. With frontier models
(GPT-6-astra, Claude Opus 5.5, Gemini 4 Carbon at high effort) it beat the
first-party harnesses by 5.1 points at 45% lower cost. With lower-tier models
(GPT-6 Sol, Claude Sonnet 5.5, DeepSeek V4.1 Flash) the first-party harnesses
won by 5.1-6.7 points. In its ablations, restoring Codex's prompt and tools
raised cost by 52-67%. The fixed-compaction variant cost 18% more on Agents'
Last Exam; the smaller cost increase on Terminal-Bench 4 was not significant.
Neither showed a detectable accuracy change. This matches the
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
$3.11 for Codex and $3.25 for Freehand. In these runs Freehand's Harbor adapter
sent no cache key and recorded no hits. niwa's first request carries 13.2k
tokens against Freehand's 0.8k:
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

### Repository comparison

Recheck the six historical fix pairs against the final candidate and the
frozen reference with matching usage accounting. Before live trials, check
for solution leakage through the running Emacs and verify grading isolation,
discovery, recovery and multi-turn behavior separately. After the
guidance, tool, delivery, context and workflow changes below, compare current
and lean with automatic summaries, then lean with model-managed context alone.
Judge correctness, exhaustion and interventions before cost. Run after
implementation with verified routing and spend limits. Keep automatic
summaries available for comparison until recovery is proven.

### Guidance audit

Compare the revised guidance with the previous version on matched, realistic
multi-turn tasks. The revisions cover all 29 tool descriptions, system and
role prompts, reminders and recovery guidance. Check verified outcomes,
collaboration, specialist discovery and recovery. Count interruptions,
reminders, extra turns, `execution-io` polls and total cost. The earlier
single-turn trials cannot establish how the guidance works interactively.

**Skill removal candidates.** A usefulness review on 2026-12-19 found these
candidates; the user decides what to remove. Check each candidate's references,
including other skills, before removing it.

- `review`: the `/review` command starts the same reviewer directly; removal
  loses only the `$review` route.
- `schedule`: nearly all of its guidance already lives in the `schedule` tool
  contract; it adds time shorthand and a polling recipe.
- `software-design-report` (project skill): no observed use; overlaps
  `artifact-doc`, `artifact-diagramming` and `artifact-explainer`.
- `analyze-log`: rarely used nowadays.

### Model-directed context pruning

**Benchmark the full package first.** Compare current root gptel sessions
(automatic compaction, meter off) with the same setup plus all three:

- Let the model repeatedly remove, condense or reorganize any completed work
  in its active context, or leave it untouched. No preselected result or note size.
- Give brief instructions explaining what changes on the next request, how
  to recover originals and how to read the meter. Don't prescribe when to edit,
  what to keep or how to solve the task.
- Enable the [context meter](#context-meter) from session start. Verify the
  model receives the instructions and accurate feedback across edits before
  running the comparison.

Match model, effort, tasks, ordinary tools, permissions and emergency fallback.
Start with the [live Eval prototype](reminders.md#working-context-opt-in),
not a new resource or a required group-ID language. Test recovery of just
the missing lines from the originals without quoting bulky results.
Preserve full history, paired calls and results,
and trusted instructions separately from model notes ([ADR 0142](adr/0142-edit-the-working-selection.md)).
Claude Code owns its native history. Compare Freehand and Pi's compaction
policies before changing defaults, especially for `gpt-6.3-astra`.

- **Last-request cache hit rate in the meter.** The cumulative `cached` share
  hides a recent cache invalidation, which is what matters when deciding
  whether another edit pays off. Evaluate adding the previous request's hit
  rate after the 2026-12-19 sweep; leave the line unchanged until then.
Repeat the six gptel multi-release build tasks through ordinary Claude Code
subscription ACP, pairing the native policy with optional fresh-session
continuation from selected Org evidence. Keep the native window and allow
extra turns. Verify delivery, terminal acknowledgement and no repeated effects.
Measure whether edits avoid native compaction; report fallback and mixed
runs separately without treating compaction itself as failure.

**Live Claude Code child acceptance.** Exercise a retained agent's context
edit through real ACP. Check that the replacement conversation uses only the
child's selected history, queued mail survives and the parent receives one
result. Test cancellation and recovery after reopening the session.

Check that the next continuation, later sends and emergency summaries use
the same active view. A repeated `read` must not refer the model to contents
it can no longer see. Control for the protected batch boundary: the ordinary
fallback can have less compactable history in a tool-only turn.

Use externally verified, multi-stage tasks long enough for repeated edits and
actual baseline compactions, plus short controls where abstaining is a choice.
Include noisy builds, cropped and stale screenshots and delayed recall. Allow
both selective reading before delivery (Freehand Fig. 7b) and editing after a
subtask (Fig. 6b). Keep bounded previews and access to full output. Measure
task success, total cost, elapsed time, first delivery, peak context, summary
cost, cache loss, edits, non-use and re-reads. Only then isolate components or
test a cue tied to the compaction gate rather than the advertised window.

Vary how many calls follow a large result and how much of the prefix is
already cached. Repeat each pair in both orders. Find when editing pays for
itself by pricing cache hits, misses, output and any extra lookups separately.
Compare actual summaries per completed task, not just threshold crossings.

**Exact continuation replay remains open.** The [paired calibration](compaction.md#continuation-estimate-calibration)
found more Codex undercounts with both alternatives. Existing logs lack
complete request pairs with measured usage. On suitable approved recordings,
verify prefix and output replay before adding only new material to previous
input and output. Check encrypted reasoning, images, changed prefixes,
missing usage and worst near-window deficits before changing admission.
Hold the estimator fixed when comparing editing policies.

### Model-controlled execution and workflow

On long jobs, compare model-selected waits with early returns and completion
wakes. Count idle polls, missed completions, cancellation latency and cost.
Separately test batching actions and verification in scripts versus individual
calls, and model-chosen workflow and stopping versus prescribed steps and
behavioral reminders (Freehand Fig. 7). Keep external verification, required
guidance, permissions, resource limits and process cleanup fixed.

### Context meter

The [opt-in meter](reminders.md#context-meter-opt-in) ships on both engines.
Before the [full benchmark](#model-directed-context-pruning), verify live
readings across edits, recovery and compaction. On gptel, check the one-request
lag and reconcile cached input and cumulative cost with offline scoring.

On Claude Code, verify that root and child readings show the matching SDK
automatic compaction threshold, not model capacity. Check that stale or
unavailable policy leaves the denominator unknown, including after a model
change or restart. Check when native ACP costs arrive and reset. Measure task
completion, premature stops, compactions and cost on long jobs.

### Resource inventory and naming

Keep conditional discovery using existing grants and the common reference
for the [shipped families](address-to-resource.md#supported-families). The
offline comparison found no missing family. Drafts, previews, plugin and
hook state, assembled context, memory review, diagnostics and selections
would need new access decisions, not just names. Revisit only for a concrete
task. In the matched discovery trials below, compare unnecessary model calls
and missed resources against a common catalog with identical access checks.

### Discover skills and tools through resources

On live gptel and Claude Code sessions with Standard and Minimal, test
unaided discovery through `skill://` and `tools://` on tasks that name no
skills or tools. Compare old and clarified catalog labels. Include `implement`
as a user-only skill and verify that models can list but not invoke it.
Score discovery, reading and actual use separately. Verify real fork dispatch
and continued use of guidance after compaction. Track specialist discovery,
recovery, task success, cost, latency and interruptions.

### Context default

Keep automatic summaries as the gptel default until weekly-sweep evidence
shows reliable recovery on long tasks. Check Claude Code separately through
ACP. Switch the default to model-directed context and retire Niwa's automatic
summaries together only after acceptance. Preserve manual recovery and use
one policy across model tiers.

Deferred on 2026-12-20. The 2026-12-19 sweep gave no clean evidence: the Opus
root trimmed four times with fresh conversations and compacted natively once
at 365k of 367k, but gptel agents overflowed through two causes fixed since
(estimator charging replayed `encrypted_content`, background-command render
data breaking batch replay). Rerun a sweep-style session with retained agents
on both engines and compare trims, refusals, automatic summaries, lost work
and whole-run cost. A long `gpt-6.3-astra` session on 2026-12-19 (252k usable)
edited only at about 78% of the limit, as the Freehand-style prompt allows.
Judge that timing from evidence, not with a prompt threshold.

## Hook extensions

### Task transition events

Consider a task transition event when notifications or tracker synchronization
need to observe every completion. A hook matching `task-write` misses automatic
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
