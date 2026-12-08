# Audit: model-reachable paths that bypass the Bubblewrap sandbox

Audit of `master` at `bd8b4a55` (2026-12-08), by a Claude sub-agent with
three helper investigations, read-only. The coordinator re-checked the top
findings in code: EmacsManual (`niwa-tool-introspect.el:186-194`, `:read-only-p
t` at `:430`), read-only tools auto-allowed in Ask and Edits
(`niwa-permission-mode.el:374-380`), and the inherited child environment
(`niwa-execution-process.el:248-254`). Items marked *(unverified)* come from
code reading only. Line numbers refer to that commit.

Question it answers: is "sandbox + snapshots, done" sound, i.e. does any
model-controlled path read or write files, run code, reach the network or
obtain credentials outside the child sandbox?

## Result

**Not sound today.** Several paths go around the sandbox. Three of them need
no approval in any mode.

## 1. Paths, where they run, and what they reach

| Path / tool | Runs where | Reaches outside sandbox | Existing check | Gap | Evidence |
|---|---|---|---|---|---|
| **EmacsManual** (`manual="/abs/file"`, `node="*"`) | Emacs host | Reads **any file**, including masked `~/.ssh` | None. It has no path getter and is read-only, so it is auto-allowed in Ask, Edits and Full Access | **open** (verified: `Info-goto-node "(/tmp/x)*"` printed the file) | niwa-tool-introspect.el:186-194, 360-366, 426-436; niwa-permission-mode.el:377-378 |
| **WebFetch / WebSearch** | Emacs host (`url-retrieve`) | **Network** to any http(s) host, including localhost, LAN and 169.254.169.254. On a 401 challenge, url.el fills Basic auth from auth-source (`~/.authinfo`) *(unverified at runtime)* | Only http(s) is allowed; redirects are re-decided per host. Read-only with no default rules, so it is **auto-allowed**. No private-address filter | **open** | niwa-tool-web.el:81-86, 157, 465; url-auth.el:89-94 |
| **Read** (also notes://, memory://) | Emacs host, opened through the `niwa-pin.py` helper | In Edits: every OS-readable path except the protected globs, plus `/proc/<emacs-pid>/environ` | `niwa-permission--resource-decision` (`sandbox-read`), `niwa-permission-rules-path-protected-p`, `niwa-protected-paths` | **partial**: the mask covers only ssh, gnupg, aws, azure, gcloud and kube. Not `.authinfo`, `.netrc`, gh, git-credentials, docker, `~/.claude`, `~/.codex` | niwa-permissions.el:450-458, 596-620; niwa-permission-rules.el:116-159; niwa-tool-fs-read.el:294-300 |
| AGENTS.md / AGENTS.local.md, nested AGENTS.md, memory index | Emacs host | A symlink the model plants (e.g. via Bash) gets its target **read into the prompt**, mask bypassed | Only `file-readable-p`; follows `file-truename`; no permission check | **open** *(unverified e2e)* | niwa-system.el:454-474; niwa-tool-fs-read.el:1645-1680 |
| Turn-end file snapshots | Emacs host | Follow a symlink swapped in by Bash and copy e.g. a key into the session store, which Read can then read | `file-regular-p` only, which follows links | **open** *(unverified e2e)* | niwa-session-artifacts.el:2341-2346, 2411-2417; niwa-pipeline.el:1104-1117 |
| ApplyPatch / NoteWrite prepared_change / rewind writes | Emacs host, written through the `niwa-pin` helper | Writes within allowed roots (workspace, tmp, memory) | Roots, protected paths, patch review, O_NOFOLLOW pin | none for writes. But the files it writes are later consumed by the host paths below | niwa-pin.el:198-228 |
| **NoteWrite create** | Emacs host, plain `find-file-noselect` | **Code execution**: `find-file-hook` (vc runs host git), default `enable-local-variables`, major-mode hooks (eglot or lsp starts unconfined language servers; build.rs, eslint configs etc. run); the buffer stays open | Read permission plus a workspace-containment check | **open** | niwa-note-write.el:39-51, 90 |
| Imenu, Treesitter, XrefDefinitions, XrefReferences | Emacs host, visit the file in a buffer | Major-mode hooks run (no `delay-mode-hooks`); safe locals and `mode:` cookies apply. XrefReferences also runs host `git ls-files` and grep in the model-chosen project | `niwa-tool--with-quiet-file-visit` binds `:safe` locals, `find-file-hook nil` | **partial** | niwa-tool-code.el:107-126, 215-234; niwa-tool-registry.el:629-641 |
| Post-edit diagnostics | Emacs host | Calls `flymake-start` / flycheck on model-written content (byte-compile, linters, LSP), unconfined | Only buffers already visited | **partial** (depends on user config) | niwa-edit-diagnostics.el:403-424 |
| **Eval live** (the default mode) | Emacs host | Everything | Asks unless a rule allows it, the mode is Full Access, or the auto reviewer approves. Any `Eval` allow rule covers live mode too | **open by design** | niwa-tool-exec.el:893-916, 1109-1125; niwa-tool-exec-permission.el:1060-1098 |
| Eval fresh / sandbox, Bash, WriteStdin, Monitor | Sandboxed child | **Env vars are inherited** (API keys, tokens; only `SSH_AUTH_SOCK` is removed). Full Access sets the sandbox to `off`. Ask mode's `best-effort` runs unconfined when bwrap is missing. `require_escalated` can be approved by the auto reviewer | Bwrap plus Landlock | **partial** | niwa-execution-process.el:248-254; niwa-sandbox.el:130-143, 1268-1272 |
| Skill `!el` injections | Emacs host (live Eval) | Everything | A trusted-literal flag plus an existing allow rule. Project skills are hash-trusted, but **plugin skills are not**, and plugin activation can come from a writable `.niwa/plugins.eld` | **partial** *(unverified e2e)* | niwa-skills-preparation.el:547-551; niwa-skills-core.el:775-809; niwa-plugin-registry.el:651-657, 736-740 |
| Hooks (command and elisp) | Plain `bash -c` process or in-Emacs `funcall` | Everything | SHA-256 trust on hook files and on scripts named with a `/`; `make`, `npm test` etc. are not hashed | **partial** | niwa-hooks.el:647-666, 770-790, 2143-2153, 2417-2427 |
| Third-party MCP servers (mcp.el) | Separate process, unconfined, full environment | Whatever the server can do | Pipeline permission check on each call; project files cannot add servers | **partial** | niwa-tool-registry.el:1041-1110; mcp.el:826-838 |
| Claude Code (ACP) engine | Separate process, unconfined | Its own credentials, `~/.claude`, `SSH_AUTH_SOCK` | `tools []`, `settingSources []`, `request_permission` answered cancelled, only `mcp__niwa__*` allowed (enforced by configuration, not confinement) | **partial** | niwa-claude-code.el:220-225, 638-645; niwa-acp.el:462-470 |
| niwa MCP socket | Emacs host listener | Tool calls under the turn's authority | Masked inside the sandbox; mode 0600 | none while confined; open when a child runs unconfined | niwa-mcp.el:283-362; niwa-sandbox.el:1578-1582 |
| Git SSH broker | Host ssh process | Fetch-only, only to the remote's host | `git-upload-pack`/`upload-archive` only, argv rebuilt with `--` | partial (any repo on an allowed host) | scripts/niwa-git-ssh.py:99-231 |
| Host git (worktree helpers, telemetry, memory investigation) | Host processes | Repo-config code execution (hooks, filters, fsmonitor). This repo sets `core.hooksPath=.githooks`, which is writable | Review is hardened (niwa-review.el:342-365); these are not | **partial** | niwa-worktree.el:138-161; niwa-memory-investigation.el:361-403; scripts/bootstrap-worktree.py:126 |
| niwa helper scripts (pin, landlock, broker, spool) | Host `python3` | Host code execution when the workspace is a writable niwa checkout (documented) | None | open (dev setup) | docs/permissions.md:1229-1233 |
| Remote (TRAMP) targets | Remote bwrap is optional | No Landlock; ssh-agent masking is local-only | — | **partial** | niwa-sandbox.el:403-406, 1583-1584 |
| Schedule | Session wake-ups (read-only tool, no card) / workspace schedules (card required) | Wake-ups run unattended under the session's *current* mode | Workspace store is read-only to the model, but files are not hash-trusted (a pulled schedule can fire) | partial | niwa-tool-schedule.el:288-290; niwa-workspace-schedule.el:224-243 |
| Agent / SendMessage | Same pipeline | A child role's tools are not intersected with the caller's (explorer → worker gets Bash and Eval) | Shared root authority | none for the sandbox | niwa-agents.el:279-286 |
| PTC, ToolSearch, Ask, Notify, goals, tasks, ListSkills | Emacs host | Nothing directly; PTC sends every call through the pipeline | Pipeline | none | niwa-ptc-driver.el:618-631 |
| EmacsDescribe | Emacs host | `value` exposes Emacs state (always asks). Function `source` visits whatever file defined it | Library check for library sources | minor | niwa-tool-introspect.el:47-107 |

## 2. Top gaps by severity

**(a) Interactive laptop session (Edits mode)**
1. **EmacsManual reads any file, including keys, with no prompt.**
2. **WebFetch is unprompted outbound network from the host.** Combined with Read, EmacsManual and the inherited env vars, it gives a full exfiltration chain.
3. **Host code execution through file visiting.** NoteWrite, the xref/imenu tools and the diagnostics refresh can run language servers, linters or byte-compilation over model-written config.
4. **Symlink reads into the prompt and into snapshots** (AGENTS.md, turn-end snapshots).
5. **Code that is trusted once and then runs model-edited content:** live Eval rules, plugin skills, unhashed hook targets, and git `hooksPath=.githooks`.

**(b) Unattended server session**
1. **WebFetch can reach the cloud metadata service** and internal network, unprompted.
2. **Inherited env credentials** in sandboxed children and in the host (`/proc/<pid>/environ`), plus EmacsManual file reads.
3. **The auto reviewer** can approve live Eval and `require_escalated`. Full Access turns the sandbox off.
4. **Wake-ups run under whatever mode is current.** `best-effort` mode and remote targets run with no or weaker confinement.
5. **Unconfined MCP servers and the Claude CLI** run with full environment and credentials.

## 3. What can move into the sandbox, and what cannot

**Could move:**
- Restrict EmacsManual to known manuals, or read the node in the sandbox.
- WebFetch: run it as a confined fetcher with an egress policy that blocks private ranges.
- Read the AGENTS.md and memory files, and take turn-end snapshots, through `niwa-pin`. It already refuses symlink components.
- XrefReferences search, hook commands, third-party MCP servers, the Claude CLI, and host git operations can all start through the existing launcher, with network or socket grants where needed.
- NoteWrite and the code tools can visit files with `enable-local-variables nil` and `delay-mode-hooks`, or do the parsing in a sandboxed `emacs --batch`.
- Scrub env vars before launch and widen the credential mask list.

**Cannot move (they need the live Emacs process or host authority):**
- live Eval
- EmacsDescribe `value`
- elisp hooks
- skill `!el` injections (they go through live Eval)
- reading buffers the user has open, and eglot-backed xref
- the gptel provider requests themselves
- the niwa MCP socket listener
- the patch-review UI and the final pinned write. The write itself could move into a confined pin helper.

For these, the design needs a second boundary that is not the sandbox: a closed allowlist, or "never automatic".

## Not verified

- None of the chains was run end to end: plugin skill → `!el`, AGENTS.md symlink, snapshot symlink, url-auth on a 401, eglot or flymake triggers.
- `/proc/<pid>/environ` readability under Yama.
- Whether `git ls-files` invokes `core.fsmonitor`.
- Behaviour of a forwarded ssh agent on remote targets.
- Whether the Claude CLI's `tools []` disables every built-in tool.
- The collaboration and relay network paths were not reviewed.
