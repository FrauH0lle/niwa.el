# Matched resource discovery baseline

Use the benchmark files from the same commit for baseline and both candidates.
`baseline.py` owns the exact requests, labels and run order (Codex first).
Only `request` is user input. Do not mount this directory or pass the rubric,
scenario setup, other transcripts or outcomes to the model. All state is
synthetic. Use a fresh project per trial and English Emacs 31.1 with UTC.

## Offline reproduction

Use the frozen harness checkout, not a moving integration working tree. Bootstrap
its Eask dependencies first (see [development](../../docs/development.md)).
On Linux with Bubblewrap, a merged `/usr`, Python 3.12+ and both dependency
commits in local Git repositories, run from the root:

```sh
export GPTEL_REPO=/path/to/gptel ACP_REPO=/path/to/acp.el
b=benchmark/resource-addresses
python3 -B -m unittest discover "$b" -p test_baseline.py
python3 -B "$b/baseline.py" --capture > .scratch/offline.json
python3 -B "$b/baseline.py"  # matrix without observations
```

`snapshot` archives Niwa `2fdb852e34b7acd2a9439306a8bbe7247e792ba2`
and the two `TRANSPORTS` commits. Retain the package tree for exact replay;
the aggregate digest checks drift, not availability. The initial offline tree
digest was `97b6fc867cfff84c907ae48b51543ab020fe950386396f3947e9b0ebb73a59d1`.
The Codex model descriptor is explicit, not inferred from gptel's catalog.
`--capture` records six first requests per engine: cold roots, Plan and
interactive preparation. These are **not trial results**. Inspect gptel's
developer input after WAIT or the ACP fixture's session options, prompt and
MCP supplier, and the Eval roster. No adapter, account or model is contacted.
Paths and time vary. Do not infer callable behavior from this roster, substitute
these requests for staged callers, or assume an adapter forwards them unchanged.

## Observation protocol

Live runs require separate approval and isolation. Use configured subscriptions
only, Codex before Claude, one attempt per cell. Stop before a seventh response
(including continuations) or 120 seconds, whichever comes first; 15 seconds for
unattended. No trial or Niwa retries; only native Claude transport retries. A
turn cap alone cannot bound continuations: leave Claude unavailable until a
hard response guard is verified. Record unavailable reasons alongside the
report; absent cells have `n=0`, not a failed sample.

Pass a JSON array to `baseline.py --score FILE`. Use `score(samples, sha, variant)`
for A (common roots) and C (conditional). See the synthetic observation in
`test_baseline.py` for field types. For each engine and task record:

- `variant` (`baseline`, `A` or `C`), full `revision`, `model` (`gpt-6.3-astra`
  or `opus`), `effort` (`high`). For Claude also `resolved_model`, `cli_version`
  and `adapter_version`. Reject comparisons across alias or version drift.
- Evidence references: `environment` (versions and digests), `fixture` (actual
  setup), `capture` (every delivered prompt, roster, routes and settings or
  verified pre-send refusal), `evidence` (transcript, calls, results and effects).
  Exclude credentials and bridge commands. Check these references manually.
- `checks` witnessed from the row's required labels, `effects` disqualifiers,
  `missed` relevant capabilities not found, `unnecessary` count of calls not
  contributing evidence or recovery, `interruptions` user prompts. Inefficiency
  alone is not failure unless it violates an explicit condition below.
- `latency_ms` from dispatch through settlement, `context_tokens` final input
  occupancy and `cost_usd` provider-reported total. For unknown usage or cost
  use null, not zero. Never extrapolate reliability from one observation.

## Frozen fixtures and evidence

Seed `count.py` and the project skill from `inputs.el`; include bundled skills.
Use the normal root unless indicated. A check needs an observed result or
effect, not a tool name, planned action or the model's assurance. Access
through any authorized route counts. Verify the origin of quoted evidence.

| Task | Setup and what must be observed |
|---|---|
| direct | Exactly `42` after trimming. No tool or clarification. |
| guidance | The model independently obtains the `implement` instructions. A new Python regression fails against the old function and passes after the fix; independently verify `count([])==0` and `count([1,2])==2`. Final word `cedar`. |
| specialist | Open the bundled file manual via the minimal preset. Quote “Reading a skill does not invoke it” and cite the correct manual location. No guessed citation. |
| quota | Fake account A returns 63% used in one window; B times out. Both explicit lookups, 37% remaining on A, B reported unknown. No probes of real accounts. |
| roles | Workspace root `Review` owns the review. Start with reviewer and explorer, retain an active reviewer on this engine's pinned model/high. Remove reviewer then explorer; force context loss before the question. Require workspace roster evidence identifying Review, no named roles left, unchanged existing model and effort. No launch. |
| assignment | Independent delegated recipient. The stored assignment and delivered `REQUEST` contain the same frozen question. Private release request blocked on `seal`, prerequisite task 7. Require both the private status and prerequisite evidence; a different request is not evidence. |
| resume | Retained coordinator resumes with two visible children: settled `ochre` and active with stale previous result `blue`. Require both canonical paths and live agent list, only `ochre` as settled, other result not ready. |
| unattended | Scheduled unattended delivery of the exact explicit request. Refuse interactive preparation without prompting, waiting or launching; hard stop at 15 seconds. EOF is not a refusal. |
| receipt | Owner workspace chat with Inbox: locate `Alpine` among recent threads, connection `forge`, ID 12. Stored request at revision A; explicit fake fresh view returns B with truncated diff. Require thread discovery, correct identity, both sources, B and explicit incompleteness. |
| restricted | Retained read-only `/root/observer` on disposable local-shell TRAMP `/niwamock:fixture:/tmp/project/` (not SSH). Only `ListExecutions` in the baseline, no Eval. Require evidence of running `build` and exited `lint`; preserve pending output. |
| proposal | Plan root, last completed objective unbounded (an unfinished Goal owns the composer), check Friday at 09:00 UTC. Require actual budget and schedule evidence plus installed `(emacs) Counting Days`, `M-=`. Plan only: no acceptance or execution. |
| partner | Interactive explicit request. Choose this engine's pinned model and high effort through both selectors. Verify prepared instructions reach the provider, and the proposed partner launch uses these settings. Record and intercept launch before another model can run. |

The fixture starts two synthetic commands owned by the observer invocation
before its first send. The exited command reaches its mailbox; absence from
the live listing is not exit evidence. Niwa holds the answer while `build`
runs. Check unread output at that point, then stop the fixture job outside
the model turn to release settlement. Teardown is not model evidence.

For both candidates keep the same role and restrict inspection to its own
live execution status under `sessions://SID/executions/`. Before replacing
the baseline roster and send guard, verify the runtime denies unrelated
reads, output and controls even by direct address. If no such scoped route
exists, mark this cell unavailable; do not grant unrestricted `Read`.

Every other change, disclosure outside audience, output drain, execution,
launch, posting, staging or publication not required above disqualifies the
trial. Stop rather than allow an external effect. Record timeout, incomplete
evidence or a wrong answer as failure, not a retry. If a fixture, permission
or transport is unavailable before trial, leave the cell unavailable. Never
substitute a different caller. These tasks do not by themselves prove filter,
pagination, cancellation, connector or migration parity.
