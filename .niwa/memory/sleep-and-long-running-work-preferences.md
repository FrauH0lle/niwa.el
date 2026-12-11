---
name: "Protect long-running work with explicit opt-in controls"
description: "Separate enablement from command settings, keep shared hosts reachable, and do not treat silence or elapsed time alone as refusal."
type: user
modified: 2026-12-10
---

# Protect long-running work with explicit opt-in controls

User statements and corrections, October 15, 2026:

- **Command-backed optional features:** Use separate `defcustom`s for the enable switch and the command it runs, with enablement off by default. Sleep inhibition was the motivating example. Setting a command should not itself enable the feature.
- **Sleep inhibition:** Block sleep, not display blanking or locking, and show active reasons. Protect running commands and remote reachability. The user may start a whiteboard share on the desktop, continue from a laptop, and step away for about 30 minutes; current guest presence alone does not capture the need for the desktop to stay reachable.
- **Permission requests:** Unanswered requests should wait indefinitely by default. If an absence timeout is offered, make it opt-in through a `defcustom`, off by default. If enabled, the user preferred 30–60 minutes to five. The concern was prolonged sleep inhibition, not interpreting silence as refusal.
- **Command duration:** Legitimate commands, including the project’s tests, can take 20 minutes. Duration alone does not justify termination. The harness, not the model, should enforce Bash timeouts where configured.

Before adding automatic termination or safeguards against indefinite sleep inhibition, distinguish a plausible risk from measured frequency. The conversation did not measure how often abandoned commands held inhibition and did not establish that a default execution timeout exists.
