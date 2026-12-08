# Walkthrough, step 2: the session starts

## First: read the existing super-agent design

Until now none of us (you, the other reviewer, the coordinator) had read the
existing implementation. Our step-1 critique targeted a design the project
does not have. Please read these first; they live on the git branch
`workspace-super-agent/integration` of the repository
(this one) and can be read without checking
out, e.g. `git show workspace-super-agent/integration:<path>`:

- `handoffs/workspace-super-agent/README.md`
- `handoffs/workspace-super-agent/design/design-notes.md` (main design)
- `handoffs/workspace-super-agent/design/acceptance-cases.md`
- `handoffs/workspace-super-agent/design/build-sequence-and-terms.md`
- `handoffs/workspace-super-agent/always-on/event-intake-and-runs.md`
  (older line: "restricted runs", not carried over)
- `docs/workspace-providers.md`
- the `;;; Commentary:` blocks of `niwa-workspace-inbox.el`,
  `niwa-coordination.el`, `niwa-launch-policy.el`,
  `niwa-workspace-permissions.el`, `niwa-workspace-outbox.el`
- for today's general permission system: `docs/permissions.md` on the same
  branch (long; skim headings, read what you need)

Read code beyond the commentary only where you need to confirm a claim. Do
not modify any files, and do not check out or switch branches.

## Where step 1 ended

Step 1 (trigger arrives) is already designed and mostly implemented on the
branch: plugins submit events; the Inbox applies plugin rules as data,
programmatic first, then semantic; accepting an event neither starts a task
nor calls a model; a start rule binds a source thread to one responsible task
session, follow-ups go straight to it; the owner-only workspace chat (Emacs or
browser lobby) is the owner's channel and is not on the event path; the
Outbox posts replies under a per-connection ceiling (draft-only / reviewed /
allow) and the session has only `StageReply`, no posting credential. Authority
comes from the owner's connection settings (start rules), never from the event
text. Remaining step-1 points not on the branch: notifications as an attack
surface, pinning the matched revision, ignoring the agent's own actions.

The maintainer's own position on permissions so far: interactive default
should be sandboxed edits + auto; per-step `ask` matters little to them now
(they look at the final diff); they often run full-auto. Users want minimal
friction. niwa must work both on a laptop and autonomously on a server.
Earlier round consensus: boundary + per-turn undo, fixed tool list for
unattended jobs, no credentials inside, network off by default, deterministic
publish step; skip taint tracking, reviewer-as-gate, broker frameworks,
command classification as a security boundary.

## Step 2 questions (greenfield, but grounded in the branch)

Columns: **principal present** (owner is at the session) vs **principal
absent** (event-started or delegated task while the owner is away).

1. **What does the branch do today at session start?** Briefly: which preset,
   permission mode, tools, readable/writable files, network, credentials
   (git, forge tokens, model API key), memory, Eval does an event-started task
   session get, and what happens when it hits a permission prompt (the
   workspace-permissions cockpit)? Cite file:line.
2. **What should it get, greenfield?** For present vs absent. Who decides it
   (start rule, launch menu, preset, connection settings)?
3. **Where does it run?** Same Emacs and OS account as the owner, a separate
   account, a container? What does each choice cost in this design (one
   delivering Emacs per workspace, TRAMP followers, phone lobby)?
4. **When it needs something it was not given:** present → ?, absent → today
   it waits in ask mode for the owner via the cockpit. Is that right, or
   should it fail fast and report? Something in between?
5. **What breaks or gets simpler in the existing design** if we adopt your
   answer?

Concrete, under ~700 words. Disagree with anything above where you think it
is wrong.
