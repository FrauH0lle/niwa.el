---
name: "Verify Emacs presentation in isolation, in stock and relevant configurations"
description: "Check stock appearance in graphical emacs -Q, prefer theme-derived child-frame borders, and use presentation evidence matched to the claim."
type: feedback
modified: 2026-11-29
---

# Verify Emacs presentation in isolation, in stock and relevant configurations

## Check both stock appearance and the configuration at issue

The user wants Niwa to look good in vanilla Emacs. For appearance changes, inspect the actual view in a separate graphical `emacs -Q` process. Also check the relevant configured environment if the claim concerns a particular theme, package, or setting. On child frames, prefer border colors derived from the active theme rather than fixed colors such as teal. This preference covered the composer, note frame, and share panel; it is not a blanket ban on fixed colors elsewhere.

**Never load or evaluate Niwa modules in the user's running Emacs; test in separate Emacs processes.** Loading a worktree module live can replace code used by other sessions. A successful isolated test is not permission to load it live afterward. The historical request to load code in turn 248 was a one-off, not standing authorization. Keep instrumentation out of the live editor and any authorized observational checks bounded.

**User sources:** November 20 docked-composer discussion, turn 2 (stock appearance); November 19 floating-composer discussion, turns 25, 29, and 32 (theme-derived borders); November 13 implement-spec prompt (the live-editor prohibition, originally naming mevedel).

## Use evidence that matches the claim

- Batch checks and HTML/CSS mockups do not establish Emacs appearance. In the October 19 divider work they missed inherited row backgrounds and a strike-through extending to the window edge. Use the graphical worktree workflow in [the development guide](docs/development.md). For missing fixture fontification, check whether the buffer name starts with a space before copying `font-lock-face` to `face`; renaming the fixture was the October 24 correction.
- A static capture can establish appearance, not hover response, frame timing, or sustained performance. For native scrolling or point preservation, retain relevant header or tab chrome and realistic viewport geometry, and check both viewport and point across redisplay. In an Emacs 31.1 investigation on November 10, a stripped fixture missed viewport-first point relocation that a static header made reproducible. That isolated mechanism did not establish the cause of the archived live composer exits.
- A mapped frame, configure acknowledgement, or Wayland sync is not proof that the compositor presented anything. In October 2026, a locked desktop stopped frame callbacks and made a graphical workload look almost CPU-free; a separate confined stock Emacs probe could map and sync without completing a frame callback when no render device was available. Establish that frames are being presented before interpreting latency, CPU figures, or failures. Even a frame callback or surface commit is not a pixel readback.

## Keep the measurement representative

For unattended measurements, use a presenting compositor isolated from desktop locking. The recorded nested KWin setup used `kwin_wayland --virtual --no-lockscreen`; check current support rather than assuming the historical invocation still applies. Check lock/output state and completed presentation appropriate to the claim. Warm the fixture, let native compilation settle, and account for Emacs, the nested compositor, and any Xwayland process separately. These controls do not imply a blanket device grant or a single explanation for every missing callback.

**Measurement sources:** October 12 lock/output observations and October 30 confined/unconfined comparison, preserved in the earlier project memory `presentation-measurement-harness.md`; November 10 native geometry investigation. The command and timings are historical evidence, not current guarantees.
