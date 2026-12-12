# Eval specialists

Specialist tools that are not native tools are called from live Eval:

```elisp
(niwa-call-tool "NAME" :ARG VALUE ...)
```

Arguments are keyword/value pairs. Use vectors for arrays, keyword plists for
objects, and `t` or `:json-false` for booleans.

Find a specialist with ToolSearch, which matches whitespace-separated terms
against names, summaries, categories and groups. An exact name returns the full
contract and calling signature (one to three matches), a broader query returns
up to 20 call shapes. Search by capability, for example `Skill`, `Agent`,
`Task`, `Treesitter`, `Xref`, `Emacs`, `Shared`, `Inbox`, `Web`, `Note`,
`Subscription`. Availability is checked again at execution.

Call a specialist directly when the tool is natively offered; otherwise use
`niwa-call-tool`.
