# Harness guidance, tools and permissions: comparison and proposals

Design discussion from the Codex-caching and Terminal-Bench session
(2026-12-06/07), kept on branch `lean-harness/design` so it travels between
machines. Measured results and the agreed direction are in `docs/backlog.md`
(Harness benchmark, Work-mode tool sets); this handoff keeps the discussion
that is not decided yet. Move decisions into maintained docs or ADRs before
merging; this folder is a working packet, not a contract.

## Direction (user, 2026-12-07)

- niwa should orient itself to frontier models and be slimmer by default.
- The level of guidance must stay configurable so it can be raised for weaker
  models.
- Super agent and "less can be more" belong together: autonomous sessions get
  less guidance than interactive ones; the workspace chat needs its own
  instructions, different from task sessions.

## What one niwa request carries (default preset, sol run)

First request 13,198 tokens, against FreeHand 797:

- Tool definitions 37.5k chars (59%): descriptions 23k, parameter schemas
  12.6k. Examples are small (only Eval, ~0.8k). Largest: Eval 6.7k, Schedule
  4.9k, Bash 4.6k, Grep 4.5k, Monitor 3.8k, Read 3.3k, ApplyPatch 3.0k.
- Context reminders 13.3k chars (21%): Tools catalog 4.3k, Skills 3.4k,
  Resources 3.3k (work:// entry alone ~1.3k of note lifecycle rules), Memory
  0.7k, Environment 0.5k, Journal, Goal, Permission mode.
- System prompt 11.7k chars (18%): base 856, task-policy 3,703, tone 1,227,
  memory-policy 1,076, memory-save-policy 1,359, tool-orchestration 2,288,
  skill-policy 1,134.

## Proposals per component (not yet decided)

- Rule: send a component only when the capability it explains is present.
- Profiles own tools + prompt components + reminders; choose by session kind
  (interactive, workspace chat, autonomous task) and optionally by model.
  Today two choices are hard-coded: `niwa-system--prompt-profile-for-preset`
  and the constant `niwa-system-context-components`.
- Resource addresses: keep (user: models like them). Only Read, Glob, Grep and
  ApplyPatch resolve them; Bash cannot (`niwa-resource.el` keeps physical
  storage out of model-visible values). Keep Read wherever addresses are
  offered; it also fetches spooled long output (`artifact://`). Move the
  work:// note-lifecycle text to a niwa:// doc.
- ApplyPatch: interactive yes (human review + Rewind snapshots). Autonomous in
  a worktree optional; the lean runs used it unprompted.
- Glob/Grep: frontier models handle rg/find; make them discoverable, keep Read.
- task-policy: shrink to authorization, destructive actions, honest reporting;
  move situational rules (design review at 100x, skill conflicts, compaction)
  to where they trigger.
- tone: interactive only; autonomous gets "end with a report". Emacs citation
  links only in the Emacs chat.
- memory/skills/orchestration/tools catalog: only with the matching tools;
  catalog as names + one-liners or dropped (ToolSearch finds tools).
- Tool descriptions: build from mode and active tool set. Bash spends ~1.1k
  chars on sandbox fields that matter only in Ask or when escalation is
  possible; Bash says "Prefer Read, Grep, Glob, and ApplyPatch" even when they
  are absent. Move deep contracts to niwa://tools/*.md.
- Cache safety: tool definitions and the system prompt are part of the cached
  prefix. Decide them once per session from the profile; deliver changes as
  appended reminders (as retained context delivery already does); deferred
  tools via ToolSearch/ToolCall keep the declared list stable. Pi diffs prompt
  sections and records a patch in the transcript instead of rewriting.

## Adopt from Pi / FreeHand

- Long output: Pi saves truncated output to a file and returns its real path,
  usable from bash and read. User: "we take it".
- Bash edits in Rewind: FreeHand snapshots the working directory before every
  turn into a private git repository per folder (~/.freehand/snapshots/),
  borrowing the project's object store via objects/info/alternates and never
  touching the project's repository. Excludes gitignored files, files over
  1 MB and dependency/cache folders; 30 s timeout; /undo restores what the
  turn changed and refuses when someone else changed the same lines
  (SnapshotConflict). Source: freehand `src/freehand/snapshots.py`. niwa's
  Rewind covers ApplyPatch but lists Bash/Eval edits as coverage gaps
  (`docs/tools.md`, capture-coverage). User: look at it, maybe steal it.
  Requirements: the `git` program must exist (on the remote host too, for
  TRAMP workspaces), but the project need not be a git repository. The
  snapshot repository uses its own git directory with the folder as work
  tree; it borrows the project's objects only when the folder is a
  repository. Without git, niwa could keep today's Rewind and report Bash
  edits as uncovered. Open: snapshot cost on large trees and over TRAMP.

## Other harnesses (facts checked against sources)

- Pi: default tools read, bash, edit, write; optional grep, find, ls,
  powershell, codemode, tool_search; `--tools`, `--exclude-tools`,
  `--no-tools`, `defaultTools`. System prompt = one-sentence role, one line
  per active tool, rules derived from the tool set (e.g. "Use bash for file
  operations like ls, rg, find" only without grep/find/ls tools), project
  files, skills, cwd; Pi docs only as paths. No approvals, no sandbox; docs
  give isolation recipes (Docker, Docker Sandboxes, OpenShell, Gondolin
  extension that runs built-in tools in a local micro-VM while Pi stays on the
  host). Project trust gates .pi/ settings, extensions, MCP, SYSTEM.md.
- FreeHand: one bash tool (command, timeout_s, description), ~200-word
  prompt, no approvals, no sandbox, folder trust for AGENTS.md and skills,
  /undo snapshots, optional stripping of *KEY*/*SECRET*/*TOKEN* env vars.
- DeepSeek Harness: Minimal = its RL training composition ("You are a helpful
  software engineer assistant.", persistent bash 300 s, str_replace_editor,
  no compaction/skills/web/subagents, danger-full-access). Standard = full
  agent. On the V4.1 Flash card (Terminal-Bench 2.1) Minimal 90.6 vs Standard
  85.8, Pi 86.1, Codex 84.1, Claude Code 88.0. Minimal's lead may come from
  matching training, not from being minimal: a model-specific "guided"
  profile might best resemble that model's training harness.
- Published comparisons: HarnessTax (arXiv 2612.05657) finds harness choice
  changes cost far more than success (2 of 42 comparisons detectable, none
  after Holm); Pi on the cost-success Pareto frontier everywhere. FreeHand
  paper (arXiv 2612.02442): GPT-6-astra TB4 Pi 51.1/$3.89, Codex 54.6/$5.88,
  FreeHand 57.1/$3.12; lower-tier models do better in first-party harnesses
  by 5.1-6.7 points. Model-Harness Interactions (arXiv 2610.00917): TB4
  GPT-6 Astra Pi 60.3 vs Codex 55.6.

## Permissions: open discussion

- Pi and FreeHand have no approvals and no sandbox; the user draws the
  boundary. User's view: the workflow has shifted from single edit + review to
  "state the task and let it run"; Claude Code (niwa's model) now defaults to
  auto mode.
- niwa today: default mode `ask`, reviewer `user`. `edits` already means
  automatic edits within roots plus Bash/fresh Eval in required Bubblewrap
  confinement, with escalations to the reviewer (`auto` = guardian review
  first, else the user). docs/permissions.md is 1,662 lines.
- Candidate direction: sandbox-first default (Edits + automatic review of
  escalations), Ask as opt-in step review, keep hard denies, protected paths,
  credential masks and confinement; shrink what the model sees about
  permissions. Needs a walkthrough of how it works today before deciding.
- Possible evidence: count prompts and approvals per session from
  permission-log.eld in the user's own sessions.
- Next step agreed: walk through how permissions work today before deciding
  what to remove.

## Containers for autonomous sessions (user idea, 2026-12-07)

Run super-agent task sessions in a container: set up good confinement, give
the model Bash and let it work freely, without permission prompts inside.
This matches what Pi and FreeHand recommend and the "Container confinement
backend" backlog entry (one long-lived rootless container per session, the
worktree bind-mounted at its host path, children run through the container
engine's exec API; measured exec latency 100-200 ms through the API socket).

Why it fits:

- A real boundary: it also confines reads, unlike Bubblewrap in Edits, which
  keeps the host readable. Limits on CPU, memory and processes; disposable
  and reproducible.
- No prompts inside, so the model-facing permission text can mostly go: the
  lean profile is easier to justify when the environment holds the line.
- The worktree and git are the review unit; the coordinator reviews the diff.

Open questions:

- Toolchain: where the image comes from per project (a configured image,
  devcontainer.json, or a generic image with the project's tools installed
  on first use).
- Credentials: keep pushes, PRs and API keys on the host side (coordinator),
  not inside the container.
- Network: needs the shared domain allowlist from the backlog.
- Platforms: rootless Podman/Docker on Linux; a VM on macOS and Windows.
- Emacs edits the bind-mounted worktree on the host; TRAMP into the container
  stays for fully remote environments only (too slow for everyday editing).
