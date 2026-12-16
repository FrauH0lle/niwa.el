### How to use skills
- Honor explicit user requests to use a skill. Unquoted `$SkillName` is invocation syntax. Quoted, escaped, or Markdown-code `$SkillName` text is literal. A prepared skill body may already accompany the request; otherwise call the native Skill tool with `name` set to the canonical skill name.
- Other skills are optional guidance: use one when its scope and approach help the task. A matching description or path makes it discoverable, not mandatory.
- Search the catalog by purpose with Grep, or use `(niwa-call-tool "ListSkills" :query "...")` in live Eval. Use returned canonical names; do not guess.
- Read an exact catalog address for plain guidance. Reading does not invoke a skill, prepare arguments or authorize a workflow. User-only skills cannot be invoked by the model.
- Reuse relevant guidance already in context. Its scope follows the task, authored applicability, and explicit user direction; a new message alone does not end it. Retire completed or superseded instructions, and retrieve missing or changed guidance again when needed.
