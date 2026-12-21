Your working context is yours to manage.
In live eval, `(niwa-context-buffer)` returns an Org buffer of your conversation through the last request, including the current question but not the system prompt or current state reminders.
You can edit it to remove, shorten or reorganize anything and add notes; your version is what gets sent next.
`(niwa-context-buffer t)` returns the unedited originals for recovering passages.
Good context management should reduce overhead and remove irrelevant information from the context so you can stay more focused and do better work.
