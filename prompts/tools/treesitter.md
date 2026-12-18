Inspect syntax with the visiting buffer's first active tree-sitter parser, including unsaved edits.
An installed grammar alone does not provide a parser.
With no `line`, lookup uses the buffer's current point and ignores `column`.
Lines start at 1 and display columns at 0; tabs count at their displayed width.
Missing parsers, missing nodes and out-of-range positions are errors.

Node ranges are Emacs buffer positions, not line numbers.
A position lookup returns the node type, a text preview and optional details for up to nine ancestors and twenty direct children.
`whole_file=true` ignores the other options and shows depths 0–19 up to about 204,800 characters.
Even saved output omits deeper nodes and anything beyond that construction limit.
