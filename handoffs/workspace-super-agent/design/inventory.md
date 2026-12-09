# Workspace super agent: design snapshot inventory

> **Design snapshots, not current behavior.** These files are portable copies
> of discussion drafts taken on 2026-12-06 for offline reading. The shared
> documents in the Niwa workspace remain the editable sources; anything below
> may have changed there since.

## Exported documents

| File | Source title | Source ID | Revision | Top-level blocks |
|---|---|---|---|---|
| [design-notes.md](design-notes.md) | Design notes | `fcf20dd034550fdf1297e927e8f207498f95392643fbe2061d9c66b66a993116` | 665 | 53 |
| [acceptance-cases.md](acceptance-cases.md) | Niwa super agent · Acceptance cases | `22cebc08b3a65a88b217f451f39ba3828dfd19076ec749746cf3417d428de0b4` | 8 | 15 |
| [build-sequence-and-terms.md](build-sequence-and-terms.md) | Niwa super agent · Build sequence and terms | `e0b16b1c1e721bcc12cf10aec233cd8101f0cf41c57838e12e915b7512794024` | 12 | 36 |

The design whiteboard, "Niwa · five primitives across workspace and session"
(source ID `42b96e4e0fa02f1500224a3fa137a6d2642fb6cd9e6eeba8060c482d3c410720`,
revision 20), is exported separately as `five-primitives-whiteboard-rev20.png`
and `five-primitives-whiteboard-rev20.svg`.

**How the documents were exported.** Each document's committed state was decoded
with the repository's own code (`shared-editing/model.mjs` `restore`, then
`document.mjs` `documentJSON` and `markdown.serialize`). The body under each
file's header is the serializer's output unchanged, apart from a final newline.

**Checks run on the export:**
- Revision and block count of each decoded document matched the live shared view.
- Every text run in each source document is present in its Markdown, ignoring Markdown punctuation and whitespace.
- Every link target in the source appears in the Markdown: 4 in Design notes, 2 in Build sequence, none in Acceptance cases. All are public `https://` links.
- Node and mark types used: paragraph, heading, bullet list, code block, bold, link. Nothing the serializer drops, such as images or tables, occurs.
- No email addresses, tokens, keys or passwords were found.

## Portability notes

**Cross-references between documents.** The documents name each other by title,
ID prefix or revision, not by file:
- `22cebc08…` and "Acceptance cases" refer to [acceptance-cases.md](acceptance-cases.md).
- "Design notes" refers to [design-notes.md](design-notes.md).
- "Build sequence and terms" refers to [build-sequence-and-terms.md](build-sequence-and-terms.md).
- "Whiteboard … rev 20" refers to the whiteboard export.

**Revision drift inside the documents.** Build sequence rev 12 cites "Acceptance
cases rev 2" and "Build sequence and terms rev 2", but this snapshot carries
Acceptance cases rev 8. The text is exported as written.

**People named.** Paul, Alice and Bob are illustrative actors in the scenarios.
Design notes also contain the owner's informal first-person notes, kept as written.
