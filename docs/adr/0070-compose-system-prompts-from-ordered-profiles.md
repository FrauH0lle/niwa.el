# Compose system prompts from ordered profiles

Status: accepted. Incorporates ADR 0021's guardian boundary.

The approval-reviewer profile is superseded by [ADR 0139](0139-run-admitted-work-with-deployment-access.md).

## Current decision

System prompts use ordered profiles of reusable named components and inline
file/text components. A named component can read a file, supply literal text,
or produce dynamic content. Workspace-aware profiles explicitly include
workspace configuration and environment; validation rejects missing required
components and duplicate names. Main, agent, approval reviewer, and Buddy prompts
use this mechanism. The isolated context-summary generator owns a fixed prompt.

Role, tone, shared task policy, and memory use/save policy are separate
components. Main owns the general collaboration tone; worker, explorer, and
verifier share a reporting tone. Worker selects both memory policies.
Buddy selects memory context and use policy without saving instructions. The
save policy requires retrieving `niwa://docs/memory.md` before mutations; that
manual owns root selection, frontmatter, and index maintenance.

Retained agents freeze their behavioral system content and selected observation
names at spawn. Named workspace, memory, journal, environment, skill, resource,
and Goal observations are delivered according to
[ADR 0115](0115-retain-delivered-conversation-fragments.md), subject to the
profile's selection. Authored inline components remain in the system prompt.
Changing a retained role contract requires a new agent.

The `context-management` component belongs to the conversation that can edit
its history. Retained agents defer it until their own task boundary, engine,
Plan restrictions and tool roster are known at launch. Eligible agents freeze
it alongside the role, including the native continuation rules on Claude Code.
Default agents and skill forks inherit instructions, not the delegator's
[editor eligibility](../reminders.md#working-context-opt-in).

The `standard` profile uses seven interactive Markdown components: role,
objective, task policy, tone, progress, completion and references. A tone
change need not replace progress updates, reporting or clickable references.
The `minimal` profile pairs `bash.md` with the same interactive task policy.
Both receive workspace configuration, environment and linked memory titles
with brief trust, opt-out and manual guidance. The on-demand `skill` tool and
Standard's optional skill catalog carry invocation rules. Neither preset selects
`memory-policy`, `memory-save-policy` or `skill-policy` as static sections.
Deferring a tool does not
remove its consequences. The autonomous role needs the same authorization boundary,
including what to do when a required approval cannot be requested.

The approval reviewer receives only its trusted approval policy as a system
component. Actual root user turns, Goal objective, operation, target and authority
facts arrive as quoted evidence. It excludes tools, ambient conversation, memory,
skills and workspace instructions from the trusted system prompt. Its profile
is `permission-review`, with `:workspace-aware nil`.

The [architecture manual](../architecture.md) describes composition and retained
instruction delivery. The guardian described here was retired; see
[tool execution and access](../permissions.md).

### Versioned prompt overrides

Overrides follow the selected file, not the preset name. Only
`prompts/system/interactive-*.md`, `prompts/system/bash.md` and file-backed
`prompts/tools/*.md` descriptions participate. This does not open other
system policies, inline text, dynamic producers or summary prompts to file
replacement.

Mirror the built-in path under the workspace's `.niwa/` or under
`niwa-user-dir` (normally `~/.niwa/`). For example, Niwa resolves the
interactive role in this order:

1. `.niwa/prompts/system/interactive-role.md` in the workspace, only for
   [reviewed and approved content](../hooks.md#project-prompt-overrides).
2. `prompts/system/interactive-role.md` under `niwa-user-dir`.
3. The built-in role.

The two overrides never stack. Use regular UTF-8 files, not symbolic or hard
links. The settings directory must be local and absolute. If the checkout
contains the global settings directory, Niwa skips both sources rather than
trust a checkout's own approval database or treat project files as user files.

Start the override with a header on its own line, then a nonempty body:

```markdown
<!-- niwa: append sha256:HASH -->
Use the project's terminology when explaining examples.
```

Replace `HASH` with the 64 hexadecimal digits of the SHA-256 of the trimmed
built-in text encoded as UTF-8. For the role example, evaluate this in the
unmodified built-in `interactive-role.md` buffer:

```elisp
(secure-hash 'sha256 (encode-coding-string (string-trim (buffer-string)) 'utf-8-unix))
```

This base version is **not** the hash that authorizes a project file. `prepend` and
`append` separate the trimmed body from the default with a blank line;
`replace` uses the body alone. A malformed header or empty body leaves the
default in place with a warning. A no-op is ignored. Niwa never rewrites or
deletes the file.

Tool descriptions are resolved for the request, not installed on the global
tool. For a built-in short description, additions surround the short text but
the version tracks the full registered prompt. Explicit custom descriptions
and inspection-only offers stand as authored. Changing wording grants no
tools or permissions.

`niwa-system-prompt-component-report` reports the override and diff for each
changed component. `/prompt` (`M-x niwa-inspect-effective-prompt`) previews
the profile actually rendered, including custom profiles, and the configured
tools. A different base hash flags **Default updated** without disabling the
override. The diff compares the current built-in with the effective text, not
with a historical copy of the default. Review it before updating the header.

## Rationale and consequences

Explicit ordered composition makes prompt dependencies visible at their owner.
Shared policy has one home; roles retain distinct duties and machine-consumed
report formats. Guardians and summaries do not inherit the main task policy.
A retained role does not need a per-turn reminder to reconstruct policy that is
restored outside the compacted transcript.

Separating stable policy from changing observations avoids unrelated prefix
changes and keeps agent behavior predictable. The full `memory://` resource
provides summaries and absolute modification dates on demand.
Retrieving the memory manual reduces always-visible procedure text, but relies
on model compliance with the before-write trigger; compliance has not been
established for every model.

Keeping only the base digest lets authors extend a component without copying
the original or silently missing a change beneath a replacement. The component
cache stores only built-ins. Applying overrides after the cache lookup and
using request-local tool descriptions keeps one workspace's reviewed wording
out of other workspaces without changing tool registration or dispatch.

## Decision history

- **Memory discovery replaced dated index excerpts with linked titles.**
  Including the first 200 lines verbatim repeated summaries and unrelated
  prose in context. The same window now supplies links under each source
  address, leaving the full index available for explicit reads.

- **Retained agents moved editor guidance into the system prompt.** The
  reminder-only design left agents reaching the usable request limit during
  long sweeps. Like roots, agents now keep this responsibility outside the
  editable history. Only usage readings need recurring delivery.
- **The lean interactive prompt was split in December 2026.** A single coding
  role mixed tool inventory, strategy and communication. It duplicated native
  tool definitions and made an ordinary discussion sound like an implementation
  task. Separate paragraphs let the profile ask for a direct answer to questions
  and reserve verification reports for work. Project instructions already
  arrive through workspace delivery, so the prompt need not list filenames.

- **The installed manuals moved under `niwa://docs/` (2026-12-16).** The
  before-write trigger formerly named `niwa://memory.md`. Only its target
  changed with [catalog discovery](0104-keep-resource-addresses-closed-and-capability-neutral.md).

- **ADR 0021 isolated two guardians completely**, including excluding workspace
  instructions. Each owned a full trusted system prompt and received reviewed
  material as untrusted user content. Duplicating their small trust-boundary
  wording was preferred to a shared template because their authority and response
  contracts differed. The Goal guardian was tool-free and trusted explicit PRD
  or ticket references rather than independently investigating them.
- **The Bash guardian gained scoped workspace context in ADR 0070.** Documented
  project workflows can explain the command under review without importing the
  coding assistant or changing the guardian's authority. Ordered components
  replaced the blanket workspace exclusion. The former automatic Goal planning
  guardian was removed with the phase-based workflow; see
  [ADR 0067](0067-separate-planning-from-goal-execution.md#decision-history).
- **Captured prompts exposed repeated workflow and routing policy** across role
  text, descriptions, and unconditional verifier/reviewer reminders. Shared
  `task-policy` and role-local report contracts replaced these duplicates. Custom
  role names no longer acquire an undeclared read-only reminder. Tool authority
  did not change with that prompt cleanup.
- **ToolScript activation rewrote earlier system policy** to promote a tool whose
  schema already explained it. That activation policy was removed. Tool discovery
  and the later ToolCall surface retain their own contracts.
- **Memory inspection found saving procedures in passive Buddy requests and
  relative index ages that changed daily.** Use policy, save policy, and data
  were split. On 2026-09-08 the ordinary save procedure moved from the inline
  policy to the retrieved manual, preserving the visible before-write trigger.
- **Tutor mode was removed.** It required users to summon teaching before knowing
  they needed it and then refused the requested answer; ordinary chat answered
  those questions better. The pedagogical purpose moved to optional Buddy notes
  that can be ignored without interaction. Tutor profiles, presets, components,
  and tools were removed; ordered composition remains.

- **Delegated approval replaced advisory risk annotation in September 2026.**
  The accepted friction reduction requires actual user intent and the complete
  capability request. Because the reviewer can now approve an invocation,
  workspace instructions were removed from trusted system policy; evidence is
  supplied separately. The `guardian` workload is retained.
- **The main role stopped assuming programming in October 2026.** It had
  introduced the assistant as a pair programmer, which framed writing and
  research workspaces as off-task. Its identity line now names code, writing
  and research; the inspect-before-changing and citation rules cover documents
  as well as code. A preset or per-workspace role option was not added, because
  wording alone removed the assumption and every code rule still applies.
- **Root presets moved guidance beside the relevant context.** Standard used
  static memory use and save policies, and both presets used a static skill
  policy. Keeping short instructions with the index, catalog and tool avoids
  repeating full policies on requests that do not need them.
