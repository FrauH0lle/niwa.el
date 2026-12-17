# Run admitted work with deployment access

Status: accepted.

Remove session permission modes, per-invocation approvals, execution grants,
and child-process confinement. A confined child did not bound a session that
could also run live Lisp. Maintaining separate tool paths and escalation rules
added interruptions without establishing a session-wide isolation boundary.

Room links and Inbox routing decide what input is admitted; Niwa rechecks them
before dispatch. Once admitted, a turn has the session's tool access regardless
of sender. The deployment (account, container, or VM) bounds files,
credentials, and network access. Exact Outbox approval controls what is posted
under reviewed delivery; internal results do not authorize a post.
An approved status alone cannot prove which reply was reviewed after a
restart. Bind approval to the send, connection, thread, source event and
text. Require fresh review if that proof is absent or mismatched before
delivery. Never infer that an interrupted send is safe to repeat. A comment
approval cannot authorize a draft pull request, even through the same tool.

Keep Plan, Note Apply, Rewind, and opt-in `PreToolUse` review as workflow
controls, not isolation. apply-patch and `schedule` no longer prompt for per-call
approval. Rewind offers snapshot differences as review
candidates, not as a guarantee that every effect can be undone.
