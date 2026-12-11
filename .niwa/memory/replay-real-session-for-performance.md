---
name: "Profile representative session state and count real work"
description: "Match workload and session age, separate measurement overhead from stalls, and include only the deferred work required by the real workflow."
type: feedback
modified: 2026-12-11
---

# Profile representative session state and count real work

A fast replay is not evidence about a stall unless it exercises the relevant session state and production paths. On October 3, 2026, a detached-buffer replay omitted agent transcripts, archives, and published artifacts and missed expensive paths that a restored session copy reached, including archive reads and expanded audit rendering.

- For a session-specific stall, preserve relevant archives, agents, publications, expansion state, and in-progress work in an isolated copy. Do not replay into the live original. Match loaded code, compilation state, dependencies, and relevant configuration before comparing timings.
- For sustained-load profiling, vary the work as in real sessions and match the relevant accumulated state, not just peak concurrency. The user explicitly preferred spending time and tokens for a realistic, varied profile (December 10, 2026, session `2026-12-10T16-22-b29e973f5f6f`, turn 13). Fresh and historical aged sessions showed different lag at similar concurrency in that investigation (turns 13 and 15). That makes session age and accumulated state important controls; it does not isolate a cause or establish a minimum run length.
- Distinguish batch render time, graphical redisplay, and queued-input latency. Verify that both variants reach the target path. A synthetic fixture is useful for a narrow regression once that relationship is established; a full restored session is not needed for every benchmark.

## Account for the profiler and callback structure

Profile saves were observed to stall the measured Emacs during the December 10 runs (turns 13 and 15). Mark save intervals and exclude them when estimating workload-only stall rates. Report the exclusion and do not assume ongoing profiling adds no overhead when comparing with unprofiled telemetry.

When callbacks invoke the next pipeline step, their inclusive CPU totals overlap. For a breakdown, assign each sample once, for example to its deepest Niwa frame, and report samples that could not be attributed. Use inclusive stacks for call-path context, not as additive stage costs; a large ancestor frame does not establish that the ancestor's own work dominates. This was the attribution method used in the December 10 profile, not a claim that every sample can be uniquely explained. Keep instrumentation out of the user's live Emacs.

## Count deferred work without inventing redundant work

In the October 19, 2026 checkpoint comparison, a forced save made one variant do redundant work after it had already left the buffer clean. The corrected comparison counted an eventual checkpoint only when still needed and drained only pending saves.

When an optimization moves work into a later checkpoint, flush, or callback, include the work needed to reach the same completed outcome. Do not force redundant work just to make operation counts symmetric. State the completion condition and distinguish immediate-path improvement from end-to-end improvement. This is not a reason to add a checkpoint to every benchmark.

## Restoration can itself change the evidence

Observed October 19, 2026: test restoration using a stub backend changed persisted reasoning effort and chooser metadata and published repair state. Opening or restoring a session is not necessarily observational. Preserve a baseline and compare persisted content when checking for unintended changes. Do not assume a stub configuration is interchangeable with the user's configuration for operations that can republish state.

This is not standing permission to acquire leases, prune sessions, publish repairs, or alter live state. Use [the session documentation](docs/sessions.md) and relevant source and history for current restoration and persistence contracts, not commands or paths from old probes.
