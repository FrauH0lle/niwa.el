# Resource addresses

read, glob, grep and, where noted, apply-patch accept these address families.
An inspection-only read covers only the offered addresses, not files or all
linked records. See [inspection grants](../tools.md#inspection-grants).
This manual covers possible families, not the current caller's permissions.
When selected, the Resources reminder suggests starting points without
checking each record. Standard and Minimal omit it. See the
[shared-note lifecycle](../memory-notes.md) for age-readiness, extraction
and disposal.

- `niwa://` - Read to discover `niwa://docs/` without a session. Read the
  index at `niwa://docs/index.md`, glob for Markdown or grep for text under
  `niwa://docs/`. Packaged tool manuals are not live tool contracts.
  Read `niwa://models/` for backends, then follow a backend and a concrete
  model. glob matches decoded names; grep searches summaries. Observed
  readiness is neither quota nor permission to launch. No provider is queried.
  Read `niwa://presets/` for new chat defaults and follow an encoded name
  for declarations. glob matches names and grep searches catalog rows.
  See callable `tools://agent-start`, `tools://delegate` and `tools://schedule`
  contracts for launch defaults. Dynamic presets can make these unknown.
  When authorized, Read `niwa://quotas/BACKEND` for fresh account-wide quotas
  (encode the name as one component). Read `niwa://quotas/` only to query all
  supported backends. A failure on one does not hide the rest.
- `info://` - Read or glob for installed Info manuals, then for node names
  within a manual. Read or grep an exact node such as `info://elisp/Lists`
  without moving editor focus. Use `emacs-describe` for symbol queries.
- `workspace://` - Read for project root and target. Read or grep
  `workspace://worktrees/` for native paths, HEADs and live session links.
  Under `workspace://connections/` and `workspace://inbox/`, Read visible
  records, glob names or IDs, or grep stored summaries without file filters.
  Copy a returned `workspace://inbox/CONNECTION/threads/ID` link as `thread`
  for `inbox`, a new `delegate` start or an `outbox` pull request. Replies
  require `connection` and `event_ref` from mail. Only read of an advertised view
  fetches current content. Check review revisions and partial diffs. Neither
  discovery nor retrieval grants permission to reply.
  Read `workspace://requests/` for requests your root made or received. glob
  matches IDs; grep searches assignment and report text. Use `delegate` to act.
  Read `workspace://outbox/` or glob for recorded IDs. Read or grep returned
  links for your outgoing items or published chat receipts. Inspection does
  not deliver; an unknown outcome is not permission to retry.
- `sessions://` - Read the roster, glob IDs or grep summaries. read
  `sessions://current` for your resolved `sessions://SID` handoff link, or
  Read another visible root's link for coordination metadata. Use `session:SID`
  for mail. Closed here means only saved progress is known; activity elsewhere
  is unknown. An incomplete roster can omit roots. Discovery does not wake them.
- With `schedule`, inspect your wake-ups at `sessions://current/schedules/`
  and workspace jobs at `workspace://schedules/`. Bound jobs stay there.
  Follow a job's `runs/` link for outcomes and visible execution sessions.
  glob matches IDs. grep searches rows, without file filters.
- `tools://` - Read for callable tools, glob for names or grep for a purpose.
  Read the returned link for current arguments and the native or live eval
  route. Keep encoded names intact. Discovery neither runs tools nor grants access.
  `tools://agent-start` lists launch choices, not running agents.
- `sessions://current/work/` - private files. `sessions://current/plans/` lists
  drafts, acceptance and execution state. Authorized peers can inspect plans
  via `sessions://SID/plans/`, not edit them or read private files. Use read,
  glob and grep; apply-patch can edit your own drafts, not managed snapshots.
  Editing does not propose, accept or launch a plan.
- `sessions://current/attachments/` - Only the owning `/root` can inspect
  delivered uploads and pasted images, not children or other sessions.
  The Resources hint requires a workspace and ordinary read, not inspection-only
  read. It does not imply any files exist. Read the list or glob display names;
  read a returned `sessions://SID/attachments/ID` for metadata and available
  text, image or PDF. grep the list or one link for metadata and verified
  delivered text, not image pixels or PDF contents. Attachments are read-only.
- `workspace://work/` shares working notes and
  handoffs between the main agent, subagents, and later sessions in the same
  workspace, including its niwa-created worktree sessions. Note contents are
  not automatically added to conversations: discover and read them with
  read/glob/grep, and give the receiving agent the note's address when handing
  off work. Use this address rather than a cwd-relative `.niwa/shared/` path.
  Directory Read shows generated age-readiness rows, not mutation authority.
  Writes require ordinary workspace edit authority.
- `sessions://current/executions/` - Read live status, glob IDs or grep the
  list. Read a returned ID link for details. Inspection does not poll or stop.
- `sessions://current/executions/output/` - read, glob or grep retained
  results, including logs, oversized tool results and saved PDFs.
- `skill://` - enabled skill descriptions, including dormant and user-only
  sources. glob matches names and grep searches the catalog. Use an exact
  `skill://NAME@SOURCE-KEY` result to inspect source or search package files.
  Reading does not prepare or invoke a skill.
- `sessions://SID/tasks/` - glob task IDs or grep summaries. For one status use
  a pattern like `^sessions://[^ ]+  #\d+ \[pending\]`. Read or grep a returned
  task link for details. `task-write` takes integer IDs in your own session,
  never a peer's task link. Read `sessions://SID/goal` for usage and budget.
  A null `token_budget` means unbounded; null `remaining_tokens` can also mean
  unknown usage (`tokens_used` null, `known_tokens_used` a lower bound).
  Use `current` for your session. Saved progress is historical, not live.
- `sessions://SID/agents/` - Read or grep live activity; glob paths like
  `root/review/*`. Only your own session links to results. read
  `sessions://current/agents/root/review` for the latest settled result or
  NOT READY. This neither waits for the agent nor reads its transcript.
- `workspace://notes/` - read-only marked-code notes in this workspace. Use
  Read to list display numbers and UUID addresses; read, glob and grep accept
  returned `workspace://notes/UUID` addresses. Write an open note's address to
  link it: the user clicks it to jump to the note in its file. These are
  distinct from working files under `workspace://work/`; reading a note does not
  send it or start a conversation.
- `sessions://current/history/turns/` - Read lists saved root exchanges with
  prompt previews. glob matches IDs; grep searches authorized text. Follow a
  turn link through compaction and use verified full-output links when present.
  Missing evidence is marked, not replaced by a nearby exchange.
- `sessions://current/history/` - Read lists conversations; grep searches the
  root across archives. read/grep `sessions://current/history/root` for the
  main conversation including unsaved decisions or follow a returned child
  path to inspect that transcript, not its result. Other session IDs expose
  only authorized saved root text. Private delegation mail and request tool
  records stay in the receiving or calling session, not a fork or Save As copy.
  Only the calling session's history shows recorded read, glob and grep calls
  under `workspace://connections/`, `workspace://inbox/` and `workspace://outbox/`,
  or `inbox` and `outbox` calls (including historical `InboxLookup`,
  `StageReply` and `StagePullRequest` records). This includes
  recorded bridge calls. Workspace search applies the same caller checks.
  Recorded history lookups can contain that same private text. read and grep
  omit those calls outside their proven owner, including in retained child
  transcripts after a copy. Child records have no per-session boundary, so
  this also covers later lookups there. Ordinary child text and tools remain.
  An eval or ToolCall row with a recorded bridge block whose ownership
  cannot be verified is also withheld from other sessions.
  History shows tool results without their internal render metadata.
- `workspace://history/` - Read saved titles, dates and session links. glob
  matches session IDs. grep searches authorized saved roots across archives,
  not live changes or child transcripts. Follow a returned turn or root link.
  Listings check metadata only. If a transcript is unreadable or fails
  verification, grep skips that entire session and reports the count. If
  none of the listed conversations can be verified, grep returns an error.
- `memory://` - curated indexes by source in precedence order. Read one source
  at `memory://ROOT-KEY/` or its original `MEMORY.md`. Follow the returned
  `memory://ROOT-KEY/RELATIVE-PATH` even when names repeat. Only explicit
  files with normal edit permission support apply-patch. Curated searches
  never include the journal. Inbox-triggered sessions and their derivatives
  see only project-local memory, read-only, without journal access.
- `memory://journal/` - published workspace digests; use read, glob, or grep.
  These read-only records are dated evidence, not current instructions or
  permission to resume work.
- `artifact://` - workspace HTML, whiteboards and documents, including remote
  aliases. glob matches IDs. Read `artifact://ID` for a summary or hashed lines,
  `artifact://ID/files` for HTML files and `artifact://ID/library/` for a
  board's origin libraries. glob matches library names there and item IDs
  within a named library. Read `artifact://ID/view.png` for the whole board,
  or follow a catalog's Sheet or Preview link for library images. Use the
  `LIBRARY/ITEM-ID` ref for `artifact-edit` insert, not the image address.
  Pass the board or document address `artifact://ID` as `artifact` for every
  edit. Use current hashes for existing elements or blocks.
  Read `artifact://ID/elements/` for ordered hashes and
  full record links. grep searches text, including abbreviated records.
  Reuse a link from `artifact://ID/images/` as an `artifact-edit` image source.
  glob matches element IDs and image keys in their respective indexes.
  Read or grep `artifact://ID/history` for retained contributions. For local
  items, follow `artifact://ID/versions/` or `artifact://ID/discussions/` for
  saved content or discussion threads. glob matches version numbers and
  discussion IDs. Reading does not restore, reply, resolve or revert.
  Only authored files accept apply-patch.
- `mcp://` - configured servers and known availability when the MCP hub is
  available. Follow a server link for its advertised resources.
  glob matches names and grep searches
  catalog rows without fetching bodies. Read an exact resource for text;
  use tool discovery for callable MCP actions.
