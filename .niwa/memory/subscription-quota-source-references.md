---
name: "Subscription quota integration sources"
description: "Find official Codex, Claude SDK, and ACP usage references, and distinguish plan accounting from quota weighting."
type: reference
modified: 2026-12-08
---

# Subscription quota integration sources

The source investigation recorded **2026-10-07** reported no authenticated calls or live quota requests. Treat release-specific links as research anchors and consult the current contracts and installed versions.

## Codex

- [Official app-server account rate-limit documentation](https://learn.chatgpt.com/docs/app-server#6-rate-limits-chatgpt): starting point for subscription quota integration and the documented account rate-limit interface.
- [Official app-server token-usage documentation](https://learn.chatgpt.com/docs/app-server#7-token-usage-chatgpt): consult separately for account token activity; do not assume token activity is remaining subscription allowance.

## Claude SDK and ACP

- [Anthropic Help Center: Use the Claude Agent SDK with your Claude plan](https://support.claude.com/en/articles/15036540-use-the-claude-agent-sdk-with-your-claude-plan): look here for whether signed-in SDK and `claude -p` use draws from subscription limits. The December 8, 2026 journal reports that the article, then dated October 7, answered that accounting question but did not establish equal weighting. When comparing quota effects, distinguish five-hour from weekly results and compare the actual client baseline. The December 8 investigation sampled recorded Niwa client labels but ran no live quota test; Niwa's server-side weighting remains unknown.
- [Published Claude Agent SDK 0.3.287 declarations](https://unpkg.com/@anthropic-ai/claude-agent-sdk@0.3.287/sdk.d.ts): dated first-party source for the experimental structured usage interface, which the October 7 research reports can change or disappear.
- [Claude ACP adapter v0.86.0 command implementation](https://github.com/agentclientprotocol/claude-agent-acp/blob/v0.86.0/src/acp-agent.ts) and [usage renderer](https://github.com/agentclientprotocol/claude-agent-acp/blob/v0.86.0/src/usage-markdown.ts): dated implementation references for `/usage` handling and structured usage presentation. Check the installed agent's advertised commands rather than assuming this release's behavior.
- [Standard ACP UsageUpdate](https://agentclientprotocol.github.io/typescript-sdk/types/UsageUpdate.html): distinguishes the standard protocol contract from adapter-specific extensions.
- [Claude Code status-line documentation](https://code.claude.com/docs/en/statusline#available-data): passive status-line usage data and its availability conditions.
- [Claude platform Usage and Cost API](https://platform.claude.com/docs/en/manage-claude/usage-cost-api): organization API consumption and costs, not personal subscription quotas.

The October 7 research also examined `~/ccs`, whose README described a mirror of a source-map snapshot exposed on March 31, 2026, not an official current Anthropic repository. Neither this snapshot nor strings found in an installed build establish current wire behavior or backend quota weighting.
