# AGENTS.md

## Project Overview

**niwa** is an Emacs Lisp package that provides a visual workflow for
interacting with LLMs during programming. It enables overlay-based
instruction management for AI-assisted development with direct gptel
integration.

## Coding standards

Read [CODING_STANDARDS.md](CODING_STANDARDS.md) in full for diff review.
For other work, read the sections that apply:

- Design and implementation: [deep harness through responsiveness](CODING_STANDARDS.md#deep-harness).
  Preserve user state and host authority. Follow [no backwards compatibility](CODING_STANDARDS.md#no-backwards-compatibility);
  read the migration rules there when touching stored data.
- Behavior changes and maintained docs: [ADRs and documentation](CODING_STANDARDS.md#adrs-are-revisable).

When explaining order, flow, ownership, or a tradeoff to a human, including in
chat and reviews, see [Visual aids](CODING_STANDARDS.md#visual-aids).

## Documentation map

Before planning or changing an unfamiliar area, consult the
[documentation map](docs/index.md#documentation-map) and read its relevant
contracts. This file keeps the entry rules and retrieval triggers; the
[working-material policy](#working-material) below sets destinations for plans,
investigations, and reports.

Each `.el` file also describes its purpose in its `;;; Commentary:` block.

Before working in `relay/`, `shared-editing/` or `remote-artifact/`, read
[relay/AGENTS.md](relay/AGENTS.md),
[shared-editing/AGENTS.md](shared-editing/AGENTS.md) or
[remote-artifact/AGENTS.md](remote-artifact/AGENTS.md), respectively, for
scoped contracts and checks.

## Module reference

Read [`docs/module-map.md`](docs/module-map.md) when locating a module or
choosing where a change belongs. It maps the entry point, data model, views,
prompts, agents, tools, and support modules. Area-specific design and behavioral
contracts remain in the documentation map above.

## Development contract

Use the relevant sections of the [development guide](docs/development.md):

- Code changes: [code style](docs/development.md#code-style) and, for dependencies
  or entry points, [loading and initialization](docs/development.md#loading-and-initialization).
- Before changing prompts, requests, callbacks, tool calls, presets, buffers,
  transcripts, session flow, agents or coordination, follow the
  [gptel source rule](docs/development.md#gptel-source-rule).
- Writing tests: [testing conventions](docs/development.md#testing-conventions).
  Running checks: [testing](docs/development.md#testing), [byte compilation](docs/development.md#byte-compilation)
  or the relevant acceptance check. The [checks table](docs/development.md#checks-before-committing)
  requires the affected tier once before merging a branch. The commit hook
  runs no tests; CI runs the full suite and fresh-file lane after a push.
- Setup, packaging and deployment: consult their instructions when working on them.

For interactive commands, see [README.md](README.md#usage).

## Working material

- Put ordinary investigations, reports, working notes, drafts, and handoffs in
  `workspace://work/`, not `.scratch/`. This applies to full reports as well as short
  summaries and takes precedence over general scratch-storage guidance in the
  backlog and agent docs. The [shared-note lifecycle](docs/memory-notes.md) owns
  authoring, extraction and disposal details.
- Use Markdown for notes, one topic per file; search first and update relevant
  existing material. Use a descriptive first heading and source/task attribution
  in prose; there is no note header or lifecycle label to maintain. Keep actionable
  open work in the tracker/backlog, not temporary notes as a task store.
  All notes and attachments reach age-readiness after 14 days without modification
  by default (`niwa-working-note-max-age-days`, nil disables automatic disposal).
  Deletion is permanent, without undo or trash. Reading does not reset modification
  age; observed active use still prevents cleanup.
- Keep managed session plans in `sessions://current/plans/`; curate selected durable lessons
  into memory. Read-only requests and Plan-mode write restrictions still apply.
- Preserve explicitly invoked skills' configured workflows and destinations,
  including the local issue tracker below. Do not rewrite plugin skills or
  relocate their files merely to follow the ordinary-notes default.
- `.scratch/` is local-only, for skill workflow files and disposable execution
  material such as checkouts and logs. Never track or commit anything under it.
- `.niwa/shared/`, addressed through `workspace://work/`, is untracked,
  machine-local and temporary. Memory consolidation extracts lasting lessons
  from quiet files and then removes them, so never cite shared files from
  tracked documentation; put durable facts in memory or maintained docs.

## Agent skills

### Issue tracker

The Matt Pocock skills' local issue-tracker workflow keeps issues and PRDs under
`.scratch/<feature-slug>/`. Preserve that workflow; its files remain local-only
and must not be committed. This is not the default destination for ordinary
notes or handoffs. Promote implemented decisions to maintained docs when they
describe the current system. See `docs/agents/issue-tracker.md`.

### Triage labels

The default canonical triage labels are used unchanged. See `docs/agents/triage-labels.md`.

### Domain docs

This repo uses a single-context domain layout with root `CONTEXT.md` and ADRs under `docs/adr/`. See `docs/agents/domain.md`.
