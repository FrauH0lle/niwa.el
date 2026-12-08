# Fable (Claude sub-agent): answer to the round-1 brief

## Recommendation

Build B, plus three things it misses: a default-deny tool list for autonomous jobs, in-process path checks for host-side tools, and a host-side publish step. Don't build A's mandate compiler, taint tracking, `RequestAccess`, or the reviewer-as-gate.

Basis: the brief, plus a skim of the headings and the Eval/broker passages of `docs/permissions.md`. I did not read the `niwa-permission*.el` modules (about 6,100 lines).

## 1. Threat model

**Laptop.** The realistic harm is accidents: a bad `rm`, `git reset --hard`, or clobbered uncommitted work. Injection via a fetched page with ambient credentials is a distant second.
- **Real controls:** a small writable root, masked credentials, and undo.
- **Theatre:** per-edit approval, which the maintainer already ignores, and Tree-sitter command matching as a security boundary. Any allowed interpreter, `make`, or test runner is arbitrary code, so those rules are convenience only.

**Server.** The threat is untrusted input, plus secrets, plus an outbound channel, with no human watching. Approvals are irrelevant; only what the session cannot reach matters.

I disagree with the "Pi and others seem fine" inference. Those users are attended, on laptops, and told to use a container. That says nothing about an always-on agent reading attacker-written issue text. The lesson from Pi is "the boundary is the container", and the server deployment must be that container.

## 2. A versus B

A has the right instincts but the wrong packaging; the maintainer's objections are correct.
- **Budget** is a job-runner setting, not a permission. You do need it, since issue-triggered sessions are a cost-DoS vector, but it belongs in the job config.
- **Taint** should be dropped. On the server, treat every session as tainted, always. Binary taint flips on almost immediately anyway, and tracking it is fiddly state that buys nothing.
- **`RequestAccess` plus AI reviewer** should not be built. The reviewer reads a reason written by the possibly-injected model, so it reduces friction but is not a boundary. Instead, a blocked action returns an error, the final report says "needed X", and a human widens the profile and reruns.
- **Header-injecting proxy and generic brokers** are too much machinery for one real use case, which is publishing a branch.

What B misses that will bite:
1. **Host-side tools bypass the sandbox.** Read, Glob, Grep, ApplyPatch, web fetch and MCP tools run in Emacs, not in Bubblewrap. Without an in-process root and mask check, native Read of `~/.ssh` works while `cat` fails. Web fetch must obey the same network policy as Bash.
2. **MCP tools are the real "zone 3".** They carry their own credentials on the host. The minimal mandate is the list of tools the job has, default-deny for autonomous jobs.
3. **The project-level `permissions.eld` is agent-writable.** Only the user-level file may widen authority.
4. **A domain allowlist needs a proxy.** Bubblewrap alone gives network on or off. This is the one piece of A's machinery worth its cost, but only on the server, and after secrets are out. With no secrets in the sandbox, exfiltration is limited to the source code.
5. **macOS has no Bubblewrap.** Decide the fallback explicitly: Seatbelt, or an honest "unsandboxed" opt-in.

(Coordinator note: points 1 and 3 are partly handled already. Native file tools check allowed roots and protected paths in-process, see `docs/permissions.md` around line 1560, and a project `permissions.eld` cannot widen authority until the user trusts it, see `docs/permissions.md` around line 314. The later audit found the remaining gaps; see `../sandbox-bypass-audit.md`.)

## 3. Specific points

**Push and PR credentials.** I disagree with B's "a human pushes"; an always-on agent whose output isn't a PR loses its point. But the model needs no credential. After the session ends, deterministic harness code on the host can:
- fetch the session branch into a clean clone, never trusting the worktree's `.git/config` or hooks;
- push to `niwa/<job-id>`;
- open a draft PR.

Use a GitHub App or fine-grained token scoped to one repo, with branch protection on main. This is about 50 lines, not a broker framework. The remaining risk is CI running agent-written code with CI secrets, so configure CI for those branches as for fork PRs.

**Eval.** Live Eval is equivalent to sandbox off; no rule system changes that.
- Laptop: one session-level switch, labelled as such, not per-expression cards.
- Server: no live Eval. Fresh Eval is just Bash in the sandbox.

**Injection and exfiltration.** Don't try to detect it. Remove what is worth stealing by running the agent's Emacs under a dedicated OS account or container with no personal credentials. Default network to off or a short allowlist, and keep credentialed tools out of the job's tool list.

**`ask`.** Per-edit and per-command approval should go as a mode. Keep one prompt, for crossing the boundary when a human is present: run this unsandboxed, add a writable path, or allow a domain, with "remember for this project". Keep Plan/read-only. The guardian can survive as an optional convenience for that one prompt, never as the server's control.

## 4. Build order

Build first:
1. **Per-turn snapshots.** This is what makes "no approvals" safe against accidents. It only covers writable roots, which is another reason to keep them small.
2. **Collapsed session settings.** Sandbox on/off, network off/allowlist/on, extra paths, and the live-Eval switch. Keep the existing credential masks and ssh-agent hiding.
3. **In-process root and mask check** for native tools and web fetch.
4. **Server job profile.** Tool allowlist, no secrets, network default-off, budget, and the publish step.
5. **Egress proxy,** once a server job actually needs the network.

Delete or demote:
- the five rule buckets;
- command matching as authority (keep at most a tiny list of unsandboxed allows);
- four of the five card kinds;
- absence timeouts, since autonomous sessions never wait;
- the fetch-only SSH broker, if the publish step covers fetch too.

The design doc should then fit in about 300 lines, and that is a reasonable acceptance test.
