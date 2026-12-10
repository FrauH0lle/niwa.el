Retrieve full specialist tool contracts for live Eval, or find a tool by capability.

Use when argument semantics exceed the listing, an error lacks recovery guidance,
or a needed capability is omitted. Otherwise call the listed shape with `niwa-call-tool` in live Eval.

- `query` matches any whitespace-separated term, case-insensitively, against
  names, summaries, categories and groups. An exact name selects only that name for its term.
- One to three matches return every complete contract and calling signature.
- Broader matches return up to 20 call shapes with summaries. Search one or two
  exact names to get their contracts. Search never changes the native tool list.
- Call the specialist through `niwa-call-tool` in live Eval, or call it
  directly if its native schema is offered. Availability is checked again at execution.
