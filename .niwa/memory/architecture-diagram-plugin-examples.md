---
name: "Keep plugin examples out of architecture diagram labels"
description: "Label components by role and put optional plugin examples in a companion chart so they do not look required."
type: feedback
modified: 2026-12-03
---

# Keep plugin examples out of architecture diagram labels

When a diagram explains a pluggable architecture, label each component by its role, such as **Workspace Inbox**. Put component details and examples such as Slack or GitHub in a companion chart beside the diagram. Describe shared behavior such as event admission in terms of plugins, not as special rules for the example integrations. This keeps readers from mistaking an example for a required dependency or a built-in path.

Use concrete names when the subject is a particular deployment or plugin, rather than the shared architecture. This feedback governs presentation; it does not approve any particular integration or routing design.

**Source:** User feedback in the December 2, 2026 Niwa whiteboard discussion, session `2026-12-02T15-51-ce9febd1ead6`, `segment-0001.chat.org`, turns 8 and 11.
