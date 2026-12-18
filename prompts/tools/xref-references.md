Find references to an exact identifier using an existing file for xref context.
The backend determines which files contribute `file:line: summary` results.
Emacs Lisp searches project files or, without a recognized project, the file's directory.
It matches symbol boundaries in text, including comments and strings.
Only Emacs Lisp reference search supports remote workspaces.
