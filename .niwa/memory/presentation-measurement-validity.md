---
name: "Verify real Emacs presentation and preserve rendering performance"
description: "Check stock and relevant configured Emacs in isolation, exercise what is actually visible, and protect rendering and CPU gains."
type: feedback
modified: 2026-12-11
---

# Verify real Emacs presentation and preserve rendering performance

**User constraint, October 13, 2026:** “We invested A LOT of work in reducing CPU recently and rendering work so this is not allowed to regress.” Apply this to view and rendering changes, including live tool rows and animation. Better presentation does not justify regressing rendering cost or CPU use.

## Check stock Emacs and the configuration at issue

Inspect appearance in a separate graphical `emacs -Q`. Check the relevant configured environment too when the claim concerns a particular theme, package, or setting. For child-frame borders, prefer colors derived from the active theme; the user asked for this on the composer, note frame, and share panel, not as a blanket ban on fixed colors. (November 19 floating-composer discussion, turns 25, 29, and 32; November 20 docked-composer discussion, turn 2.)

The user also required the window-operation fixes to work in vanilla Emacs, not depend on their configuration (December 11, 2026, session `2026-12-11T08-05-a3951bbfb570`, user message 4 as recorded in the inherited summary). Test the stock operation and, where relevant, the wrapper separately. In that case the user's Evil wrapper refused dedicated windows before reaching the native swap, while vanilla `windmove` swaps worked. Success at the native boundary did not establish success through the wrapper, nor did it justify implementing the package fix only in that wrapper.

**Never load or evaluate Niwa modules in the user's running Emacs; test in separate Emacs processes.** Keep instrumentation out of the live editor and any authorized observational checks bounded. A successful isolated test is not permission for subsequent live loading, and the historical one-off request to load code is not standing authorization. (November 13 implement-spec prompt, originally naming mevedel.)

## Exercise what actually renders

- Batch checks and HTML/CSS mockups do not establish Emacs appearance or graphical cost. The October 19 divider work missed inherited backgrounds and a strike-through extending to the window edge; the October 13 shimmer investigation found that batch Emacs used a glyph fallback instead of the graphical color frames. Use the graphical worktree workflow in [the development guide](docs/development.md). If fixture fontification is missing, check for a space-prefixed buffer name before copying `font-lock-face` to `face` (October 24 correction).
- A static capture can show appearance, not hover, frame timing, or sustained performance. For scrolling or point preservation, retain relevant chrome and realistic geometry and check both viewport and point across redisplay. The November 10 Emacs 31.1 investigation reproduced a viewport-first relocation only after retaining a static header; that mechanism did not establish the cause of the archived live exits.
- For native placement cost in a busy view, use many short independent tool calls with visible or expanded rows and confirm the target entries are present. The user corrected a probe in which a single long Bash call moved to the background panel and left zero native entries; a low placement count there did not measure placement under a busy visible view (December 10–11 runtime investigation, inherited user correction discussed in turn 23). Separately, the user corrected the assumption that the “Working ...” spinner was only occasionally visible: it stays visible during work, making per-tick cost relevant (turn 17). Do not confuse visible spinner activity with the presence of expanded tool rows.

## Validate presentation and timing conditions

A mapped frame, configure acknowledgement, or Wayland sync does not prove that the compositor presented a frame. In October 2026, desktop locking halted frame callbacks and made a graphical workload look nearly CPU-free; another confined stock probe mapped and synced without completing a callback when no render device was available. Even a frame callback or surface commit is not a pixel readback.

For unattended graphical measurements, isolate the presenting compositor from desktop locking, check lock and output state, warm the fixture, let native compilation settle, and account separately for Emacs, the compositor, and any Xwayland process. An earlier nested setup used `kwin_wayland --virtual --no-lockscreen`; check current support rather than assuming the historical invocation still applies. These controls do not imply a blanket device grant or a common cause for every missing callback. (October 12 lock/output observations and October 30 confined comparison, preserved from `presentation-measurement-harness.md`.)

For intermittent lag or allocation-sensitive redisplay, compare allocation and GC count or time alongside step latency. The November 23 graphical scroll investigation found modest step times, but adding bold weight to long overlay labels increased allocation and expanded labels caused more collections in the fixture. The fixture did not establish the share of live lag caused by those labels. Exercise the actual display state, change one factor at a time, and repeat before/after runs rather than claiming a regression from one outlier. This is not a requirement to benchmark every face edit or a rule against bold text.
