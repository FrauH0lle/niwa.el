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
  `.scratch/always-on/issues/`.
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
