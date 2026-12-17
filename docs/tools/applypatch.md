# `apply-patch` matching and multi-file changes

The description contains the ordinary patch grammar and Plan-mode boundaries.
This manual explains disambiguation and less common operations.

Use the same name for a native call and a permitted live bridge call:
`(niwa-call-tool "apply-patch" :patch PATCH)`. A failed endpoint check rejects
the whole patch. Use the dedicated actions for tasks, notes and structured
artifacts, not patch hunks against their addresses.

## Ordinary update

Pass the patch as one string. Use Update for an existing file and Add only for a
new file; include the actual old content and unique context:

```text
apply-patch(patch="*** Begin Patch
*** Update File: config.py
@@
 API_HOST = 'localhost'
-MAX_RETRIES = 1
+MAX_RETRIES = 3
 TIMEOUT = 10
*** End Patch")
```

## Context, anchors, and repeated matches

An Update may contain multiple `@@` hunks, ordered top-to-bottom. Include enough
unchanged context to locate each change uniquely; three lines on either side
are often sufficient. Adjacent hunks should not repeat overlapping context.

Context and removal lines must contain **whole file lines**, not a prefix,
suffix, or middle fragment. For a long line, read and copy the complete line;
follow read's character continuation if it was truncated. The whitespace and
punctuation tolerances below do not enable substring editing.

When context matches multiple locations, enlarge the hunk or add one anchor:

- `@@ N` uses the line number of the hunk's first line in the most recent read.
  It only chooses among content-matching locations. A stale number does not
  reject an otherwise unique match and cannot force a content mismatch.
- `@@ context anchor` names a line above the hunk, or a prefix of that line,
  such as an enclosing definition. The hunk starts below the anchor. A hunk
  containing only additions inserts immediately after the matching anchor line.
  It does not let you replace part of the anchor line itself.

```text
apply-patch(patch="*** Begin Patch
*** Update File: src/config.py
@@ def load_config
-    data = json.load(open(path))
+    with open(path) as fh:
+        data = json.load(fh)
     return validate(data)
*** End Patch")
```

Each hunk takes at most one anchor and must contain at least one line. A hunk
made only of unchanged context is a locator: it changes nothing but positions
the hunks after it. An entire Update that changes nothing is rejected.

Matching first prefers exact contents, then tolerates trailing whitespace,
surrounding whitespace, and ASCII/typographic punctuation differences. Multiple
remaining matches are an error. Existing context lines are retained from the
file, not rewritten from the patch. Replacements inherit the corresponding
removed lines' endings; extra lines use the file's majority ending (LF on a
tie). Hunk order can disambiguate later matches.

## Adds, deletes, and moves

Add creates missing parent directories and requires a new target. To replace
an existing file, use an Update with the actual old contents. An Add must have
content; this grammar does not create an empty file or standalone directory.
Delete removes the whole file.

A move uses Update followed by Move to, with optional content hunks:

```text
*** Begin Patch
*** Update File: src/old.py
*** Move to: src/new.py
@@
-NAME = 'old'
+NAME = 'new'
*** End Patch
```

The source and destination form one indivisible operation. Related operations
can share one proposal; keep unrelated changes separate. Working-file descendants
and explicit `memory://ROOT-KEY/RELATIVE-PATH` targets may mix with ordinary paths
outside Plan mode. Bare, root-only, and union addresses are invalid targets;
other resource families are read-only.
Use `sessions://current/plans/draft.md` for an editable draft. Managed snapshots
and accepted archives cannot be patched, even as move destinations.
Standalone/sticky Plan mode permits only session-owned `sessions://current/work/`
and `sessions://current/plans/` descendants for
every source and destination. `workspace://work/...`, memory, and ordinary paths do
not receive that exception. Note conversations use the same Plan boundary.

## Validation and application

An ambiguous/missing match, invalid grammar, existing Add target, or unsaved
buffer edits produces an error rather than a guessed edit. Inspect current
contents and correct the cause. A valid patch applies directly as one
transaction. Use the settled result to confirm application.

File transactions validate and synchronize the visiting base buffer, even when
file lookup finds an indirect child. Selecting an indirect editing buffer does
not bypass unsaved-edit or read-only protection on its base.

Mismatch diagnostics identify the operation and hunk. A **patch line** counts
from `*** Begin Patch` and identifies the hunk's `@@` marker, or its first
content line when there is no marker; it is not a file line. A **file line**
hint refers to the original file before any proposed changes. When an unmatched
context/removal line is a substring of exactly one file line, the error names
that candidate and suggests a read. The excerpt is shortened and escaped;
neither the excerpt nor the candidate hint changes matching. Multiple candidates,
sequence failures, and missing anchors do not produce a guessed file location.

A matching failure rejects the entire proposal **before applying any operation**.
Correct it and resend all operations still intended, or split the complete change
into separate calls. Sending only the failing operation does not apply the other
operations from the rejected proposal.

Local HTML files at `artifact://ID/files/PATH` use ordinary local review,
unsaved-buffer and transaction checks. Use exact addresses from the file list;
encode literal wildcard characters. Neither structured content nor the file
collection itself is a patch target. Plan excludes artifact edits.

## Remote artifact files

A remote HTML artifact attached to the workspace keeps its files at its origin,
in another niwa. Its files are patched at `artifact://ID/files/PATH`, PATH
being relative to the artifact's directory; Read `artifact://ID/files` to list
them, with the primary file marked, and `artifact://ID/files/PATH` to read one.
They are never local paths, and one patch changes the files of one remote
artifact and nothing else.

The patch applies to each file's current content at the origin, read when the
patch is applied, and writes every result back at once, only if no file
changed since that read. Add only creates a file; Delete and Move remove the
file you read. When the origin reports that a file changed in the meantime,
the patch is applied once more to the new content: hunks that still match land
there, and hunks that no longer match fail as for a local file. A refusal
leaves nothing applied. The origin refuses a view-only link's writes and
deleting the artifact's primary file.
