Set up niwa-native repository guidance for this workspace.

Workspace root: {{WORKSPACE_ROOT}}
Working directory: {{WORKING_DIRECTORY}}
Project target: {{TARGET_FILE}}
Personal target: {{LOCAL_TARGET_FILE}}
Project skills: {{PROJECT_SKILLS_DIR}}
User skills: {{USER_SKILLS_DIR}}
Project memory: {{PROJECT_MEMORY_DIR}}
User memory: {{USER_MEMORY_DIR}}
Hooks file: {{HOOKS_FILE}}
Hooks scripts: {{HOOKS_DIR}}
User-provided focus: {{ARGUMENTS}}

## Choose scope

Use `ask` before editing to settle what to set up.
Incorporate the user's focus into the first question and skip questions it already answers.

- Instruction target:
  - `{ label: "Project AGENTS.md (Recommended)", description: "Shared repo guidance committed with the project." }`
  - `{ label: "Personal AGENTS.local.md", description: "Private local guidance for this checkout." }`
  - `{ label: "Both project + personal", description: "Shared guidance plus private preferences." }`
- Optional niwa artifacts:
  - `{ label: "Skills + hooks (Recommended)", description: "Add reusable workflows and lifecycle automation when the repo justifies them." }`
  - `{ label: "Skills only", description: "Add $name-invocable workflows without hooks." }`
  - `{ label: "Hooks only", description: "Add lifecycle automation without skills." }`
  - `{ label: "Neither, just instructions", description: "Only write instruction files." }`

## Inspect and propose

Check the repository's structure, conventions, tests, existing agent instructions, skills, memory and hooks.
Verify commands against manifests, build files or CI rather than relying on the README alone.
Ask only about material gaps, such as private workflow preferences, expensive checks or whether project hooks should be committed.
Don't ask for permission to continue after each phase.

Before writing, summarize the proposed files and use `ask` for approval.
Use object options with `label` and `description`, appending ` (Recommended)` to exactly one label per question.
When a choice materially changes the files, show a compact preview.
If showing a preview, put it in `sample` for every option in that question; otherwise omit `sample` from all options.
An unanswered question is not approval.

## Write only the agreed files

Keep accurate project-specific guidance and adapt applicable rules from other agent files to niwa.
Use `# Repository Guidelines` for a new shared file unless the project has a better title.
Include exact development and verification commands, focused tests, ownership boundaries, enforced or unusual conventions, and setup, generation or release pitfalls.
Omit generic advice, speculative rules, file inventories and documentation dumps.

Keep private preferences, local paths and checkout-specific workflows in `AGENTS.local.md`, not shared guidance.
Add `AGENTS.local.md` to `.gitignore` when it should stay private.
If already tracked, flag it before adding private content; ignoring it won't untrack it.

Use skills for recurring workflows that plain instructions don't capture well.
Put repository workflows in the project skills directory and only reusable personal workflows in the user skills directory.
Give each `SKILL.md` concise frontmatter and describe when to use it, what to inspect and produce, and which checks matter.
Users invoke skills as `$name`; `/` names built-in commands.
Set `disable-model-invocation: true` for user-only invocation.

Use the listed project or user memory directory for portable durable knowledge at the corresponding scope.
Reserve `.niwa/memory/` for niwa-specific memories.

Add hooks only for useful, bounded automation the user can inspect.
Prefer the listed hooks file and scripts directory; niwa also loads project `.agents/hooks.json` and `.agents/hooks.el`.
Project hooks can run code with the user's permissions.
If you add them, tell the user to review and trust them with `M-x niwa-hooks-trust-project`.
Never claim trust or activation without evidence.

## Report

List files created or changed, key guidance, setup choices and why any skills or hooks were added.
Report commands verified, reasons for any unrun checks and anything the user should review manually.
