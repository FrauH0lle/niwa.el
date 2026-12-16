# Identify fork points independently of turn numbers

Conversation variants relate through a stable fork-point identity attached to the settled assistant response, with the cumulative turn retained only as descriptive metadata. True in-place Rewind can discard a Source response and later reuse its turn number while child sessions survive, so turn-based lineage could otherwise reconnect detached Forks to an unrelated new response.

A root exchange has a separate identity reserved at admission. A citation
uses the session and this identity. The prompt index carries it through
compaction; a completion record binds it to the response's fork point.
Retry retains the exchange, not the failed answer's fork point. Neither
the display number nor a transcript filename participates in lookup.

## Decision history

Settlement alone identified an answer, not the prompt already published
before it or a reply continued across compaction. In the rewind fixture the
same stored locator returned “Failed.” and then “Passed.”. In an explicit
Claude retry the failed response's marker preceded the successful answer.
Reserving an exchange identity earlier and replacing the failed completion
keeps both citations and fork lineage unambiguous.
