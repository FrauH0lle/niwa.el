# Design question: permissions for an agent harness, friction vs. security

We want an independent opinion. Please judge on the merits; disagree with
anything below if you think it is wrong.

## Context

niwa is an Emacs Lisp agent harness for coding (gptel-based). It must work in
two settings:

1. **Laptop, interactive:** a developer works with the agent in their own
   Emacs on their own machine (Linux, also macOS; Windows via WSL2).
2. **Server, autonomous:** an always-on "super agent" (in the sense of
   https://claude.com/resources/articles/building-always-on-agents) that
   reacts to events (issues, emails, schedules), starts autonomous sessions,
   and runs them without a human watching. These sessions may read untrusted
   input (issue text, web pages, emails).

Tools today include Bash, Read/Glob/Grep, ApplyPatch, Eval (Elisp evaluated in
the user's live Emacs, cannot be sandboxed), sub-agents, MCP tools, web fetch.

## Today's permission system (roughly Claude Code's model)

- Modes: `ask` (default; human approves edits/commands), `edits` (Bubblewrap
  sandbox, file edits in the workspace auto-allowed), `full-auto` (no checks).
- Optional AI reviewer ("guardian" model) instead of the human.
- Rules file `permissions.eld` (user- and project-level): five rule buckets,
  allowed roots, protected paths, grants.
- Bash command analysis via Tree-sitter to match commands against rules.
- Hooks, an approval queue with five card kinds, absence timeouts.
- Credential masking in the sandbox, ssh-agent hidden, git-over-SSH
  fetch-only broker.
- The design doc is ~1,660 lines. It works, but it is a lot of machinery.

## Observations from the maintainer

- In agentic work they rarely look at per-edit approvals anymore; they look at
  the final diff. They very often switch to full-auto and let it run.
- Users want minimal friction. Claude Code itself now defaults to an
  auto/classifier mode.
- Minimal harnesses such as Pi and FreeHand have no approvals and no sandbox
  at all (they recommend running in a container/VM; FreeHand offers per-turn
  undo via a private shadow git repo). We are not aware of systematic reports
  that their users lose data or leak secrets; publicized incidents (an agent
  deleting a production DB, `rm -rf` mistakes, prompt-injection exfiltration
  demos) are anecdotal and usually involve unsandboxed agents with real
  credentials.

## Candidate A: "zones" with a per-task mandate

- Zone 1, inside the boundary (sandbox/container, workspace writable,
  credentials masked): no permission checks at all; per-turn snapshots for
  undo.
- Zone 2, crossing the boundary (network, outside paths, live Eval): governed
  by a per-task mandate (allowlists). Network only through a host egress proxy
  that enforces a domain allowlist. Blocked actions produce a clear error; the
  model can call `RequestAccess(capability, reason)`; an AI reviewer grants or
  escalates asynchronously to the human, with timeout → deny.
- Zone 3, external/irreversible (git push, GitHub API, deploy, mail): only
  through brokers on the host that hold the credentials and check the mandate
  (e.g. push only to `feature/*`); the proxy injects API auth headers so
  tokens never enter the sandbox.
- Taint rule: once a session ingests untrusted content, no new domains, zone-3
  actions need a human, stricter reviewer.
- Mandate example, compiled into sandbox args, proxy config, brokers,
  in-process checks for the harness's own file tools, and snapshots:

  ```elisp
  (:fs      (:write ("<worktree>") :read ("~/.cache/pip") :mask default)
   :network (:allow ("pypi.org" "files.pythonhosted.org" "github.com"))
   :broker  (:git-push ("origin" "feature/*") :github-pr t)
   :eval    fresh
   :budget  (:tokens 2000000 :minutes 60)
   :taint   tighten)
  ```

The maintainer's reaction: this reads more complicated than today; `:fs` and
`:network` are understandable, but why do broker, eval, budget and taint
belong there? And without such machinery, Pi and others seem fine.

## Candidate B: minimal

```text
per session:
  sandbox: on (default) | off
  network: on | off | short allowlist
  extra writable paths: listed in permissions.eld
  snapshots: on (per-turn undo, shadow git)
When something is blocked: the error says so, the model reports it, the human
decides. No reviewer, no RequestAccess, no brokers, no taint.
Autonomous sessions: no Eval tool; they commit to a branch, a human pushes.
```

## Questions

1. Why does a coding agent need permissions at all, separately for the laptop
   and the autonomous-server setting? What is the realistic threat model and
   what is theatre?
2. How should the friction-vs-security conflict be resolved? Is A, B, or some
   third design right? Which parts of A are worth their cost, and what does B
   miss that will actually bite, especially for the always-on server agent
   that reads untrusted input?
3. Specific points: credentials for push/PR creation in autonomous mode; Eval
   in the user's live Emacs; prompt injection / data exfiltration; whether
   per-command approval (`ask`) still has a place.
4. What would you build first, and what would you deliberately not build?

Please give a concrete recommendation, under ~900 words. You may read
`docs/permissions.md` and `niwa-permission*.el` in the repository if useful,
but it is not required.
