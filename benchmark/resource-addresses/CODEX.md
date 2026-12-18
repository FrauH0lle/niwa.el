# Codex trial boundary

Follow [BASELINE.md](BASELINE.md) for frozen inputs, environment, approvals
and scoring. From this directory with both dependency repositories exported:

```sh
python3 -B -m unittest -v test_codex.Offline.test_preflight  # all 12 callers
python3 -B -m unittest -v test_codex                       # includes preflight
```

Both commands use disposable ledgers and fake responses, not accounts. The
adapter test substitutes a fake token reader and curl inside a networkless
namespace. A pass establishes neither subscription readiness nor task success.

Only the coordinator may run `codex.run(task, variant, revision, authorize=...)`
in a dedicated process, once for an individually approved cell. The exact
string `gptel:<variant>:<task>:<full-commit>` checks for a mix-up; it is not
permission. Use one primary checkout and its linked worktrees. Never delete,
replace or retry a reservation, even if empty or stopped before dispatch.
The private `.scratch/resource-addresses/trials/gptel-<variant>-<task>` file
in the primary checkout is both reservation and JSON-lines evidence. Run from
a clean checkout: `harness_commit` records its HEAD separately from the runtime
`revision`. The environment record reports the preset selected in that runtime:
the frozen baseline keeps its original presets; runtimes with Standard use
`niwa-standard` for interactive fixtures and `niwa-minimal` for the specialist.
The restricted fixture still exposes only `ListExecutions`. Do not publish raw records.

```text
Networkless worker       Host driver                Provider-only batch Emacs
Niwa after WAIT    →     validate, record, cap  →   native gptel OAuth + curl
gptel parser       ←     check completed SSE    ←   successful body, no headers
```

The host runs no model code. The provider alone has host reads and network;
no user init, Niwa, model tools, login, refresh, redirect or retry. It uses
the pinned subscription backend's stock header plus one new random session
UUID per trial, matching the configured wrapper's structure. No credential,
user identifier or provider header crosses into the worker or evidence.
The driver buffers each response and matches calls by output index against
the completed output before native parsing. It retains only the type of each
reasoning item in request evidence, not its encrypted replay data. Latency
includes isolated startup and transport overhead, not guidance replay.

The sandbox limits authority, not the truth of worker observations. Eval
can inspect or change the in-memory fixture. Reject such trials, unexpected
callers and discrepancies between requests, tool results and transcript.
Inspect guidance source and diagnostics: fresh sandboxes repeat top-level
assertions, `unittest` cases and simple `test_` functions in root and `tests/`
Python files against both implementations, then check the two counts.
A crash, unrelated assertion or missing test is not regression evidence.
