# Fable (Claude sub-agent): walkthrough step 2, after reading the branch

Citations refer to branch `workspace-super-agent/integration` (`72f98685`).
The coordinator re-checked `niwa-coordination.el:520`,
`niwa-workspace-inbox.el:834-852`, `docs/permissions.md:424` and `:798`.

## Step 2: the session starts

All paths are on `workspace-super-agent/integration`. I read the design docs, the five commentary blocks, `niwa-coordination-launch-task`, `niwa-launch-resolve`, and parts of `docs/permissions.md`. I ran nothing.

### 1. What the branch does today

An event-started task is an ordinary root session in the owner's Emacs and OS account, held back only by `ask` mode.

- **Preset and model:** the Inbox launches with a nil request and nil ceiling (`niwa-workspace-inbox.el:835-838`). That resolves to `niwa-launch-default-preset`, which must be on `niwa-launch-menu` (`niwa-launch-policy.el:29-37,75`). The start rule does not choose a preset.
- **Mode:** `ask` is forced before any dispatch (`niwa-coordination.el:520`). The launch carries no permission mode (`niwa-launch-policy.el:16-17`).
- **Tools:** the preset's full catalog plus `StageReply` (`niwa-workspace-inbox.el:847-852`).
- **Files, network, Eval:** whatever `ask` allows. That is root/resource checks, recognised inspection run automatically, and the sandbox only as a "configured preference", not required (`docs/permissions.md:424`).
- **Credentials:** the forge token is read per request through `:token-function`/auth-source (`docs/workspace-providers.md:15,43`). The session has no posting tool, but it shares the account that can read that token. The handoff says there has been no "live task credential audit" (`handoffs/workspace-super-agent/README.md:26`) and lists inspecting "alternative posting credentials" as still to do (`README.md:46`).
- **Memory:** project memory and workspace files are readable. The disclosure caveat says anything readable may appear in a public reply (`niwa-workspace-inbox.el:421`; `design-notes.md:133`).
- **Permission prompt:** it waits indefinitely by default (`docs/permissions.md:798-800`). The cockpit answers queue heads from one owner surface (`niwa-workspace-permissions.el:5-7`; `build-sequence-and-terms.md:70`).

The gap is that `StageReply` and the Outbox are a real boundary for posting, but nothing at session start makes them the only path. The design states the requirement (`design-notes.md:129`, "no independent posting credential or path") and does not enforce it.

### 2. What it should get

| | Principal present | Principal absent |
|---|---|---|
| Boundary | Sandbox required, workspace writable, edits and Bash automatic | Same, on a fresh worktree per task |
| Network | Off or a short allowlist; widen by prompt | Off unless the profile lists domains |
| Tools | Preset catalog | Fixed list from the profile; no live Eval, no credentialed MCP |
| Credentials | Masked | None reachable; the Outbox is the only way out |
| Memory | Normal | Read-only project memory, only after the connection's disclosure is accepted |

Who decides: the connection settings name a task profile, made of preset, tool list, network and budget. A start rule may narrow that profile, as it already may for reply permission (`design-notes.md:38`). The launch menu stays for delegation from chat.

Today's single `niwa-launch-default-preset` for every connection is too coarse. A public-issue connection and a "Paul's mail" connection should not share one preset.

### 3. Where it runs

Keep one delivering Emacs per workspace. On a server, run that Emacs under a dedicated account whose only secrets are the model key and the adapters' tokens. Each task's Bash and fresh Eval run in the existing child confinement.

A separate Emacs or container per task would break the things the branch has proven: the single-writer claim (`docs/workspace-providers.md:64-81`), mailbox wake-ups, the cockpit, and the phone lobby. It isn't needed, because the model's only execution path is the confined child.

The remaining exposure is the native tools (Read, Grep) that run inside the host Emacs. They need the same roots and credential masks enforced in-process. That is the credential audit the README lists as open.

On a laptop it is the same design in the owner's account. That is acceptable only because the confinement is required there too.

### 4. When it needs something it was not given

- **Present:** one boundary prompt for a path, domain, or unconfined run.
- **Absent:** I disagree with indefinite `ask`. In `ask`, an implement-style task stops at its first uncertain command, so the owner is paged for trivia and learns to switch to full-auto. The task should run to the boundary without prompts. A boundary hit returns an error; the task continues with what it can do and lists "needed X" in its report or draft.

Keep the cockpit for the few requests worth waiting on. Those are boundary-widening requests and reviewed replies, with the absence timeout on by default. Its deny reason already tells the model not to retry (`docs/permissions.md:814-817`).

### 5. What breaks or gets simpler

- **Simpler:** the cockpit's volume collapses. The disclosure caveat becomes a statement about memory and the worktree instead of "everything the account can read". The "no independent posting path" requirement becomes enforceable.
- **Changes:**
  - `launch-task`'s hard-coded `ask` (`niwa-coordination.el:520`) becomes "the profile's mode, never above the ceiling".
  - `--mode-rank` (`niwa-coordination.el:70`) no longer captures ordering once profiles differ by tool list and network. Use a subset check instead.
  - The Inbox needs a profile per connection rather than a nil request.
- **Breaks:** tasks that need the owner's live Emacs state or the host's git credentials. PR creation (acceptance case A4) needs a deterministic host-side publish step next to the Outbox, not "owner-granted tool authority" inside the session.
- **Unaffected:** follow-up routing, binding generations, reviewed replies, and the writer claim.
