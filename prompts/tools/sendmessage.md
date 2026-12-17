Send a message to a retained agent, starting its turn if idle, or to another root session in this workspace.

### When to use `send-message`

- Share a relevant finding with your parent, a sibling, or another retained agent.
- Continue an existing agent's work or revise its assignment.

### When NOT to use `send-message`

- Duplicating a final verdict; the terminal response is delivered as RESULT.

### How to use `send-message`

- Root sessions can message another root in this workspace by passing its
  `session:ID` mail target from `sessions://`. The recipient sees the
  sender's root address in the mail and can reply to it with send-message.
  Omit `working_directory` for session targets.
- Session mail is queued for the recipient's next model boundary. It can wake
  an idle root or reopen a closed root in the background. It does not give you
  access to the recipient's transcript or tools, or change either root's
  permissions or Plan mode.
- After a crash, the recipient may see a message twice if its first delivery
  reached the model before the transcript checkpoint. A closed session that
  needs storage consent, lease takeover, or target recovery must be resumed
  manually; a background send does not prompt.

- Omit `target` to message your immediate parent. Root has no parent and must
  supply a target. Explicit targets accept a canonical path, including `/root`,
  or a relative descendant path. Read `sessions://current/agents/` for paths
  and activity. Success confirms delivery or queueing, including a wait for
  an active-turn slot or for editor lag to ease.
- An active recipient reads mail before its next model sample in FIFO order.
  Delivery does not interrupt an in-flight response, tool call, or prompt.
  An idle recipient starts a turn; mail to `/root` uses the Background event
  scheduler. Self-mail does not start a turn.
- The eventual terminal RESULT still goes to the recipient's original spawn
  parent. Do not send a duplicate final message.
- `working_directory` moves a retained agent's later turns to another existing
  directory, validated as for `agent-start`. Use it when the agent's directory was
  removed or its next task lives in another worktree; its conversation is kept.

### Examples of good usage

<example>
send-message(message="Interim finding: the codec writes the lease twice; checking the second caller.")
</example>

<example>
send-message(target="/root/worker_1", message="Check whether the revised codec resolves your two findings.")
</example>
