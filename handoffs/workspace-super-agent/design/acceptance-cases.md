# Niwa super agent · Acceptance cases

> **Design snapshot, not current behavior.** Exported 2026-12-06 from the
> shared document "Niwa super agent · Acceptance cases" (source ID `22cebc08b3a65a88b217f451f39ba3828dfd19076ec749746cf3417d428de0b4`), revision 8, 15 top-level
> blocks. The body below is the complete document converted with Niwa's own
> serializer (`shared-editing/document.mjs` `markdown.serialize`); it was
> not edited or summarized. The shared document remains the editable source.
> See [inventory.md](inventory.md) for the inventory and portability notes.

---

Acceptance criteria collected from the design discussion. These are observable outcomes to demonstrate, not claims that the feature ships. Use the same session and authority rules with gptel and ACP. The companion document, “Build sequence and terms”, maps each delivery step to these cases.

## What the owner can do

**A1 · Start from a phone, steer directly, return to the overview.** From the hosted owner lobby ask workspace chat to investigate #42 and report when a decision is needed. Close the browser. Work continues on the server. Reopen the same task session in Emacs or browser to steer it; an issue follow-up still reaches it directly. Workspace chat receives the requested report once, not every intermediate message. A guest lobby link or guessed ID does not open workspace chat. Separately test explicit direct sharing: a view holder sees earlier discussion and future reports but cannot steer or launch; with the owner idle, a full-control holder starts an approved worker without an extra card for the default Ask mode. An explicit Ask or deny rule still applies. The holder cannot widen the menu or open that worker merely by following the task link. Disconnect before a queued collaborator request runs: it must not become an owner request. Revoke before dispatch and verify it does not launch. Ordinary session sharing still works.

**A2 · Paul emails: notify me and draft a reply.** A matching email reaches the intended session with its sender and thread intact. The owner gets a notice and can read the draft. Paul receives nothing unless a distinct authorized send occurs. A nonmatching sender cannot activate Paul’s rule.

**A3 · Follow an issue without granting new authority.** An allowed @mention binds an issue to one responsible session. “Fix this” includes the referenced comment or an authorized way to read it. “Still failing?” later reaches the same session without a new mention or router-model call. CI and quoted comments supply context, not permission to merge, push or reply elsewhere. A helper observing the thread may mail its findings to the responsible session; only the latter may stage a thread reply, and silence is valid.

**A4 · Open a PR from a private composer.** Under owner-granted tool authority the PR is created and its link appears in that session. The transcript is not posted or subscribed to public reviews. “Tell me when it merges” produces one owner notice, not a mirrored conversation. Following reviews in a project-scoped session is a separate choice.

**A5 · A delegates one milestone to independent session B.** B tests the specified revision and returns the SHA actually tested, the result, and where any fixes are available, or reports blocked, failed or interrupted. A remains usable meanwhile. A receives the addressed report; no public post, push, polling timer or automatic second round follows. A new commit alone is not a new assignment.

## What must not break or be silently repeated

**A6 · Preserve ordinary chat and audience boundaries.** Slice 1: Saved chat, streaming, steering and queued follow-ups work as before; draft, point and viewport stay put. Niwa sends a worker the assignment and deliberately shared context, not a copy of workspace chat. The worker’s existing tools may let it read saved workspace history. Anything it can read may influence its answers. Separately test that the synthetic owner marker is not automatically included in the worker’s engine input and that existing workspace reads can recover it. The latter is an accepted limitation, not an isolation test. Delegation grants no new reads, credentials or permission to post. Later external slices: keep the composer stable during bursts of issue events. Guidance in the labeled issue composer may inform a later reply but is not itself a post. Verify the allowed memory index, file/tool reads and credentials for the external task. Even with the correct destination, a public reply could paraphrase readable workspace material.

Slice-1 direct sharing: A general guest lobby link or guessed ID grants no access to workspace chat. The owner can separately give out a direct view link (earlier discussion and future reports; no steering or launch) or a direct full-control link (also contribute and launch workers from the approved menu). Warn at sharing that anyone who holds or receives a forwarded link gets that access. A full-control holder acts as a collaborator, not as the owner: no workspace policy changes, permission widening, or worker access by following its report link. Through the actual collaboration boundary, queue a revision-test request with a full link and disconnect; it must retain collaborator authority. Verify view-only denial, revocation and unchanged ordinary session sharing.

**A7 · Restart on the receive boundary.** Kill the host after saving an event but before acknowledging its source. On restart, find the same binding, deduplicate replay and wake unhandled work. Repeat after uptake: the same source ID must not start a second effectful turn. If engine acceptance is uncertain, expose interruption rather than inventing a read receipt. A follow-up arriving mid-turn stays available at the next supported boundary.

**A8 · Restart on the send boundary.** With a recording adapter, distinguish no-send, exact approved delivery, wrong destination, cancellation, revoked permission and a permanently gone target. Let the receiver accept the post but lose the acknowledgement. On restart, reconcile the original record or show “delivery unknown”; do not regenerate or blindly resend. Repeat across host takeover; two clients must not both treat themselves as authorized senders.

**A9 · Keep a return address through compaction or an attempted /clear.** While B works, compact workspace chat successfully. Try /clear while the outcome is outstanding, and again while the report still awaits durable receipt: keep history, show the outstanding task and its link, and do not interrupt B. The requested report reaches the correct session once. After receipt, /clear starts an ordinary new chapter without changing the workspace address.

**A10 · Be explicit about host availability.** A disconnected browser does not stop hosted execution. A sleeping laptop is not an always-on server; a replayable source must be able to catch up without duplicate work. A TRAMP follower must not acquire write authority just by opening the session. Blocked work, waits for approval and unknown sends remain visible to the owner.

**Evidence so far:** Offline fixtures exercised a single-host crash before input consumption, separate issue histories on both engines, and staging one exact sentence on gptel. They did not prove real channel delivery, post-consumption recovery, crash during send, cross-root mail or two-host takeover. Use synthetic markers, then one narrow real integration; do not mark the cases passed on fixture evidence alone.
