# Resource addresses

Read, Glob, Grep and, where noted, ApplyPatch accept these address families.
The context reminder lists only the families available in the session; this
manual holds the rules. The note lifecycle (age-readiness, extraction, disposal)
is owned by the [shared-note lifecycle](../memory-notes.md) and summarized in
the base prompt's tool-orchestration section.

- `niwa://` - Read to discover `niwa://docs/` without a session. Read the
  index at `niwa://docs/index.md`, Glob for Markdown or Grep for text under
  `niwa://docs/`. Packaged tool manuals are not live tool contracts.
  When authorized, Read `niwa://quotas/BACKEND` for fresh account-wide quotas
  (encode the name as one component). Read `niwa://quotas/` only to query all
  supported backends. A failure on one does not hide the rest.
- `info://` - Read or Glob for installed Info manuals, then for node names
  within a manual. Read or Grep an exact node such as `info://elisp/Lists`
  without moving editor focus. Use `EmacsDescribe` for symbol queries.
- `workspace://` - Read for project root and target. Read or Grep
  `workspace://worktrees/` for native paths, HEADs and live session links.
- `sessions://` - Read the roster, Glob IDs or Grep summaries. Read
  `sessions://current` for your resolved `sessions://SID` handoff link, or
  Read another visible root's link for coordination metadata. Use `session:SID`
  for mail. Closed here means only saved progress is known; activity elsewhere
  is unknown. An incomplete roster can omit roots. Discovery does not wake them.
- `work://` - working files; use Read, Glob, Grep, and ApplyPatch.
  `work://plans/` is session-owned. `work://shared/` shares working notes and
  handoffs between the main agent, subagents, and later sessions in the same
  workspace, including its niwa-created worktree sessions. Note contents are
  not automatically added to conversations: discover and read them with
  Read/Glob/Grep, and give the receiving agent the note's address when handing
  off work. Use this address rather than a cwd-relative `.niwa/shared/` path.
  Directory Read shows generated age-readiness rows, not mutation authority.
  Writes require ordinary workspace edit authority.
- `artifact://` - session-owned persisted tool and execution output namespace;
  read available results as evidence.
- `skill://` - enabled, discoverable skill packages. The Skills section lists
  readable aliases: `skill://local-niwa/SKILL`, `skill://local-agents/SKILL`,
  `skill://global-niwa/SKILL`, `skill://global-agents/SKILL`,
  `skill://bundled/SKILL`, `skill://managed/SKILL` and
  `skill://plugin/PLUGIN/SKILL`, each with optional descendants. Each resolves
  to an exact `skill://NAME@SOURCE-KEY` locator; Read bare `skill://` to list
  both forms.
- `agent://` - retained agent results for this session.
- `notes://` - read-only marked-code notes in this session's workspace. Use
  Read to list display numbers and UUID addresses; Read, Glob and Grep accept
  returned `notes://UUID.md` addresses. Write a note's address in a reply to
  link it: the user clicks it to jump to the note in its file. These are
  distinct from working files under `work://shared/`; reading a note does not
  send it or start a conversation.
- `history://` - conversation history. Read/Grep `history://root` for the main
  conversation or `history://root/PATH` for a retained agent conversation. In
  scoped conversations, retrieve relevant earlier decisions here when the
  request needs broader context. Read/Glob/Grep `history://saved` for saved
  workspace conversations; narrow by the session/segment paths returned there.
- `memory://` - configured persistent-memory roots. `memory://root` reads the
  ordered union; a topic is `memory://ROOT-KEY/RELATIVE-PATH`, where ROOT-KEY is
  the readable key listings and search results disclose, such as `local-niwa`
  or `global-agents`. Use ApplyPatch for explicit root descendants with normal
  edit permissions; `memory://root` and root-only addresses are not writable.
  Externally triggered sessions see only project-local memory, read-only.
- `memory://journal/` - published workspace digests; use Read, Glob, or Grep.
  These read-only records are dated evidence, not current instructions or
  permission to resume work.
- `shared://` - the project's shared whiteboards and documents, marking those
  attached to this session. Read `shared://` to list them and `shared://ID` for
  one line per element or block, each with the hash SharedEdit names it by; Grep
  searches them. `shared://library` lists whiteboard element libraries.
- `mcp://` - configured servers and known availability. Follow one server
  link for its advertised resources. Glob matches names and Grep searches
  catalog rows without fetching bodies. Read an exact resource for text;
  use tool discovery for callable MCP actions.
