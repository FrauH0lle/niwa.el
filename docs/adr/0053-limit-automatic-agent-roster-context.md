# Limit automatic agent roster context

Status: accepted (revisable)

The first WAIT exposes only the caller's active direct children as compact
path, role and state references: `starting`, `running`, `waiting`,
`permission-blocked` or `interaction-blocked`, plus idle children with unread
waking mail or a RESULT their parent has not read. Remaining direct children
collapse into one count line pointing at `sessions://current/agents/`. Later
WAIT boundaries in that turn send only rows whose state changed, and the count
line when it changed, rather than repeating the roster; compaction restores
the filtered whole. It does not inject the complete retained agent tree.
Agents use `sessions://current/agents/` for tree-wide discovery and learn other
canonical paths from addressed messages and task context, keeping prompt growth
bounded as session-scoped agents accumulate. Idle agents stay messageable and
inspectable; nothing is retired.

## Decision history

- **Active children only, 2026-12-19:** the roster listed every direct child
  ever started without its state, so one session carried 122 rows (about 113
  idle) that were resent each turn and after compaction. Only active rows and
  idle children needing attention are listed, each with its state, and the rest
  become a count. A state change or count change is delivered compactly; an
  agent going quietly idle resends the count line, not the list, and one with
  an unread result or waking mail sends its changed row.
