Send the query and any domain filters to DuckDuckGo.
Use `allowed_domains` or `blocked_domains`, not both; each covers the named hosts and their subdomains.
Returns up to ten distinct result URLs with titles and available snippets, not full pages.
Use `web-fetch` to read a result.
Two searches run at once; the 30-second timeout starts after queuing.
A bot challenge is an error, not an empty result; retry later.
