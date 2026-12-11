---
name: "Keep runtime changes seamless for Emacs users"
description: "Preserve the one-package Emacs experience and central session control when evaluating runtime extraction or workers."
type: user
modified: 2026-12-11
---

# Keep runtime changes seamless for Emacs users

When evaluating an extraction or replacement of Niwa's runtime, preserve full Emacs integration: “you install the emacs package and you're done.” That experience should cover interactive laptop use and `emacs --daemon` on a server, including collaboration and whiteboards. A process split may be an implementation detail; it should not turn into a separate setup or workflow the user has to manage.

The user values being able to see, pause, and steer other sessions from one Emacs. Treat that control as an acceptance criterion if execution moves to workers. **If using worker Emacsen**, the user prefers grouping multiple agents per worker to limit memory overhead rather than assuming one Emacs per agent.

Measure the real bottleneck before selecting an architecture; the user explicitly corrected the assumption that the always-on component must be the limiting factor. These criteria do not select a worker architecture, pool size, transport, or state-ownership model.

**Source:** User statements in the December 10, 2026 runtime discussion, session `2026-12-10T16-22-b29e973f5f6f`, turns 4, 7, and 9. The pool size discussed there was a model proposal, not a user preference.
