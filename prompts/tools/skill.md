Invoke a skill by its exact name, including any namespace.
Skills are optional unless requested.
Unknown, quoted, escaped or code mentions of `$SkillName` are literal.
Use instructions already prepared for this task rather than invoking the skill again.
Reading `skill://` or a listed source does not invoke it.
Dormant skills can be called by name; disabled skills and those marked [read to use] cannot be started here.
A [read to use] skill the user already prepared in this conversation can return its saved guidance without running again.

Preparation expands arguments and required dependencies and reports missing prerequisites or inapplicable settings.
Even inline preparation can run skill-authored shell or Elisp through normal permission checks.
An inline skill returns instructions; a fork runs in a separate agent and returns its report.
Live Eval delivers the skill result even when the expression returns something else.
