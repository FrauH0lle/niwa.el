---
name: "Test forge integrations in disposable playgrounds"
description: "Start live testing in the GitHub playground, then use the disposable SciCORE project for GitLab-specific checks rather than a work repository."
type: user
modified: 2026-12-14
---

For live Niwa forge integration tests, the user wants the disposable GitHub playground tried before SciCORE GitLab, to avoid accidentally changing work repositories. The GitHub playground is [`FrauH0lle/niwa-playground`](https://github.com/FrauH0lle/niwa-playground).

For GitLab-specific checks, the user created a [disposable SciCORE project](https://git.scicore.unibas.ch/idm/countrymodelling/dev-playground/niwa-playground) under the group playground because their account could not create projects in its personal namespace. They confirmed that **Settings → Access tokens** was available there on December 14, 2026. Treat this as a pointer to the intended test venue and a dated account observation, not a guarantee of current access or a claim about SciCORE accounts generally.

Apply this ordering especially to tests that post or change repository state. Playground success neither authorizes changes to work repositories nor verifies behavior or access on another forge. The earlier SciCORE HTTPS probe established reachability only, not authenticated project access. Recheck the target and current authorization before live writes, even in a playground.

**Sources:** User statement on test order in session `2026-12-11T23-41-4c1207a4d2bd`, `segment-0002.chat.org`, turn 8; turns 7 and 30 report the reachability probe and identify the original endpoints. User statements on the SciCORE account and project in session `2026-12-14T15-51-7ba38d944676`, `segment-0001.chat.org`, turns 2–3.
