# Workspace super-agent: resume on another machine

Start on **`workspace-super-agent/integration`**. Its four integrated implementation slices end at `aaf6163c`; this handoff adds documentation. `always-on/integration` at `51396511` is a separate, older design and implementation line, useful for selective comparison. It is not the base of this branch: do not merge the two wholesale. `master` at `6adeb715` does not contain the four slices.

## First hour on the new machine

For the design rather than setup, open the [current design inventory](design/inventory.md), the [zoomable whiteboard](design/five-primitives-whiteboard-rev20.svg), or the [older always-on design guide](always-on/README.md).

```sh
git clone --branch workspace-super-agent/integration git@github.com:FrauH0lle/niwa.el.git
cd niwa.el
git log -1 --oneline
git merge-base --is-ancestor aaf6163c HEAD
git worktree add --detach ../niwa-always-on origin/always-on/integration
```

The second checkout is optional and for comparison. Install the development dependencies in the primary checkout (`eask install-deps --dev`), then run `python3 scripts/bootstrap-worktree.py`. Follow the [development guide](../../docs/development.md) for Emacs, Eask, test dependencies and linked worktrees. Load Niwa from **this** checkout in a fresh Emacs; `M-x locate-library RET niwa` should point to it, not to an older installed copy. Start the first smoke test in a disposable workspace and use synthetic data.

**Git moves source, not a running workspace.** These branches do not transport your live Emacs, unsaved drafts, ignored session state, provider accounts, `auth-source`, model subscriptions, SSH agent, device links, local dependencies or demo daemons. Set up needed credentials separately through a secure channel. Don't copy active leases, writer claims or bearer links into Git. For ongoing work, decide which host remains authoritative: the laptop can follow the existing host, or you can start a fresh disposable workspace. A copied store is not a supported cross-machine sender takeover.

## What was verified

| Area | Local evidence on the integration line | Important limit |
| --- | --- | --- |
| Workspace chat and tasks | Delegate, steer the original root, and receive one report only in the asking chat. Ordinary composer, saved sessions, streaming and private approvals remain distinct. | No automatic transcript copying; existing workspace reads can still expose saved context. |
| Recording and provider adapters | Real adapter paths against a recording receiver and loopback GitHub: pinned issue follow-up, exact reply review, rejection/revocation and merge notice. The `aaf6163c` trial also covered the now-removed test Maildir adapter. | No live provider delivery or live task credential audit. GitHub starts and polls on command. |
| Hosted workflow | Phone-size Chromium through a local relay: owner closes browser; unmentioned issue comment reaches the same worker once; reconnect shows the responses. Owner can settle worker cards; revoking a collaborator's link does not promote its queued turn. | Not physical Safari, public hosting, or a live model-generated launch in the revoke check. |
| Restart and delivery ownership | Actual process kill and restart with a replayable source; read-only TRAMP follower over loopback SSH; two Emacs processes and a receiver counting attempts. Paused old writer blocks the contender. An uncertain attempted send is not blindly repeated. | One active ingress host. Writer takeover supported for one Linux kernel, PID namespace, user and local store; different machines or ambiguous identity hold delivery. |

Final product gate on `aaf6163c`: full suite and full fresh-file lane each accounted for **15,516 results, zero unexpected and 218 skipped**. Strict compilation covered 315 files. These are local results, not a green remote CI claim. The five design responsibilities are Inbox, Timers, Memory, Permissions and Outbox; the build reused the existing timer/memory paths rather than creating another scheduler or memory store.

For a quick repeat using tracked fixtures, run from the bootstrapped checkout:

```sh
python3 test/run_tests.py --fresh-files \
  test/test-niwa-github-adapter.el \
  test/test-niwa-workspace-permissions.el test/test-niwa-workspace-writer.el \
  test/test-niwa-hosted-catchup.el
```

The optional SSH follower case is in `test/test-niwa-hosted-catchup-ssh.el` and needs an explicitly configured disposable SSH fixture; it is not evidence of physical-device coverage. Machine-local walkthrough scratch scripts and past execution logs are not prerequisites for the tracked tests.

## Manual acceptance still to do

1. **Real phone, disposable host.** Use a test workspace and separate owner, full-control and view-only links. On iPhone Safari open an issue task from the owner lobby, background/lock the phone, then reopen. Confirm the same task and one follow-up/report, retained composer draft, and no card details or settlement signals in guest contexts. Try a revoked queued collaborator launch. Record phone/OS, host uptime, link tier and what actually happened; never record the links. A disconnected browser is not a stopped host.
2. **Live GitHub, only with new destination approval.** Select one disposable repository and issue, allowed authors, and a least-privilege credential. First inspect the actual task preset's readable memory/history and alternative posting credentials without printing secrets. Start with reviewed replies: decline one (no POST), approve one (exact body on the pinned issue), revoke before the next delivery (no POST). Check one later unmentioned comment reaches the same worker. Test a standing grant only if explicitly wanted. PR creation needs separate tool authority; a requested merge notice should be emitted once, not mirror reviews. See [provider setup and disclosure](../../docs/workspace-providers.md).
3. **Second machine as follower, not sender.** Over SSH/TRAMP inspect a committed session on the authoritative host; verify a new publication appears and the follower cannot publish or acquire delivery authority. If validating takeover, use two disposable Emacs processes on the **same supported Linux host** and count calls at the receiver. A real network partition, laptop sleep, or another kernel is not an entitlement to resend. Record any hold or unknown outcome; do not clear a live claim to make a test pass.

For new code, use the affected check before commit; before landing rerun `eask run script check` and `eask run script test -- --fresh-files`. See also [collaboration](../../docs/collaboration.md), [sessions](../../docs/sessions.md), and the [design snapshots](design/).

## Current session discovery

On current Niwa, read `sessions://` for visible workspace roots and use the
returned mail target with `send-message`. Read `sessions://current/agents/`
for the caller's agent tree. Neither listing grants access to private
transcripts. See the [roster decision](../../docs/adr/0038-list-the-addressable-agent-roster.md).

## Likely next work — proposals, not shipped behavior

These proposals describe the integration line above, not current tool calls.

**Address other sessions in the same workspace.** Example: let an already-running Implementation session ask an already-running Tests session to verify a commit and report back. Extend discovery (e.g. `ListAgents(scope: "workspace")`) with stable session-root addresses; keep the existing agent-tree listing as the default. Reuse addressed mailbox delivery and replies, not a new messaging service. A revocable permission to message a particular session should include its reply, but not permission to read its transcript, impersonate its owner, or borrow its tools. Start with roots, not every retained child. First proof: one allowed exchange between ordinary roots with a busy recipient; an unrelated or revoked sender cannot dispatch the same request.

**Opt-in automatic ingress.** Example: “Watch this issue while I am away.” The adapters can route work today, but registration is not a subscription. Consider an owner-approved polling interval on a connection while the host is running. An ordinary timer can check for new events; an empty poll should not spend a model turn. Admitted events use the existing bindings, receipts and Outbox grants; a timer grants no posting authority. Webhooks or mail-arrival notifications could feed the same path later. First proof: three empty polls wake no task, one real event wakes the bound task once, and disabling the connection stops intake. A stopped host can catch up only from replayable input or a separate receiver.
