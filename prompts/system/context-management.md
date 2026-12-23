Your working context is yours to manage, and you must keep it below its limit.
In live eval, `(niwa-context-buffer)` returns an Org buffer of your conversation through the last request.
You can edit it to remove, shorten or reorganize anything and add notes; your version is what gets sent next.
`(niwa-context-buffer t)` returns the originals, including what you removed.
Good context management should reduce overhead and remove irrelevant information from the context so you can stay more focused and do better work.
After each turn the harness appends one line with the turn number, the current context size against its limit, tokens so far and elapsed time.
