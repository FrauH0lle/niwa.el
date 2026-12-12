List addressable agents retained by the current root session.

### When to use `ListAgents`

- Inspect the tree's activity or resolve a canonical path for another operation.
- Find another root session to message in this workspace.

### When NOT to use `ListAgents`

- Reading completed work; terminal responses arrive as RESULT deliveries.
- Repeatedly polling for a change; WaitAgent can suspend until activity arrives.

### How to use `ListAgents`

- By default, results are sorted by canonical path and contain `path`, `role`, and `activity`.
  `/root` is included. `path_prefix` optionally selects a canonical subtree.
- Activity is `starting`, `running`, `waiting`, `permission-blocked`,
  `interaction-blocked`, or `idle`. It describes retained state, not the quality
  or completeness of the agent's work.
- A non-root agent in an active turn also has `quiet_seconds`: time since its
  last tool call or streamed model output. A large value during `running` suggests
  a stall; during `waiting` or a blocked state it may be expected.
- An idle agent with `delayed_by: "editor lag"` has mail waiting while Emacs is
  lagging; it starts by itself when the lag eases, within five minutes.
- With `scope="workspace"`, each row in `sessions` has an `address`, a `title`,
  and a `state` (`idle`, `busy`, or `closed` on this host). Only workspace roots are returned,
  not their retained agents. Pass an address unchanged to SendMessage or, for a
  live background turn, InterruptAgent with a reason. Where known, `age_seconds`
  is time since the last checkpoint, `last_outcome` is the latest settled result,
  `last_origin` identifies the turn initiator, and `last_user_at` is Unix time
  of the last settled user turn. Missing metadata is unknown, not inactivity.
  Omit `path_prefix` in this scope. A `warning` means the roster is incomplete;
  do not infer that a missing session does not exist.

### Examples of good usage

<example>
ListAgents(path_prefix="/root/spec_review")
</example>

<example>
ListAgents(scope="workspace")
</example>

### Examples of bad usage

<example>
ListAgents(path_prefix="spec_review/../..")
<reasoning>
Use a canonical prefix such as `/root/spec_review`. Traversal and opaque IDs are
rejected.
</reasoning>
</example>
