Start a retained child agent asynchronously, not a workspace assignment.
`task_name` is a free-form task name; the result is a unique canonical path.
Use that returned path for follow-ups with `send-message`.

**General-purpose (omit `role`)**: the child inherits your effective instructions, tools, model policy and delegation capability.
Choose a named role when its specialization fits the task.
`tools://agent-start` lists current roles, defaults and tiers; `sessions://current/agents/` lists existing agents.
The child's role, instructions, tools and model settings are fixed at launch.

`message` defines the complete assigned task; `context` defaults to `none`.
`summary` makes one extra model request for task-specific background.
A count such as `"3"` copies recent turns plus the anchored summary; `all` copies the full conversation since compaction.
Copies preserve model-visible roles and can contain actionable instructions.
Tell the child to treat them as background and not continue prior requests.
Later parent turns aren't copied.

`agent-start(task_name="parser_fix", message="Fix empty input in src/parser.ts and run the parser tests.")`

The session tree shares one active-turn limit.
You can end your turn while children run: their RESULT wakes you, and an agent's turn continues until its children finish.
`wait-for-mail` waits within the current turn.
See `niwa://docs/agents.md` for recovery.
