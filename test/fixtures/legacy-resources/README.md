# Legacy resource evidence

All cases below pin Niwa `2fdb852e34b7acd2a9439306a8bbe7247e792ba2`
(session codec `v0.9.0`, Emacs 31.1, Eask gptel `20261018.848`). This is
the **old** resolver, not a proposal for address names or access rules.
From a bootstrapped checkout containing these tests, run:

```sh
python3 test/run_tests.py --fresh-files test/test-niwa-resource-legacy.el test/test-niwa-remote-artifact.el
```

The `niwa-resource-legacy-*` cases construct and discard their stores. No
existing sessions, attachment links or providers are needed. The literals in
the tests are the expected bytes and ordered visible evidence, not output
regenerated from the resolver. For migration comparisons, capture the emitted
locator and **its caller** before the lifecycle step. Keep the same expectations
when opening the converted reference; keep errors distinct from empty results.

## Observed through the fixtures

`test/test-niwa-resource-legacy.el` uses prepared Read and Glob handlers via
`test/niwa-execution-spool-test-support.el`. Text comparisons remove the Read
line numbers, not whitespace. `\n` below denotes LF. The upload case instead
compares the model input. The remote case runs the tool pipeline.

| Case | Owner and audience exercised | Evidence and lifecycle |
| --- | --- | --- |
| `output`: collision | First session's `tool-results/build`; a second session in the same workspace gets `File not found` | `artifact://build` lists and opens `build failed\n`. The workspace's independently opened `build/index.html` is `<p>build passed</p>\n`, **not** the evidence. |
| `output`: escapes | Workspace working note, readable by sender and peer; absent in the other workspace | `work://shared/%C3%A9%20%2523%3F.md` names `é %23?.md` and reads `See artifact://build\n`. Decoding twice would open `é #?.md`, which actually reads `Wrong note\n`. |
| `output`: handoff | Each session owns only its own output under the embedded handle | The very same link in that note reads `sender build\n` for the sender and `peer build\n` for the peer. The shared note does not bind a session. |
| `history`: continued exchange | Saved root `continued`; ordinary workspace peer can read the joined root after buffer death. The same peer as an Inbox task gets `Saved conversation is unavailable`. | `history://saved/…/segment-0001.chat.org` contained the mail below then `Check build.`, `Checking.`, a Read of `artifact://build`, and `build failed`. Segment 0002 contains the copied exchange plus `Failed.`. `test-niwa-legacy--items` pins both filtered ranges and the deduplicated root reached via `workspace://history/`. |
| `history`: standalone mail | Recipient `/root` in that archive; same admission as the exchange, not a sender mailbox lookup | WAIT injection delivers MAIL from `/root/check` to `/root`, `Still pending.`, before the request. The queue empties and the transcript has receipt `legacy-mail`. Only segment 0001 shows the attributed message; neither projection includes the hidden receipt. |
| `rewind` | Saved root `rewrite`, reopened by its own session; subject to the same saved-history restriction tested above | Before first-turn conversation rewind: `Result?` → `Failed.`. After replacement the identical segment 0001 address returns `Result?` → `Passed.`. No evidence version in that address. |
| `media` | Workspace `.niwa/state/media/` file. No matching guest room: entry held, no active grant. Matching full guest room: exact path granted to the receiving session. Text-only model gets no image. | Guest queue emits `@file`. The original black PNG and replacement white PNG are literal base64 in the test. Missing file: `does not exist`, no media context. Fresh expansion after path reuse encodes white, not black. The test substitutes offline gptel encoding at submission, not a network send. |
| `remote` in `test/test-niwa-remote-artifact.el` | Origin owns HTML; workspace alias restored for a peer without a session attachment. Other workspace: `Shared item not found`. | `shared://landing/files/index.html` opens `<!doctype html>\n<h1>Hello</h1>\n`, then `<p>New revision</p>\n` after origin change and registry reload. Unreachable fake origin: `Origin unavailable`, not a cached copy. |

**Negative control:** `output` opens both real targets and asserts their
inequality. Substituting `page` for `log` in the literal log comparison must
fail even though both reads succeeded. Likewise a whole conversation in place
of either segment would include extra evidence. Treat missing source session,
unknown original range after rewind, lost media bytes and an unverified origin
revision as unresolved, not as permission to substitute a matching path.

## Source trace at the baseline

This is a static inventory, not additional end-to-end coverage. File names
without a directory are at repository root.

1. **Discovery and intent.** `niwa-presets.el` selects tools and handlers;
   `niwa-system.el` (`niwa-system--resource-roster`) and `niwa-resource-capf.el`
   use `niwa-resource-completion-metadata`. Check `prompts/system/lean.md`,
   `prompts/system/tool-orchestration.md`, `niwa-tools.el` (Eval route),
   `niwa-reminders.el` and `niwa-goal.el` (plans), `niwa-watchdog.el` (ledger),
   and bundled `skills/{learn,clean-work,shared-whiteboard}/SKILL.md`.
   `niwa-mentions.el` expands explicit mentions; reading a locator is not
   `@file`, `@mcp` or skill invocation.
2. **Admission.** `prompts/tools/{read,glob,grep,applypatch}.md` describe
   `niwa-tool-fs.el` (`read`) and `niwa-tool-patch-registration.el` (`edit`,
   `reviewed-edit`). `niwa-pipeline.el` runs validation and pre-tool hooks,
   normalizes ordinary paths, prepares resource attempts, checks permission,
   runs handlers and post-tool hooks. `niwa-tool-permission.el` distinguishes
   ordinary paths and emits `PermissionDenied`; `niwa-resource.el` resolves
   operations in caller context. `niwa-tool-fs-{read,search}.el` consume the
   attempts; `niwa-tool-patch.el` handles patch endpoints, including remote
   HTML. Read access is not an edit grant.
3. **Owners.** `niwa-execution.el`, `niwa-pipeline.el` and `niwa-tool-web.el`
   emit `niwa-resource-artifact-address` for logs, large results and PDFs.
   `niwa-execution-spool.el` and `niwa-session-artifacts.el` retain logical
   output, including compressed logs. `niwa-artifact-store.el` instead owns
   workspace deliverables. `niwa-artifact-backend.el` restores workspace aliases
   from `niwa-remote-artifact.el` (`remote-artifacts.eld` under `niwa-user-dir`;
   private, never copy link secrets). Despite session-relative wording in
   `docs/address-to-resource.md`, `niwa-resource--shared-available-p` checks
   workspace registration for `files`; the remote case exercises that distinction.
4. **Other roots.** `niwa-resource.el` separates session `work://` and plans
   from workspace `.niwa/shared/` (`niwa-memory-notes.el` retention), `agent://`
   results from live `history://root` transcripts, `memory://root` from the
   published journal, enabled `skill://` sources from packaged `niwa://` docs,
   and `mcp://` server and native URI. `niwa-note-write.el` emits UUID-based
   `notes://…md` references; `niwa-note-resource.el` projects them. Compare
   `docs/tools/resources.md` and the operation table in `docs/address-to-resource.md`.
5. **Clients.** `niwa-view-{markdown,audit,execution}.el` handle rendered
   links and evidence; `niwa-resource-visit-path` is not a logical Read.
   `relay/viewer/renderer.js` offers execution results via the host
   (`niwa-collaboration-agent.el`); `attachments.js` in that directory feeds
   `niwa-collaboration-guest.el`, `niwa-view-input-files.el` and
   `niwa-pending-inputs.el`. `shared-editing/view.mjs` emits `shared://` links;
   `niwa-collaboration-artifact-{room,projection}.el` serve origin views and
   project file changes. `remote-artifact/src/tools.mjs` addresses attached
   rooms by name. Browser acceptance is separate (`test/remote-artifact.browser.mjs`).
6. **Persistence.** `niwa-tools.el` records delivered mail; `niwa-transcript.el`
   filters evidence. `niwa-session-artifacts.el` saves and rotates segments;
   `niwa-session-rewind.el` can reuse them. `niwa-history-search.el` applies
   `:history-allowed-ids` from `niwa-coordination-external-task-ids`. Preserve
   the actual Glob locator, not a guessed session ID. `niwa-session-codec.el`
   pins the version; `scripts/migrate-sessions.el` owns the standalone step
   chain and separate workspace/user passes. See `test/test-niwa-session-migration.el`,
   `test/test-niwa-history-search.el` and `test/test-niwa-execution-spool*.el`.
   These fixtures neither run migration nor establish a safe mapping by themselves.
