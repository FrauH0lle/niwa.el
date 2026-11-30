# Subscription terms for always-on niwa

Research for always-on ticket 03 (subscription terms): unattended runs and
distinct owners' hosts on one server. Each owner uses only their own account.
This is a reading of vendor text, not legal advice or vendor approval.

Public primary sources retrieved **2026-11-30** (UTC, environment date). Web
fetches may be cached or region-specific. Undated docs and relative Help Center
timestamps identify snapshots, not pinned releases. No signed-in tests ran.

## Decision at a glance

| Scenario | Claude Pro/Max | ChatGPT Codex |
| --- | --- | --- |
| Owner's timer on their server | Native Claude Code scripts with subscription auth are documented. | Native desktop scheduling; API key by default for headless jobs, with a trusted private CI/CD managed-auth path. |
| Forge/service event starts an owner assignment | Native Channels, cloud tasks and the GitHub Action document event routes, not blanket permission for a custom dispatcher. | Use API credentials for the custom dispatcher. Work events are a separate feature; managed-auth CI excludes public/open-source repos. |
| Isolated hosts with individual accounts on the same server and IP | No dedicated machine/IP rule found; separate credentials and distinguish personal CLI use from product hosting. | No such rule found for native Codex; SIWC has distinct user-control and token-storage requirements. |

## Anthropic: Claude Pro/Max and Claude Code

The [Legal Center][a-legal] lists Consumer Terms for individual Claude Code.
Both [EEA/Swiss][a-eu-pdf] and [PBC][a-pbc] versions are **effective 2025-10-08**.
The fetched web terms were EEA/Swiss: §11 says “you will not use our Services
for any commercial or business purposes” despite [plan help][a-plan] saying
“at work and at home”. The PBC PDF does not have that non-commercial clause.

- [§2, Your Anthropic Account][a-account] bars sharing credentials or making
  “your Account available to anyone else” (both PDFs, p. 2). §4 calls for
  independently confirming outputs/actions before relying on them.
- [§3 item 7][a-auto] (both PDFs, p. 3) prohibits access “through automated or
  non-human means” except “via an Anthropic API Key or where we otherwise
  explicitly permit it”. It does not specify cron, webhooks, or server owners.
- The [Usage Policy][a-aup] ([PDF][a-aup-pdf], **effective 2026-11-12**, p. 11)
  prohibits “Resell, proxy, or otherwise provide access to Claude through
  unauthorized means, including services that route requests through consumer
  subscriptions or misrepresent the product or client being used”. Its agentic
  guidelines hold users responsible for tool actions (p. 17); high-risk uses
  have separate review/disclosure requirements.

**Documented owner automation (product guidance).**

- [Authentication: long-lived token][a-auth] expressly says “For CI pipelines,
  scripts, or other environments where interactive browser login isn't
  available” and documents `claude setup-token` as a one-year OAuth token
  authenticating the owner's subscription (including Pro/Max), not an API
  key. [Headless mode][a-headless] documents `claude -p` for scripts and an
  unattended example: evidence for owner-only scripting with the native
  binary, not just token functionality. `--bare` never reads OAuth; use a
  Console API key/key helper or supported provider credentials there.
- [Local `/loop`][a-loop] runs inside a running session (including a background
  session), and [Desktop scheduling][a-desktop] runs on the owner's machine.
  [Cloud scheduled tasks][a-routines], formerly routines, are in research
  preview on Pro/Max and other plans: they run “on a schedule, on API calls,
  or on GitHub events” and use [subscription limits][a-routine-usage]. Calling
  that task-trigger API is not calling Claude's model API with a plan token.
- [Channels][a-channels] (research preview) can “push messages, alerts, and
  webhooks into your Claude Code session” using claude.ai or Console API auth;
  only an open session receives them. [Anthropic's GitHub Action][a-actions]
  documents Pro/Max OAuth for [scheduled or GitHub event automation][a-action-schedule],
  subject to actor checks. Neither feature authorizes arbitrary source triggers
  in an unrelated integration.

**SDK, credentials, and billing.** [Claude Code Legal and compliance][a-cc]
describes OAuth for “ordinary use of Claude Code and other native Anthropic
applications”; developers building products/services should use API-key or
supported cloud-provider auth. It says third-party developers may not offer
Claude.ai login in their apps, route requests through plan credentials “on
behalf of their users,” or “collect, store, or intermediate Claude.ai
credentials or session tokens”. The [Agent SDK docs][a-sdk] require prior
approval for third-party products offering claude.ai login or plan rate limits;
its license section points to Commercial Terms. [Product embedding][a-host]
normally requires Commercial Terms: “Claude Code must be installed and run as
published by Anthropic,” and “Each end user must authenticate with their own
Anthropic API key, Claude subscription plan credentials, or 3P inference
provider credential”. Usage is billed directly under the user's agreement;
this route is not permission for the host to handle their login or tokens.

The [Agent SDK Help article][a-sdk-help] says the **2026-06-15** change was
paused. Its **2026-10-07** update says, “when you’re signed in with your Claude
plan, the Claude Agent SDK and claude -p still draw from your subscription
limits.” That confirms personal billing, not third-party permission. Max (not
Pro) can claim [monthly Console API credits][a-credits] (listed $100 for Max)
for SDK/`claude -p` under a linked Console API key; they don't cover interactive
Claude Code or runs launched by its GitHub Action, IDE or desktop app.
[Commercial Terms][a-commercial] (listed **2025-06-17**) govern Console keys;
§§A.1 and D allow powering apps subject to policy, not unapproved resale.

## OpenAI: ChatGPT plans and Codex

[Codex plan help][o-plan] documents ChatGPT sign-in and plan limits. The
[Europe Terms][o-eu] (EEA, Swiss and UK residents) show no effective date,
but link the [prior 2025-04-29 version][o-eu-prev]. [Rest-of-world Terms][o-row]
are **effective 2026-01-01**. Both Registration clauses say “You may not share
your account credentials or make your account available to anyone else”.

[Using our Services (Europe)][o-eu-extract] bars “Automatically or
programmatically extracting data or Output”; [ROW][o-row-extract] uses
“Automatically or programmatically extract data or Output”. Both prohibit
limit/safeguard circumvention. **Silence:** neither bans all scripted *input*,
nor expressly defines when capturing a Codex result through a supported
interface becomes extraction. The [Service Terms][o-service] shown without a
date have no blanket Codex extraction exception in §4; §14(b) calls for
“oversight appropriate to the task and its potential consequences”. The
[Usage Policies][o-aup] (**effective 2026-11-20**, update announced 2026-10-21)
bar high-stakes automation without human review and require “prior review and
approval” for direct model intermediaries, not merely an AI-powered feature.

**Documented owner automation.** [Authentication][o-auth] supports ChatGPT
sign-in on headless devices and says “Use API key authentication for
programmatic Codex CLI workflows, such as CI/CD jobs.” [Non-interactive
mode][o-exec] documents scheduled jobs, piped final results and JSONL, and says
“codex exec reuses saved CLI authentication by default.” Its [advanced CI/CD
guide][o-ci] explicitly describes a scheduled self-hosted runner using Codex's
managed ChatGPT login, for trusted private automation where needed, and says
“Do not use this workflow for public or open-source repositories.” That route
is stronger evidence than login success for owner-only private scripts; it is
not a blanket exemption for harvesting, an SDK service, or the public niwa.el
Dependabot pilot. The [desktop feature][o-tasks] says “Scheduled tasks run
unattended” and requires the app and machine to be running for local work.
[ChatGPT Work event tasks][o-events] handle supported GitHub, Gmail and Slack
events on eligible Plus/Pro and other plans, not through the desktop or CLI.

**SDK and third-party sign-in.** The [Codex SDK][o-sdk] documents CI, TypeScript
and Python, and the [App Server auth reference][o-app-server] documents managed
ChatGPT login, API keys and an experimental external-token mode. `CODEX_API_KEY`
is documented for `exec` and the TypeScript SDK; its use bills API rates, not
ChatGPT allowance. SDK and app-server capabilities do not settle the extraction
clause or authorize reusing native login tokens in an arbitrary product.

The optional [Sign in with ChatGPT (SIWC)][o-siwc-help] plan scope is separate.
[SIWC Terms §3.1][o-siwc] (**effective 2026-11-04**) provide for “expressly
authorized automations or background processes”, with express consent before
background use and a “remote runtime only that user controls.” They also say
“Another user’s activity must not trigger requests to the authenticated user’s
account.” Do not assume that covers a third party's forge event. For API use the
[Services Agreement][o-api] (**effective 2026-01-01**) permits API-backed apps
(§2.2); §3 restricts credential sharing and key transfer to third parties.

## Several owners' hosts on one server

**Text:** [Claude dev containers][a-containers] support Claude sign-in in
containers, including on a cloud host. [Codex headless auth][o-auth] documents
remote machines and Docker. These examples describe an individual sign-in,
not an authorization of this particular multi-owner deployment.

**What is open:** No reviewed native-client docs or consumer terms require
dedicated physical servers or separate public IPs. **Our reading:** preserve
separate OS identities and credential stores/volumes; each owner completes
vendor sign-in. A trusted operator's root access is not equivalent to a
runtime inaccessible to the operator. Do not have the operator handle logins.

The [Anthropic regions policy][a-regions] (listed **2026-11-12**) includes
Claude Code and users' physical locations; [OpenAI's country help][o-regions]
warns against access outside supported regions. A shared IP is not a way to
change eligibility. [OpenAI's alert help][o-alerts] lists “Logins from unexpected
locations or devices”, not a ban on distinct accounts behind one IP. No
shared-IP enforcement guarantee or explicit approval of this topology was found.

**SIWC is different:** its [Codex App Server][o-siwc-app] and [VM guide][o-siwc-vm]
describe purpose-scoped tokens, VM transfer and refresh. §1 nevertheless says
persistent storage “must be local and under the user’s control, not in a remote
or managed environment”. Confirm how that and §3.1's exclusive-control rule
apply to a shared operator before relying on SIWC. Native CLI auth is separate.

## Implication and unresolved points

Keep one host and vendor account per owner. Treat shared hardware as a
deployment choice, not as provider approval of the deployment. Use scoped API
credentials for the custom dispatcher on both engines, including
the [public niwa.el pilot][pilot]. Keep limits, reviewable results and human
approval for consequential actions. Before relying on subscriptions, confirm
niwa's specific Claude ACP/SDK dispatch, OpenAI SDK output capture, and the
intended event sources with the vendor; none is settled by login success.

[a-legal]: https://www.anthropic.com/legal
[a-eu-pdf]: https://assets.claude.com/399b2834d66aef85393d3c0ebe02a68c58dd59a3.pdf
[a-pbc]: https://assets.claude.com/43c13f51a6d9755341433f79cf63c966ed9200ea.pdf
[a-plan]: https://support.claude.com/en/articles/11145838-use-claude-code-with-your-pro-max-or-ultra-plan
[a-account]: https://www.anthropic.com/legal/consumer-terms#:~:text=Your%20Anthropic%20Account
[a-auto]: https://www.anthropic.com/legal/consumer-terms#:~:text=Except%20when%20you%20are%20accessing
[a-aup]: https://www.anthropic.com/legal/aup#:~:text=Do%20Not%20Abuse%20Our%20Platform
[a-aup-pdf]: https://assets.claude.com/88cf16e8b7d203be16d2c726bcd28a6ec7c7f5c8.pdf
[a-auth]: https://code.claude.com/docs/en/authentication#generate-a-long-lived-token
[a-headless]: https://code.claude.com/docs/en/headless#turn-off-permission-prompts-in-unattended-runs
[a-loop]: https://code.claude.com/docs/en/scheduled-tasks#compare-scheduling-options
[a-desktop]: https://code.claude.com/docs/en/desktop-scheduled-tasks
[a-routines]: https://code.claude.com/docs/en/routines#configure-triggers
[a-routine-usage]: https://code.claude.com/docs/en/routines#usage-and-limits
[a-channels]: https://code.claude.com/docs/en/channels#research-preview
[a-actions]: https://code.claude.com/docs/en/github-actions#manual-setup
[a-action-schedule]: https://code.claude.com/docs/en/github-actions#run-on-a-schedule
[a-cc]: https://code.claude.com/docs/en/legal-and-compliance#authentication-and-credential-use
[a-sdk]: https://code.claude.com/docs/en/agent-sdk/overview#get-started
[a-host]: https://code.claude.com/docs/en/legal-and-compliance#can-customers-offer-claude-code-in-their-products
[a-sdk-help]: https://support.claude.com/en/articles/15036540-use-the-claude-agent-sdk-with-your-claude-plan
[a-credits]: https://support.claude.com/en/articles/17154008-monthly-api-credits-for-max-ultra-and-team-plans
[a-commercial]: https://www.anthropic.com/legal/commercial-terms#:~:text=A.1.%20Overview
[a-containers]: https://code.claude.com/docs/en/devcontainer#persist-authentication-and-settings-across-rebuilds
[a-regions]: https://www.anthropic.com/legal/supported-regions
[o-plan]: https://help.openai.com/en/articles/11369540-using-codex-with-your-chatgpt-plan
[o-eu]: https://openai.com/policies/eu-terms-of-use/#:~:text=You%20may%20not%20share%20your%20account%20credentials
[o-eu-prev]: https://openai.com/policies/eu-terms-of-use/revisions/2025-04-29/
[o-row]: https://openai.com/policies/row-terms-of-use/#:~:text=You%20may%20not%20share%20your%20account%20credentials
[o-eu-extract]: https://openai.com/policies/eu-terms-of-use/#:~:text=Automatically%20or%20programmatically%20extracting
[o-row-extract]: https://openai.com/policies/row-terms-of-use/#:~:text=Automatically%20or%20programmatically%20extract
[o-service]: https://openai.com/policies/service-terms/#:~:text=Dots%20and%20Agentic%20Features
[o-aup]: https://openai.com/policies/usage-policies/#:~:text=Providing%20access%20to%20our%20models
[o-auth]: https://learn.chatgpt.com/docs/auth#login-on-headless-devices
[o-exec]: https://learn.chatgpt.com/docs/non-interactive-mode#authenticate-in-automation
[o-ci]: https://learn.chatgpt.com/docs/auth/ci-cd-auth#when-to-use-this
[o-tasks]: https://learn.chatgpt.com/docs/automations?surface=app#permissions-and-security-model
[o-events]: https://help.openai.com/en/articles/10291617-scheduled-tasks-in-chatgpt
[o-sdk]: https://learn.chatgpt.com/docs/codex-sdk.md
[o-app-server]: https://learn.chatgpt.com/docs/app-server#authentication-modes
[o-siwc-help]: https://help.openai.com/en/articles/20001542-using-your-chatgpt-plan-in-other-apps-and-sites
[o-siwc]: https://openai.com/policies/sign-in-with-chatgpt-terms/#:~:text=ChatGPT%20plan%20usage
[o-siwc-app]: https://developers.openai.com/siwc/token-sharing-open-source/codex-app-server
[o-siwc-vm]: https://developers.openai.com/siwc/token-sharing-open-source/self-hosted-vms
[o-api]: https://openai.com/policies/services-agreement/#:~:text=2.2.%20Use
[o-regions]: https://help.openai.com/en/articles/7947663-chatgpt-and-openai-api-supported-countries-and-territories
[o-alerts]: https://help.openai.com/en/articles/10471992-why-am-i-receiving-a-suspicious-activity-alert
[pilot]: https://github.com/FrauH0lle/niwa.el
