---
name: "Use iPhone 13 mini Safari as the narrow viewer reference"
description: "Check the viewer around 375 × 629 CSS pixels, including vertical fit of sign-in dialogs, without treating emulation as a real-device check."
type: user
modified: 2026-11-29
---

# Use iPhone 13 mini Safari as the narrow viewer reference

The user tests the collaboration viewer on an iPhone 13 mini in Safari and considers it the reference small screen. The reported viewport was approximately 375 × 629 CSS pixels. Vertical space is a binding constraint; the user specifically found crowded sign-in popups hard to use. Earlier phone testing also exposed composer-row overflow and iOS text inflation.

For collaboration UI changes, inspect real rendered layouts near 375 × 629, at a wider phone size around 390 pixels, and at desktop width. Check the changed flow for vertical fit, horizontal overflow, and readable text. When changing sign-in, inspect the open dialog and its controls at narrow height, not just the page before it opens. Treat the dimensions as test targets rather than a guaranteed viewport. Label desktop WebKit or mobile emulation as such; it does not establish behavior in real iPhone Safari or the home-screen app.

Preserve an explicitly requested mockup approval phase. The October 15 task's mock-first request did not make that phase a standing requirement for every viewer fix.

**Sources:** User statement on 2026-11-29, session `2026-11-29T12-38-3dc10b84ee22`, `segment-0001.chat.org`, turn 1; October 15 viewer testing and design request, curated on 2026-10-19 from the earlier project memories `ui-mock-first-then-fix-everything.md` and `collab-relay-deployment.md`.
