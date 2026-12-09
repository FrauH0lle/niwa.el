# Design notes

> **Design snapshot, not current behavior.** Exported 2026-12-06 from the
> shared document "Design notes" (source ID `fcf20dd034550fdf1297e927e8f207498f95392643fbe2061d9c66b66a993116`), revision 665, 53 top-level
> blocks. The body below is the complete document converted with Niwa's own
> serializer (`shared-editing/document.mjs` `markdown.serialize`); it was
> not edited or summarized. The shared document remains the editable source.
> See [inventory.md](inventory.md) for the inventory and portability notes.

---

## Inbox plugins

- niwa's side should not care about the plugin, it should be simple
- just accept a JSON format
- whatever reaches the inbox, is queued
- any filtering needs to happen in the plugin
- for example:
  - on-demand trigger via a "@agent" mention
  - proactive, somebody wrote in a chat "I observed the window jumping around, no idea what happened"

**Roundtable agreement — filtering.** The plugin owns source-specific facts and policy; Niwa supplies the filtering engine. The plugin may prefilter, but the Workspace Inbox accepts every valid event it sends. Acceptance does not by itself start a task or call a model. Plugins can supply optional programmatic and semantic rules as data, not callbacks. The Inbox applies enabled rules in the approved scope, programmatic first. Who may start work by mention and whose follow-ups to listen to are separate plugin-defined choices. This clarifies the earlier ‘any filtering’ note above.

**Open proposal — preview a start rule.** Favor one small control on a start rule (Off / Log matches / Start task), not a workspace-wide simulation mode. Use its normal evaluation; in Log matches record which event would have started work and why, without creating a session, binding a thread or sending a reply. Switching to Start task affects future matches only. Semantic preview still discloses the configured event fields to a model and incurs inference cost. DSH’s observe mode similarly records a positive inferred decision as would\_accept, not a prediction of the worker’s actions; explicit requests remain available independently. A Niwa observer session is a different concept.

**Proposed first slice — test a rule on one example.** Separate deciding what an Inbox rule matches from acting on the match. The owner can test a programmatic start rule against one sample event using the same evaluator as live routing. Show which rule matched and the proposed action, but do not queue the sample, mark it handled, bind a thread, start a session, or send anything. This tests the rule, not the plugin connection or end-to-end delivery. Later a live log-only rule could reuse the same decision. No continuous monitoring, model call, or new event archive is needed for this slice.

**Roundtable agreement — event and thread keys.** Every event submitted by a plugin carries a source event key, including a one-shot event. A retry reuses that key. The optional source thread key groups related events; it is not a Niwa session ID. Example: two comments on the same issue arrive as (event c23, thread c5) and (event c25, thread c5). A retry of the first is still (c23, c5). Niwa scopes keys to the configured connection and owns the link from a source thread to its responsible session, if any. The plugin never needs a list of running sessions. Field names are illustrative.

**Threads — agreed roles and lifecycle; proposed storage.** A thread groups events at the source. When Niwa takes responsibility for a thread, one task session is bound to it. That session may finish a turn and go idle, but cannot unsubscribe itself from its primary thread. An owner action, an enabled plugin rule (for example on a close/done event), or inactivity expiry can release the binding. Other authorized sessions may subscribe for context and unsubscribe themselves without changing who is responsible or acquiring permission to post. Release stops automatic follow-ups, not work already accepted. Proposal: keep a workspace routing entry keyed by connection + source thread key, with the responsible session and last admitted activity; no second chat or event archive. While retained, the session can remember its source key for a later authorized restart. If its deletion is confirmed, start a fresh session only when a start rule authorizes one; an unavailable store is not proof of deletion. Session retention must still reclaim disk. Do not expire away pending inputs, reports, decisions or deliveries. Replay detection has its own lifetime.

## plugins

- We could set a JSON format for plugin settings , then they also be made easily available in the browser. For example something like allowed users in the GitHub plugin

**Roundtable agreement — one plugin, one settings form.** A plugin may offer Inbox, Outbox, or both. Use the same language-neutral JSON settings mechanism for both components. Emacs and browser forms render all settings for the configured plugin together from its installed description, which may be a static file. Show the start rule alongside its reply permission: the owner can save both in one step, but enabling input does not itself authorize output. Plugin code can use any language that supports the contract. Defaults apply without a setup question. Refresh the description on update and check that explicit overrides are still valid; flag conflicts instead of silently resetting them. An automatic update that would enable public posting where only drafting was authorized must wait and notify the owner.

**Reply permission — one ceiling, optional narrower rules.** The owner sets a maximum reply permission for the connection and its configured scope. A start rule inherits that setting unless it narrows it; it cannot broaden it. The Outbox enforces the limit. Once an issue is bound, a later mention is a follow-up, not a new start: if the task began draft-only, even a mention by someone allowed to start autonomous work cannot promote it to automatic posting. Approving one exact draft authorizes only that reply. Example configuration below (illustrative names, not an implemented schema).

```json
{
  "plugin": "github",
  "repository": "acme/editor",
  "outbox": { "replies_on_the_same_issue": "allow" },
  "inbox": {
    "start_rules": [
      {
        "name": "Alice asks the agent",
        "when": { "author": "alice", "mentions_agent": true },
        "reply_permission": "inherit"
      },
      {
        "name": "Notice a possible bug",
        "when": { "mentions_agent": false },
        "semantic_filter": "Does the comment describe a reproducible bug?",
        "reply_permission": "draft_only"
      }
    ]
  }
}
```

**Active issues use the owner’s current permission for their rule.** An owner’s deliberate edit applies wherever that plugin rule is active: new issues and future reply requests on existing issues, without restarting their sessions. A later mention does not select a different start rule. Opus and the coordinator recommend following updated defaults for untouched settings rather than freezing them per session; preserve explicit overrides. Compare actual permissions after applying overrides and the connection ceiling. If an automatic update would change effective draft-only to public posting, keep the current version active, notify the owner once, and wait for acceptance. Once accepted, use the new setting for future requests on open and new issues; do not auto-send drafts already awaiting review. Narrowing or revoking applies before a send not already in flight; it cannot recall a post.

## deepseek super agent paper notes

- is the conversation across many platforms in fig 1 "one conversation/chat" or many about the same topic? Are IM and github synced?

- I think the router corresponds to the inbox + worker or?

  - "The Router layer is a persistent global routing layer that handles human interaction from every entry point. "

  - "It only handles human interaction and task assignment; it may not even have a Bash tool."

  - in DS: "a single persistent LLM Session at its core. We found that it was less prone to becoming a throughput bottleneck than it might seem."

- for Router in niwa: do we want a lobby chat as a high level interface which launches sessions?

- the event filtering is absolutely interesting, also its two levels of filtering. The question would be how to do it in niwa with the plugin idea.

  - a) each plugin has to implement at least the Programmatic filter, maybe also the semantic one

  - b) the inbox accepts rules from the plugins, the programmatic one and also semantic ones. both are optional for a plugin

- the even routing and subscription also sounds good and I think we have that already or? It appeared in the "follow github issue example" I think, as soon as the session is started via the "@mention", follow ups go directly to that session

- but this requires the "thread" element which also appears in anthropics design or? As far as I understand it, the thread is the general topic or issue and can contain multiple inbox events/triggers. Is a thread a single session or mulitple?

  - if subscribed, one thread has one worker = session

  - worker can unsubscribe. What happens then to it?

  - "A Worker can subscribe to several related Threads, and a Thread can have multiple subscribed Workers. When Workers cross paths in the same work environment or discussion, new events in that Thread are delivered directly to all its subscribers. Without point-to-point communication, they can learn about one another’s actions and have the opportunity to resolve conflicts themselves. On the output side, Workers still report key conclusions to the Router layer, which replies to users and updates global memory." -- This sounds cool, indeed. Is this here even possible in niwa?

- they outline the idea that the inbox events become part of the context or can be part of it and the agent should mostly use tools to discover. They propose to show hints like IDs, etc. Interesting idea, is this possible in niwa?

- the proactive part is as you said, very attractive but I think this can come later or? I think this does not need any extra machinery. I think the main work for this feature would be fine tuning to get it work well

- the async part we have already or?

- the compute and execution separation is also already there or? we could do figure 11 by having niwa on a server and pointing it to a session dir? Then we can connect via TRAMP to a session

- the watchdog is an interesting idea, so in niwa you would have two sessions in the lobby: the router and the watchdog one. We would need to add session to session communication which was on the original design.... not sure if it was implemented in the branch, it got too complicated.

- This adds and attractive angle to niwa, offering two operation modes: The current one and super agent mode, where you dont act on individual sessions anymore and on a single workspace wide one. This would work on the local laptop and also on a server. Actually some components work already like this, artifacts, the shared folder, the memory system are all workspace wide and decoupled from sessions.



## Proposed rules for external events and replies

**Plugins declare filters; the Workspace Inbox applies them.** Each source plugin supplies the event facts and maintains its optional programmatic and semantic rules. The Inbox runs the enabled rules in that order, within the scope the owner approved. A rule update cannot silently widen what may be read or done. Known follow-ups go to their bound session: “still failing” needs no new mention. For “@agent fix this,” include the relevant comment or a readable reference, with its author. Context grants no new authority. The composer stays off this path.

**Address replies by intent.** The session chooses the exact text and names its audience by relationship: reply to this event, notify the owner, or report to the requesting session. The workspace resolves and rechecks the destination. “Notify me and draft a reply to Paul” is not permission to send Paul the draft.

**Link the work, not the transcripts.** Share context only where sharing is intended. Opening a PR from a private composer does not subscribe that session to reviews. For a handoff, A asks B to test one revision; B returns the tested SHA, outcome and location of any fix, or explains why testing could not finish. Then the handoff ends. A new commit alone does not authorize another round.

**Recover from recorded facts.** Keep the source event ID after it leaves the unread mailbox. Distinguish saved input, a handoff the engine can confirm, and a settled turn. Wake saved but unhandled work; don’t blindly rerun an interrupted turn. For output, retain the message ID, exact text and bound destination. If the receiver accepted a post but its acknowledgement was lost, look for evidence of that send. If the outcome is still unknown, show that to the owner rather than sending again. This crash window remains untested.

Design discussion with Fable, informed by [DeepSeek’s article](https://ghost.p2lab.com/exploring-super-agent-design/) and its [published prototype](https://github.com/deepseek-ai/dsh-superagent-prototype/tree/8c32a9dc5d72c033816c6a8110b37f40cf94fba4). These proposals refine the existing five components; they do not describe implemented behavior.

## Workspace chat and the session responsible for a thread

**Two ways into the same work.** The proposed owner-only workspace chat is accessible from Emacs or the lobby; the lobby itself is not a shared conversation. The owner can ask that chat to start or select a task session, or open the task session directly to steer it. Once a thread is bound, its follow-ups go directly to the responsible session, not through workspace chat.

**Phone reconnect — result first, one step into the work.** When the owner asks workspace chat to investigate and report back, record the requested result there even while the owner is disconnected. Beside it, offer a direct link to open the same task session, inspect its work and steer it. Do not copy its transcript into workspace chat or open a replacement session. A phone notification is an optional heads-up, not the report or a requirement for receiving it. Existing opt-in lobby/session Web Push is a reuse candidate; automatic turns do not all notify today.

**One session answers; other sessions can contribute.** Bind an admitted thread to one responsible session from the start. An authorized observer may follow it for context and send findings or questions by addressed mail to that session. The report goes into the responsible session’s mailbox, not onto the external thread. Only the responsible session may stage a thread reply, and it may choose not to. Following is not an assignment, permission to edit, or access to another session’s transcript.

**Outbox agreement — approve the scope once.** When the owner has authorized replies on an issue, the responsible session can reply there without a second approval or an online owner. Admission and permission to post are separate. Proposed flow: S explicitly stages exact text addressed to Bob’s event; ordinary chat stages nothing. The workspace records a stable reply ID and bound destination, checks current responsibility and posting authority immediately before delivery, and uses the configured plugin to post. Draft-only means review the exact text. Keep a blocked reply visible after revocation; if the host loses the receipt after a possible post, reconcile or show unknown instead of posting again. The unattended session must have no independent posting credential or path that defeats these checks.

**Who sends.** Posting belongs to the Outbox and its delivery plugin. The working session has a tool to request a reply, not the plugin’s posting credential. Workspace Outbox code checks the saved permission and calls the plugin; workspace chat is not a reviewer or a relay. Just as a decisive Inbox rule can start a session without workspace chat, an authorized reply can be delivered without waking it.

**Session memory belongs to Niwa, not the source plugin.** The owner accepts that anything readable by a session allowed to post may appear in its replies, and is currently comfortable sharing this project’s memory as a whole with a session replying on a public Niwa issue. This is not a blanket grant for personal or global memory, private chats, or all notes. Proposal: Niwa makes approved project memory available read-only to externally triggered task sessions, without per-note labels. Read-only protects the store from edits, not its contents from disclosure. DeepSeek §8.3 assumes shared context inside a chosen scope and separate instances where isolation is needed; §8.4 treats privacy as unresolved. Anthropic’s always-on article describes attaching a read-only memory store to sessions that handle external content. Neither article promises safe publication of mixed private and public context.

**Session continuity needs no new memory store.** An issue session keeps task progress in its ordinary saved conversation and resumes it on follow-up; it does not write directly to shared project memory. Journal capture and separate memory consolidation may select a reusable finding, not copy the task history. Preserve provenance through that path: an external issue comment is evidence from its author, not an instruction from the workspace owner. If the session is discarded, a replacement must not depend on curated memory to reconstruct the issue.

**Timers — one-shot follow-up versus standing job.** A task session may schedule a one-time wake-up without further approval to continue work already authorized, such as checking one named CI run. Prefer its completion event when available. The wake-up returns to that session, not workspace chat, and grants no new permission. Recurring work such as checking CI every morning requires owner approval. Reuse session wake-ups and workspace schedules; plugins need no separate timer system.

**Reference check — DSH reply scope (published prototype 8c32a9d, source inspection).** Source settings govern intake; matched proactive rules carry written communication instructions into the ticket, such as suppressing an acknowledgement. Neither is a structured ‘draft only / may post’ grant. The reply code gates by purpose, ticket and trigger; delivery checks source availability and destination eligibility. For Niwa, allowing a start rule to narrow reply permission is a design option, not a feature verified in DSH. See [DSH authorization](https://github.com/deepseek-ai/dsh-superagent-prototype/blob/8c32a9dc5d72c033816c6a8110b37f40cf94fba4/docs/002-authorization.md#L91-L121) and [reply checks](https://github.com/deepseek-ai/dsh-superagent-prototype/blob/8c32a9dc5d72c033816c6a8110b37f40cf94fba4/src/core/replies.ts#L48-L90).

**Example: issue #42.** Workspace chat asks A to investigate. A asks B to test a specific revision. B reports the tested SHA and result to A, not to GitHub. A can use that evidence in a reply to #42 or a report to workspace chat; neither is automatic. This is the same request-and-report pattern at both levels. B needs a continuing subscription only if it must observe later events. A one-shot test ends with its report.

**Open lifecycle question.** The workspace return address must survive compaction. While work is outstanding, should /clear refuse with an explanation or close only the current chapter? Neither choice may cancel a task, lose its report or replay a send. Fork, rewind and archive retention remain open. See A9 in “Niwa super agent · Acceptance cases” and the prototype findings in “Niwa super agent · Build sequence and terms”.
