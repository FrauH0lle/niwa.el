# read, glob, and grep reference

The tool schemas and descriptions cover ordinary file reads and searches. This
manual covers resource addressing, media, and limits. It does not grant access
or change user scope. A missing manual is not permission to guess an advanced
contract; use the visible ordinary interface or report the missing guidance.

## Resource addresses and discovery

Addresses identify tool targets. Reading a skill does not invoke it, and
reading an agent result does not delegate work. Use advertised addresses rather
than inventing identities. Plain relative filesystem paths start at the session
working directory; addresses have their own roots. Markdown links and web URLs
are not filesystem paths.

| Family | read | glob | grep | Target |
|---|---|---|---|---|
| `workspace://` | Yes | No | No | Current project and execution target |
| `workspace://worktrees/` | Yes | No | Yes | Git worktrees and visible live roots |
| `workspace://connections/` and `workspace://connections/NAME` | Yes | Names | Metadata | Accepted connections; capabilities are not grants |
| `workspace://inbox/` and `workspace://inbox/NAME/` | Yes | Names | Summaries | Visible stored receipts by connection |
| `workspace://inbox/NAME/events/` or `threads/`, optionally followed by an ID | Yes | IDs | Stored text | No provider fetch or acknowledgement |
| Event or thread link followed by `/VIEW` | Yes | No | No | Read the advertised link for fresh connector text, not a stored snapshot |
| `workspace://requests/`, `workspace://requests/ID` | Yes | IDs | Text | Your delegated assignments and latest reports |
| `workspace://outbox/` | List | IDs | Visible text | Saved outgoing items and receipts |
| `workspace://outbox/ID` | Yes | No | Visible text | Your item or a metadata-only chat receipt; no file filters |
| `sessions://` | Yes | IDs | Summaries | Workspace roots and mail targets |
| `sessions://current`, `sessions://SID` | Yes | No | No | Coordination metadata, not transcript access |
| `workspace://work/`, `sessions://SID/work/`, `sessions://SID/plans/` | Yes | Yes | Yes | Shared work, private files and plans |
| `sessions://SID/executions/` | Yes | IDs | List | Live status; exact ID is Read-only |
| `sessions://SID/executions/output/` | Yes | Yes | Text | Persisted tool/execution output |
| `sessions://SID/tasks/` | Yes | IDs | Summaries | Task status, owners and blockers |
| `sessions://SID/tasks/ID` | Yes | No | Yes | Full task record |
| `sessions://SID/goal` | Yes | No | No | Goal status, usage and budget |
| `workspace://schedules/`, `workspace://schedules/ID` | Yes | IDs | Rows | Workspace jobs, including bound jobs |
| `workspace://schedules/ID/runs/`, `workspace://schedules/ID/runs/RUN-ID` | Yes | IDs | Rows | Stored runs and visible execution links |
| `sessions://SID/schedules/`, `sessions://SID/schedules/ID` | Yes | IDs | Rows | Own root's wake-ups only |
| `skill://` | Yes | Names | Catalog | Enabled skill descriptions |
| Selected `skill://` package | Yes | Yes | Yes | Discovered skill package |
| `sessions://SID/agents/` | Yes | Paths | Activity | Live `/root` tree, including visible peers |
| `sessions://SID/agents/root/PATH` | Owner only | No | No | Latest settled result or active-turn status |
| `sessions://SID/history/` | Yes | No | Yes | List transcripts or search the root across archives |
| `sessions://SID/history/root[/PATH]` | Yes | No | Yes | Root or exact retained-agent conversation |
| `sessions://SID/history/turns/` and `…/turns/ID` | Yes | IDs | Yes | Saved root exchanges across continuations |
| `workspace://history/` | Yes | Session IDs | Yes | Filtered saved workspace conversations, including archives |
| `memory://`, `memory://ROOT-KEY/` and descendants | Yes | Yes | Yes | Ordered curated indexes and topics |
| `memory://journal/` | Yes | Yes | Yes | Validated published workspace journal records |
| `workspace://notes/[UUID]` | Yes | Yes | Yes | Read-only marked-code notes in the session's workspace |
| `artifact://` | Yes | IDs, file names | Text views | Workspace HTML, whiteboards and documents |
| `artifact://ID/elements/` and `…/elements/ID` | Yes | IDs | Yes | Ordered hashes and full board elements or document blocks |
| `artifact://ID/images/` and `…/images/KEY` | Yes | Keys | No | Embedded images usable directly as `artifact-edit` image sources |
| `artifact://ID/versions/` and `…/versions/N` | Yes | Numbers at root | Listing or saved text | Local saved primary file or structured state, not every asset |
| `artifact://ID/discussions/` and `…/discussions/DISCUSSION-ID` | Yes | IDs at root | Threads | Local summaries, then authors, messages and current quote when available |
| `artifact://ID/history` | Yes | No | Yes | Whiteboard or document contributions at the origin, newest first |
| `niwa://` | Yes | No | No | Niwa catalog discovery |
| `niwa://docs/` and descendants | Yes | Yes | Yes | Installed Markdown documentation |
| `niwa://models/` and descendants | Yes | Immediate names | Model summaries | Registered capabilities and observed readiness |
| `niwa://presets/` or `niwa://presets/NAME` | Yes | Names at root | Catalog at root | Preset declarations and new chat defaults, not launch permission |
| `niwa://quotas/` or `niwa://quotas/BACKEND` | Yes | No | No | Fetch fresh subscription quotas for all supported backends or one encoded name |
| `mcp://` and selected server | Yes | Names | Catalog | Known status, then advertised resources; exact resources are Read-only |
| `info://` and `info://MANUAL` | Yes | Names | No | Installed local manuals and node listings |
| `info://MANUAL/NODE` | Yes | No | Yes | One exact Info node |
| `tools://` | Yes | Names | Summaries | Current caller's callable tools |
| `tools://ENCODED-NAME` | Yes | No | No | Live contract and invocation route |

Read `niwa://docs/` for the index and immediate entries, or glob `**/*.md`
there to list manuals recursively. Packaged manuals do not grant tool access.
Bare `skill://` searches metadata only. Select a package to search its files.
Read a bare family address to list current entries. For memory, follow a
source `memory://ROOT-KEY/` or the returned topic address
`memory://ROOT-KEY/RELATIVE-PATH`; root keys may be readable names or hashes.
`sessions://current/history/root` reads the owning session's main conversation,
including unsaved text, even from a child. Select a retained child explicitly
by its returned path. read and grep use the same lines. Another session ID
can expose only authorized saved root text, never live drafts or children.
There is no `sessions://SID/agents/root` result. Missing sources fail rather
than being silently replaced.

Read `sessions://current/history/turns/` for IDs and prompt previews. grep
searches the visible exchange bodies and cites exact turn read lines. Follow
a returned turn link for the request, answers, calls, bounded results and
delivered messages. Standalone messages and live edits remain on the root.

Read `workspace://history/` for saved titles, dates and `sessions://SID/history/`
links. glob matches session IDs. grep searches saved root conversations, not
unsaved edits or child transcripts. Follow a turn link for the saved exchange
or a root link for standalone evidence. Line numbers refer to the saved root;
your live root may have changed.
History operations are read-only and can be cancelled during preparation or
search.

`read(workspace://notes/)` lists workspace note addresses with their display numbers,
authors and states, including retained recently closed notes and close reasons.
Use a returned `workspace://notes/UUID` to read its full text, tags, author,
state, source location and current authorized code. `glob` matches UUIDs;
`grep` searches the same documents and line numbers as read. A UUID from
another workspace cannot select a note here. Missing selections fail rather
than falling back to a display number.

Note reads do not send notes, start conversations, or include conversation
history. Missing, unreadable or unresolved source code is explicitly unavailable
while note metadata remains readable.
Unopened sources are read without visiting buffers; live sources include
unsaved edits. This read-only family is distinct from working files under
`workspace://work/` and cannot be an apply-patch target.

Use `sessions://current/work/` for private files and `sessions://current/plans/`
for plans. Coordination peers can inspect plans, not read private files or edit
your plans. Draft edits never launch a plan. Accepted archives are immutable.
 `workspace://work/RELATIVE-PATH`
belongs to the workspace and persists across sessions. Search before creating
notes and update relevant existing files. Working-file descendants and explicit
memory file descendants can be apply-patch targets, subject to Plan and native
write checks. So can an HTML artifact's authored files,
`artifact://ID/files/PATH`: Read `artifact://ID/files` lists them and
`artifact://ID/files/PATH` reads one; grep searches the text files at or under
either. Bare, root-only, and memory union addresses
are discovery surfaces, not patch targets. Journal records are dated evidence,
not current instructions; they remain read-only. Private pending journal state
is unavailable.

Read of `workspace://work/` or a shared descendant directory generates bounded
note rows. Search each collection separately.
Rows show canonical address, modification age, age-readiness and a bounded first
Markdown heading. Notes and attachments become age-ready after 14 days untouched
by default (`niwa-working-note-max-age-days`); future mtimes wait. No note
header or lifecycle labels are parsed. Age-readiness is not mutation
authority: capture/application safety checks remain pending. Incomplete inventory
or reads stay visible. Listing does not create storage or mark every file in use;
direct-file read and glob/grep keep their ordinary contracts.

Skill exact locators have the form `skill://NAME@SOURCE-KEY[/RELATIVE-PATH]`,
where SOURCE-KEY is the full lowercase SHA-256 source identity from discovery.
Use the returned address as written. Append `/README.md` for a descendant.
Reading source does not invoke a skill or prepare its dependencies.

MCP locators encode the entire server name and native resource URI as separate
URI components: `mcp://ENCODED-SERVER/ENCODED-RESOURCE-URI`. Encode internal
slashes, colons, fragments, percent signs, spaces, and Unicode. Reading
`mcp://ENCODED-SERVER` lists only its advertised resources. Neither catalog
contacts a server. glob matches the whole logical name, case-insensitively,
with `*`, `?` and bracket classes, not filesystem traversal or brace expansion.
grep searches visible catalog rows, not resource bodies. It returns matching
links by default; content and count refer to catalog lines. File filters
(`glob`, `type`) do not apply. Read an exact link to request fresh text from
that server's current connection. A link is not a network access grant.

For lifecycle, containment, and full address semantics, consult
`niwa://docs/address-to-resource.md`.

## Selecting JSON from an agent result

An active retained agent returns an explicit NOT READY status, not a completed
payload or an older turn's result. The status includes its history address when
available, otherwise states that history is not yet available. Payload offsets,
limits, and JSON fragments do not hide this status; text-only option validation
still applies. Wait for completion before treating the agent's work as settled.
Missing agents and idle records without a valid settled result remain errors.

If the complete settled payload is JSON, append a URI-fragment JSON Pointer:
`sessions://current/agents/root/reviewer#/findings/0/path`. The fragment is URI-decoded once,
then uses RFC 6901 escapes (`~1` for slash, `~0` for tilde). No fragment returns
ordinary result text; an empty fragment selects the complete parsed JSON value.
Missing pointers differ from JSON null. Fenced Markdown is not a JSON payload.
These selectors do not apply to arbitrary Markdown/manual addresses.

## Images, PDF pages, and resizing

read supports PNG, JPG/JPEG, GIF, WEBP, and PDF after validating the file's
contents against its extension. Image delivery requires model media input and
backend image-message support. Full PDF delivery requires native document
support as well. A transcript media envelope is metadata, not proof that the
image or document reached the model; unsupported delivery omits base64 content.

For large PDFs, search extracted text if the tools are available on the
execution target: `pdftotext -layout docs/design.pdf - | grep -in -C 3 'latency'`.

PDF `pages` renders selected pages with `pdftoppm` from poppler-utils, then
uses the image-delivery path. Supported selections include `"3"`, `"1-5"`, and
`"3-"`, with at most 20 pages per request. When the model takes images but not
PDF documents, a read without `pages` renders pages `"1-"` instead. A result
that stops before the last page says which `pages` value continues. Use `pages`
for figures or scans:

```text
read(file_path="docs/design.pdf", pages="2-4")
```

`max_width`, `max_height`, and `max_tokens` resize images or rendered PDF pages
and require ImageMagick (`magick` or `convert`). Omit them when original media
is suitable. They are not text-output limits. `offset` and `limit` are text
line controls and cannot select image/PDF content. Omit them for media; zero
values and the default `limit=2000` are tolerated as absent.

```text
read(file_path="screenshots/failure.png", max_width=1600)
```

If a required renderer or media capability is unavailable, use another
supported representation when it answers the task or report the limitation.
Do not describe unseen visual contents. Resource families may be text-only;
in particular memory addresses reject binary/media reads.

## Text ranges and search limits

read returns line numbers starting at 1 and defaults to at most 2000 lines.
Files above 512 KiB need explicit range controls. Individual lines are truncated
at 2000 characters and final text output at 50 Ki characters. Use a returned
continuation offset when available; the end of a bounded result need not be
the end of the file. Unchanged duplicate reads may be suppressed in a session;
Reads through `niwa-call-tool` still return the content needed by the Lisp expression.

Every truncated read line includes an executable continuation with the same
visible path/address, line number, and `char_offset`. This zero-based offset
counts decoded characters, not bytes or display columns. A positive value
selects a single line (`limit` must be 1 or omitted); each call still returns
at most 2000 source characters. Follow successive hints to reach any part of
a long line, including artifact logs and history projections:

```text
read(file_path="sessions://current/executions/output/executions/run.log", offset=42, limit=1, char_offset=2000)
```

The line number stays 42; this call starts at its 2001st character. Zero starts
the line again. An offset beyond the selected line's length is an error with
a concrete restart call. Character paging is text-only and cannot select media.

An offset past the end of nonempty text remains an error. Its diagnostic gives
the observed line bounds and a concrete last-page `read` call using the visible
path or resource address. The suggested page is no wider than the requested
limit or the 2000-line default. Use that returned range rather than guessing a
tail offset; bounds describe this read, not a promise about a growing file.
Empty content still returns successfully as empty text.

glob returns up to 100 entries by default with a 30 KiB hard output cap.
grep bounds output at 200 KiB. Content mode previews overlong lines with
ripgrep's 2000-column limit and an omission marker. grep's `head_limit` and zero-based `offset`
select returned lines/entries. `head_limit` defaults to 250; zero removes that
page limit while retaining the other bounds. Paging does not make an unbounded
search cheap.
For an omitted long-line tail, use read on the result's source and line with
`limit=1`, then follow its character-page continuations. grep's `offset` pages
search results, not characters within a match.
For a bounded content page, collection stops after at most
`min(1000, offset + head_limit + 1)` matches per file. The extra match preserves
truncation reporting; context lines remain part of the returned line budget.
Unlimited content keeps the existing 1000-match per-file ceiling, and count
mode still counts every match.
Resource content matches carry their source address on each line, so paging
does not discard the filename needed to follow a match with read. This includes
single-directory and explicit-file searches. Resource filename lists are converted
to logical entries before applying glob and grep page limits; ripgrep's internal
NUL separators do not turn an entire list into one returned entry.
Bounded resource content keeps only the requested offset, page and one extra
line before formatting source addresses; a dense search does not format every
per-file match merely to return a small global page.
Normal oversized-result persistence can provide an artifact for further reads.

Both searches stop at the configured search timeout (20 seconds by default).
Timeout/output-limit messages identify partial output; narrow the path or
pattern before retrying. Result order is unspecified, so pagination across
changing searches is not a stable snapshot or proof of exhaustive coverage.

glob includes hidden and ignored files. grep includes hidden files but respects
ordinary traversal ignores; an explicit path or positive glob can select
ignored content. Both exclude version-control metadata. A directory-qualified
glob is relative to `path`; absolute patterns and `..` traversal are rejected.

grep uses ripgrep regex syntax, not Emacs regex syntax. For example,
`^[(]defcustom` matches a literal opening parenthesis. Set `multiline=true` only
when the pattern needs to match across lines. Context controls apply to content
mode, not file lists or counts.
