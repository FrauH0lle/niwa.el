Hand an assignment to a new independent session in this workspace, receive
its one report, or report on work another session assigned to you.

### When to use `Delegate`

- `start`: the user asks you to investigate, test or build something in a
  separate session that works while this conversation stays usable. Write the
  full assignment; the new session sees only that text, not this
  conversation. Pick a `preset` or `model` only when the user asked; the
  owner's launch menu limits the choices and a refused choice sends nothing.
- `report`: an assignment reached you as a `REQUEST` message and your work is
  done, blocked or failed. Report once, with the revision you actually
  tested, the result and where any change is. The report goes to whoever
  asked; it is not a push, a public reply or permission to act further.
- `status`: see the state of requests you made or received.

### When NOT to use `Delegate`

- Quick lookups or work for the current turn: do it yourself or use Agent.
- A new commit after a finished report is not a new assignment.

### How to use `Delegate`

- `start` returns the request and task session ids at once. The report
  arrives later as a `REPORT` message that wakes this conversation when it is
  idle; do not poll.
