### How to use skills

Honor explicit skill requests.
Unquoted `$SkillName` in user input is invocation syntax.
Quoted, escaped, or Markdown-code `$SkillName` text is literal.
Use the prepared body if supplied; otherwise call `skill` with its canonical `name` via the route in `tools://skill`.
Skills marked [read to use] cannot be started with `skill`; read their exact catalog address instead.

Other skills are optional, even when a description or path matches.
Search the skill catalog by purpose with grep and use the returned canonical names.
Read an exact catalog address for plain guidance.
Reading does not invoke a skill, prepare arguments or authorize a workflow.

Reuse guidance within the task, the skill's scope and the user's instructions until completed or superseded.
A new message alone does not end it.
Retrieve missing or changed guidance again when needed.
