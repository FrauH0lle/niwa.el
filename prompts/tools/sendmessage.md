Send mail without interrupting an in-flight response, tool call or prompt.
Success means started or queued, not read or finished.
Active recipients read queued mail in order before the next model response.

Use a canonical path including `/root`, or a relative descendant path; see `sessions://current/agents/` for paths and activity.
Mail can wake an idle recipient, subject to turn capacity and editor lag, or continue an agent turn waiting on its commands or agents; self-mail never wakes you.
Plan mail cannot steer a running non-Plan agent, and an agent turn it starts inherits Plan limits.
The agent's final `RESULT` automatically goes to its original spawn parent, not necessarily the sender.

Only roots can message another `session:ID` in this workspace.
The recipient can reply to the sender's address; neither session gains transcript access, tools or permissions.
Mail can reopen a closed session in the background, but storage consent, lease takeover or target recovery require manual resumption.
After a crash, mail read before the transcript checkpoint may arrive again.
