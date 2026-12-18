Create, replace, edit, move or delete text files in one patch.
Use each path once, absolute or relative to the session working directory.

```text
*** Begin Patch
*** Add File: new-path
+new line
*** Update File: existing-path
@@
 unchanged context
-removed line
+replacement line
*** Delete File: obsolete-path
*** End Patch
```

Add creates missing parents and replaces the entire file if it exists.
An Add without `+` lines writes an empty file.
Delete removes the whole file; standalone directories are not supported.
Update hunks use whole lines in file order with enough context to match uniquely.
An unchanged hunk locates later hunks; include a change unless moving the file.
To move, follow `*** Update File: old-path` with `*** Move to: new-path`; this overwrites an existing destination.
See `niwa://docs/tools/applypatch.md` for anchors, repeated matches, multiple hunks and moves.

Outside Plan mode, resource and ordinary paths may share one atomic patch.
Use the file address in patch markers: `workspace://work/PATH`, `sessions://current/work/PATH`, `sessions://current/plans/PATH`, `memory://ROOT-KEY/PATH` or `artifact://ID/files/PATH`.
Read `artifact://ID/files` to list an HTML artifact's authored files; a remote patch changes only one artifact's current files at its origin.
Keep draft files separate from resources in Note conversations.

Standalone or sticky Plan mode without a private draft permits only session-owned `sessions://current/work/` and `sessions://current/plans/` descendants for every source and destination.
Shared, memory, ordinary, malformed, and root-only endpoints are denied before materialization.
A private Plan draft also allows a separate patch entirely inside the draft.
Requests carrying inherited Plan limits follow the same rule.
Managed snapshots and accepted archives are immutable.

Preserve user changes; unsaved buffer edits or a failed match block the whole patch.
After a mismatch, check current contents and resend all intended operations.
Only the result confirms what applied; revise user-rejected changes only on request.
