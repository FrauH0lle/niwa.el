# Agent roles are optional overlays

Status: accepted

The `agent-start` tool takes an optional `role`. Omitting the role creates a default child that inherits the delegating agent's effective instructions, tools, model policy, and delegation capability while sharing the root session's dynamic permission policy; a named role applies its own specialization as a configuration overlay. Roles therefore guide or specialize agents without creating distinct runtime classes, allowing homogeneous recursive swarms without a duplicated built-in worker runtime.

The provider schema accepts optional strings for role and model. The retained
Agent Choices observation and `tools://agent-start` share the caller's current launch
preview. Launch checks named roles against that roster, including when empty.
Changed choices never reconfigure retained children.

## Decision history

A required `subagent_type` selector was replaced with optional role selection.
Default inheritance supports homogeneous recursive delegation without a separate
worker runtime; named roles supply their own specialization.

Buffer-specific role enums and model descriptions changed the provider schema
with each roster or tier change. Separate role deltas also depended on earlier
observations surviving compaction. One replaceable observation now carries
both choices and can be delivered again without that history.
