---
name: "User-first collaboration in Emacs and the browser"
description: "Support user-led, context-isolated work; keep Emacs interactions native and make the browser a usable alternative without redundant setup flows."
type: user
modified: 2026-12-13
---

## User-led collaboration and context isolation

User statements, 2026-11-08–09: the user mostly works agentically, as with Codex or Claude Code, and also wants a mode in which AI supports the user without taking over. For Emacs, marking text and sending it to the model with an instruction should feel like an editor-native gesture. Prefer an isolated request for marked code when adding it to the main chat would mix unrelated contexts.

On November 10 the user wanted Buddy notes to survive restart so requests need not be repeated. This is about Buddy, not disposable `work://shared/` notes. The user distinguished an agent autonomously creating and sending a note, which they saw little reason to do instead of acting in chat, from explicitly asking the agent to send one or more notes, which should remain possible.

## Make the interaction tangible on the intended surface

- **Emacs:** For buffer-based designs, the user wants a tangible Emacs Lisp prototype, such as a mockup buffer with overlays, notes, or nonfunctional commands. A web sketch alone does not let them judge that interaction. They liked the child-frame chat for the in-buffer workflow and note actions appearing on a key press or when point moves onto them; typing into the overlay must not accidentally trigger actions. This is not a requirement to use child frames everywhere. The user also allowed HTML artifacts as output; treating them as a supplement rather than a replacement for the requested Emacs prototype and `DESIGN.md` was the assistant's interpretation. (November 10–11, 2026; November 11 `segment-0001.chat.org`, turns 22–23.)
- **Browser:** The user sees the browser primarily as an alternative to Emacs, not as a separate product. A colleague in the hosted pilot will use only the browser; Emacs cannot be a required fallback for that workflow. The user is open to an onboarding screen if it improves the experience, but suggested letting users ask the AI to clone a repository and set up `AGENTS.md` rather than requiring a dedicated wizard. Treat that as an option, not a decision to remove explicit onboarding controls. The dedicated container, repository connection, and colleague's own subscription explain the browser-first goal; see the maintained backlog for the design and status. (December 12–13, sessions `2026-12-11T23-41-4c1207a4d2bd`, `segment-0004.chat.org`, turns 16–17, and `2026-12-13T09-02-401276b87637`, `segment-0001.chat.org`, turns 1–2.)

## Reuse notes and direct requests

In the December 12 diff-review discussion, the user saw anchored, model-writable notes as the natural starting point for code review: comments already fit notes, and “explain” could be a note action. That was the rationale for extending notes rather than starting with a parallel review surface. It does not settle detection, highlighting, or behavior in languages without tree-sitter. (Session `2026-12-12T11-54-1267dbdf1e45`, `segment-0001.chat.org`, turns 2–3.)

On November 13, the user rejected a dedicated `/buddy` command for turning chat context into notes because ordinary conversation can already express that request. “Re-ask” was similarly redundant in a note conversation. Prefer an existing tool or direct request when it conveys the action clearly; a command with a distinct interaction benefit can still be worthwhile. The user also explained that note conversations may need different presets or models for different workloads. (November 13 `segment-0003.chat.org`, turns 256–258 for model choice and “Re-ask.”)

## Note presentation

User feedback on November 13 (`segment-0003.chat.org`, turns 252 and 255): use theme-derived note colors, hide labels by default, wrap long note text, and prefer the old directive-style inline `M-m` action menu with keys below the overlay over a minibuffer `read-multiple-choice` menu. These are scoped note preferences; no exact palette or user/AI color swap was confirmed.

These preferences do not settle storage, activation, restart architecture, or a general “AI may speak unasked, acts only when you ask” rule.
