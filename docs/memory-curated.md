# Curated memory

## Memory flow

```mermaid
flowchart TD
    A[Context worth retaining] --> B{Explicit save request?}
    B -- Yes --> C[Honor the requested scope]
    B -- No --> D{Useful durable context?}
    D -- No --> E[No save needed]
    D -- Yes --> C
    C --> M[Read the memory manual]
    M --> F[Create or update topic file and index]
    F --> G[Discover through future memory context]
    G --> H[Verify drift-prone claims before relying on them]
```

## Layout

```
.agents/memory/
  MEMORY.md             ; delivered index
  user-style.md         ; topic file
  issue-tracker.md      ; topic file
  external-systems.md   ; topic file
```

`MEMORY.md` is an index, not a body store. It is the only curated memory
file delivered automatically. When memory is selected, the first 200 lines
of each available index are considered in configured root order. Each nonblank
index gets a heading with its readable `memory://ROOT-KEY/` address, even
if no rows match. Discovery shows only the linked titles of canonical rows,
including duplicates. Resolve relative links under that heading. Summaries,
other prose and modification dates stay in the full resource view.

Topic files hold the actual durable memories. `MEMORY.md` entries should
stay short, usually one line under about 150 characters:

```markdown
- [Title](file.md) - one-line relevance hook
```

Put the terms someone would search for in the topic title itself. Standard
and Minimal prompts show linked titles without summaries.

Read `memory://` for all visible indexes in order, or `memory://ROOT-KEY/`
for one source. These views turn relative Markdown topic links into explicit
addresses so equally named topics remain distinct. Read the source's
`MEMORY.md` before editing it: store relative links, not the projected ones.
Search the journal separately at `memory://journal/` for dated evidence.

## Topic Files

Each topic file uses YAML frontmatter:

```markdown
---
name: User style
description: Communication and review preferences for this user
type: feedback
modified: 2026-05-08
---

Prefer terse completion responses after code edits.

**Why:** the diff and tests already show most routine details.
**How to apply:** summarize material outcomes, risks, and verification
instead of replaying every edit.
```

Supported `type` values:

- `user`: stable details about the user's role, goals, expertise, or
  durable preferences.
- `feedback`: reusable guidance about how niwa should approach work,
  including corrections and explicitly confirmed non-obvious approaches.
- `project`: enduring context or motivation not otherwise recoverable from
  code, Git history, project instructions, or maintained documentation.
- `reference`: otherwise undiscoverable pointers to authoritative information
  in trackers, documentation, or external systems, with their purpose.

`modified` is the local date of the last content change, as `YYYY-MM-DD`.
Accepted review proposals stamp it and keep it when nothing else changes;
manual edits should update it. It records age in the file itself because
checkouts and copies reset file modification times. Topics without it
remain valid.

Feedback and project memories should preserve enough context to be
actionable later. Prefer a direct rule or fact followed by `**Why:**`
and `**How to apply:**`.

## Save Policy

Ordinary saving is optional. Keep reusable knowledge in the categories above
when it will help a future task. No entry and no memory change are successful
outcomes. Do not treat an empty index as a task to fill, or infer a lasting
preference from silence or an ambiguous one-time reaction.

Tasks, blockers, deadlines, progress, and decisions belong in the project tracker
or maintained documentation. Conversation state and continuation details belong
in session context and compaction. Avoid speculative conclusions and duplication
of code, Git history, project instructions, or maintained documentation.
Debugging fix recipes normally stay with the code and commit; a distinct reusable
lesson may qualify, but the activity itself does not. A reference points to the
authoritative source instead of copying its changing contents. These defaults do
not veto an explicit request to preserve a particular fact. Avoid retaining
secrets or unnecessary personal information; keep the scope the user asked for.

Saving is a three-step operation:

1. Choose the correct memory root.
2. Create or update a topic file under that root.
3. Add or update the one-line pointer in that root's `MEMORY.md`.

Update existing memories in place. For new memories, use global memory
for cross-project user preferences or broad feedback, and local memory
for project-specific feedback, project context, or local references.
Prefer `.agents/memory/` for portable memories that other agent tools
can share. Use `.niwa/memory/` for niwa-specific behavior or
schema. Record known dates absolutely so relative wording does not drift.

When the user asks to remember something, save it within their selected scope
using the topic/index format. When they ask to forget, remove the relevant topic
content and pointer, preserving unrelated information. Do not invent an approval
gate solely because the requested fact is more ordinary than the default policy
would choose to save. A separately requested report-only review retains its
actual approval boundary.

## Prompt inclusion and delivery

Standard (`niwa-standard`) and Minimal (`niwa-minimal`) automatically deliver
visible roots and linked titles as retained `context-memory` reminders on
both engines, not linked topic bodies. A short note beside the index treats
memory as prior context, not proof or permission, and honors requests to
ignore it. It points to `niwa://docs/memory.md`, which must be read before
any memory mutation, including model-initiated saves.

A custom preset can select or omit
`memory` in `:context-components`. This selection does not change authorized
explicit lookups through `memory://` or erase already delivered history.

A missing or blank index contributes no excerpt. An explicit `memory://` read
also returns guidance for configured roots, even before the first save.
If there are no excerpts
or errors, normal delivery skips the reminder until there is something to
report. When a previously delivered index becomes empty or is removed, an
update supersedes the earlier contents without rewriting prior messages.
An index read failure is reported as unavailable and retried, not treated
as an empty index. Unchanged observations already in the selected history
are not sent again; available indexes can be redelivered after context loss.

Discovery caches parsed title links for each index and the prompt template
independently by file version. It checks local root eligibility and addresses
on each render. To avoid repeated remote
path probes, it remembers remote root resolution (including exclusions and
outages) for the workspace target and configured roots. After a remote path
change, `(niwa-system-clear-prompt-component-cache 'memory)` forces a new
check. Explicit `memory://` access always resolves roots afresh.

The named worker role selects memory; explorer, verifier, and reviewer do
not. The unnamed agent role inherits its delegator's selection. Inbox-triggered
tasks only receive workspace-contained local roots, not user-global roots or
indexes that resolve outside the workspace. Stateless buddy prompts include
their current memory snapshot directly.

## Staleness

Memory is context, not proof. A memory that names a function, file,
command, flag, or external resource records what was believed when the
memory was written. Before recommending or acting on such a memory, the
model should cheaply verify it against current files, docs, git, or the
external system.

If the user says to ignore memory or not use memory, the model should
proceed as if `MEMORY.md` were empty. It should not apply remembered
facts, cite them, compare against them, or mention them. This is a rule for
using context, not a request to change delivery settings or redact history.
