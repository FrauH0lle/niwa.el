# Can Claude Code/ACP authenticate without exposing a provider credential to a restricted run?

Research for the always-on map, ticket 13 (`restricted-acp-auth`), 2026-12-01.
Related: ticket 09 (read restriction) and ticket 03 (subscription terms: use
scoped API credentials for the custom dispatcher, not the owner's login).

Evidence labels:

- **documented**: stated in a primary source, cited.
- **verified**: run here with synthetic credentials only (`sk-ant-SYNTHETIC-*`,
  `proxy-placeholder`), an empty throwaway `HOME` and `CLAUDE_CONFIG_DIR`, and a
  local capture server that answered every request with `401`. No real
  credential, login file or `~/.claude` content was read.
- **inferred**: reasoning from the above; not tested.

Installed runtime examined (from niwa's `runtime.json`): Claude Code CLI
2.1.332, `@agentclientprotocol/claude-agent-acp` 0.113.0, bundled
`@anthropic-ai/claude-agent-sdk` 0.3.331.

## Answer

Yes, but only one way: **keep the provider key in a host-side proxy and give
Claude Code a non-secret placeholder.** Point the CLI at the proxy with
`ANTHROPIC_BASE_URL`, set `ANTHROPIC_AUTH_TOKEN` to a placeholder (optionally a
per-run proxy nonce in `ANTHROPIC_CUSTOM_HEADERS`), and let the proxy drop the
placeholder and add the real `x-api-key` upstream. The adapter and CLI then
hold no provider credential in their files or environment.

Anthropic documents this gateway pattern ("the provider key stays
server-side"), but documents it for an organization's gateway with a
per-developer gateway credential, not for a credential-free placeholder. The
placeholder part is supported by the ACP adapter's own source (its gateway
login sets `ANTHROPIC_AUTH_TOKEN=acp-proxy` to "bypass local Claude login
checks") and verified against the installed CLI. It is not a mechanism
Anthropic documents by name, so treat it as a supported building block plus
an inferred deployment, not a turnkey feature.

Every mechanism in which Claude Code itself holds the provider key
(`ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `apiKeyHelper`, a stored login
under `CLAUDE_CONFIG_DIR`) puts the key in the adapter's or CLI's environment,
memory, or readable files. Those keep the key out of the run only if the run's
commands are separated from the CLI process, which is a property of niwa's
confinement, not of Claude Code.

## How niwa launches the adapter today

- `niwa-claude-code-launch` copies Emacs's `process-environment`, clears the
  inherited auth routes in `niwa-claude-code--api-environment`
  (`ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_BASE_URL`,
  `CLAUDE_CODE_OAUTH_TOKEN`, `CLAUDE_CODE_USE_*`), sets
  `CLAUDE_CODE_EXECUTABLE` and `ANTHROPIC_MODEL`, and starts
  `claude-agent-acp` with that environment (`niwa-claude-code.el:221-225`,
  `niwa-claude-code.el:600-655`). **verified** (source read).
- So today the only credential route is the owner's stored login under
  `CLAUDE_CONFIG_DIR` (`niwa-claude-code.el:242-258` reads only its expiry).
  Any route below needs a niwa change to that clearing list. **verified**
  (source read).
- The SDK options pass `settingSources: []`, `tools: []` and
  `allowedTools: ["mcp__niwa__*"]`; the CLI loads no user or project settings
  file and runs no native tools. Run commands execute through niwa's MCP
  tools, not as CLI children; the CLI's own children are niwa's hook bridge
  (`niwa-claude-code.el:639-652`). **verified** (source read).
- niwa's confined commands run under Bubblewrap with `--unshare-pid` and,
  unless network is granted, `--unshare-net` (`niwa-sandbox.el:1585-1588`).
  They cannot see the CLI's `/proc/PID/environ` or reach a host loopback
  port. **verified** (source read); runtime behavior **inferred**.
- Ticket 09's comment remains true: the adapter itself is not launched
  inside the read restriction yet.

## Mechanisms

### 1. Host-side proxy via `ANTHROPIC_BASE_URL` with a placeholder token

- Claude Code routes model requests to `ANTHROPIC_BASE_URL`; a gateway's
  purpose includes that "the provider key stays server-side; developers hold
  gateway credentials instead". **documented**:
  <https://code.claude.com/docs/en/llm-gateway>, "What a gateway provides".
- `ANTHROPIC_AUTH_TOKEN` is sent as `Authorization: Bearer` and is meant for a
  gateway or proxy; `ANTHROPIC_CUSTOM_HEADERS` adds `Name: Value` headers.
  **documented**: <https://code.claude.com/docs/en/authentication>,
  "Authentication precedence"; <https://code.claude.com/docs/en/llm-gateway-connect>,
  "Send additional headers".
- Setting only `ANTHROPIC_BASE_URL` without a credential does not work: a
  stored login stays active, and with none the CLI asks to log in.
  **documented** (llm-gateway, "Subscriptions and gateways"; llm-gateway-connect
  troubleshooting row "Claude Code asks you to log in"). **verified**: with an
  empty config dir and no token, CLI 2.1.332 exits `Not logged in · Please
  run /login` and sends no request.
- A non-secret placeholder satisfies the login check. **verified**:
  `ANTHROPIC_AUTH_TOKEN=proxy-placeholder` plus
  `ANTHROPIC_CUSTOM_HEADERS="X-Synth-Run: run-nonce-123"` reached the capture
  server as `POST /v1/messages?beta=true` with `Authorization: Bearer
  proxy-placeholder` and `X-Synth-Run: run-nonce-123`, and no `x-api-key`.
  The same token from a settings-file `env` block behaved the same.
- A whitespace-only token (`" "`) was rejected as "Not logged in" in `-p`
  mode. **verified**. The adapter's real placeholder is the string
  `acp-proxy` (`PROVIDER_AUTH_TOKEN_PLACEHOLDER` in
  `claude-agent-acp/dist/gateway-models.js:23`), not a space, although a
  comment in `providers.js` says `" "`. **verified** (source read).
- The adapter has a built-in client-driven form of this: an ACP client that
  advertises `auth._meta.gateway` is offered methods `gateway` and
  `gateway-bedrock`; `authenticate` with `_meta.gateway = {baseUrl, headers}`
  makes the adapter launch the CLI with `ANTHROPIC_BASE_URL=baseUrl`,
  `ANTHROPIC_CUSTOM_HEADERS=headers`, `ANTHROPIC_AUTH_TOKEN=acp-proxy`, the
  other credential variables blanked, and `apiKeyHelper: ""` in the flag
  settings tier so user/project settings cannot override the route
  (`providers.js:23-37`, `44-111`, `170-204`). **verified** (source read).
  This is not mentioned in the adapter's README. **verified** (grep). niwa
  does not use it today. Not exercised end to end over ACP here.
- **Readable by the run?** The provider key lives only in the proxy, which
  runs outside the restricted run (for example in the gateway container from
  ticket 05). The adapter and CLI see the base URL, the placeholder and any
  per-run header. **inferred**. If gateway headers carry a real key, that key
  lands in the CLI environment as `ANTHROPIC_CUSTOM_HEADERS`; keep only a
  per-run nonce there. **verified** (source read of `createEnvForProvider`).
- Residual risk: the proxy is an authenticated capability. Anything that can
  reach its URL (and knows the nonce, if required) can spend the key without
  reading it. **inferred**. With niwa's default `--unshare-net` the run's
  commands cannot reach a host loopback proxy; a run granted network can,
  unless the proxy also requires a per-run nonce that only the CLI process
  holds. The nonce is readable through the CLI's environment by anything that
  can read `/proc/<cli-pid>/environ`; niwa's `--unshare-pid` hides it from
  confined commands. **inferred**.

### 2. `ANTHROPIC_API_KEY` or `ANTHROPIC_AUTH_TOKEN` holding the real key

- Both are read from the CLI's environment and sent as `x-api-key` or
  `Authorization: Bearer`. **documented** (authentication, "Authentication
  precedence"). **verified**: `ANTHROPIC_API_KEY=sk-ant-SYNTHETIC-env` arrived
  as `x-api-key`.
- The Agent SDK passes credentials only as the spawned process's
  environment. **documented**:
  <https://code.claude.com/docs/en/llm-gateway-connect>, "Agent SDK".
- **Readable by the run?** The key is in the adapter's and CLI's environment
  and inherited by their children (niwa's hook bridge), unless scrubbed.
  Claude Code has `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` (present in the 2.1.332
  binary; listed at <https://code.claude.com/docs/en/env-vars>), but its exact
  coverage was not checked here. A run that can read the CLI's `/proc` entry,
  or that runs as a CLI child, can read the key. **inferred**. Fails the
  ticket's requirement.

### 3. `apiKeyHelper`

- A settings key holding a shell command whose stdout is the key; Claude
  Code caches the value (default five minutes) and sends it in both
  `Authorization` and `x-api-key`. **documented**:
  <https://code.claude.com/docs/en/llm-gateway-connect>, "Rotate credentials
  with apiKeyHelper"; authentication, "Credential management". **verified**:
  a helper `echo sk-ant-SYNTHETIC-helper` produced both headers.
- niwa's `settingSources: []` means a helper in `~/.claude/settings.json`
  would not load; it would have to be passed in the SDK `settings` option
  (the adapter already writes `apiKeyHelper` into that tier). **verified**
  (source read); passing it through niwa's options **inferred**.
- **Readable by the run?** The helper runs as a CLI child with the CLI's
  view of the filesystem, so its secret source must be readable from inside
  the adapter's isolation: a file, vault login or socket. Its output sits in
  CLI memory and is sent on every request. **inferred**. It keeps the key out
  of environment variables but not out of the CLI's reach; it only helps if
  the helper fetches a short-lived token from a host broker that itself
  enforces scope, which is mechanism 1 with extra steps.

### 4. Stored credentials under `CLAUDE_CONFIG_DIR`

- On Linux, `/login` stores credentials in
  `$CLAUDE_CONFIG_DIR/.credentials.json` (mode `0600`), including a Console
  API key created by the legacy Console login. **documented**:
  authentication, "Credential management". A keyless Console sign-in stores
  an Anthropic profile outside the config directory (`~/.config/anthropic`).
  **documented**: authentication, "Sign in without an API key", "Anthropic
  profiles".
- **Readable by the run?** The CLI must read the file, so it must be inside
  the CLI's readable roots; a run sharing that view, or reading the CLI's
  memory, can read it. Ticket 09 already denies engine logins to runs.
  **inferred**. Also excluded for this purpose by ticket 03 (owner login).

### 5. Cloud provider skip-auth routes (Bedrock, Vertex, Foundry, Claude Platform on AWS)

- With `CLAUDE_CODE_SKIP_BEDROCK_AUTH` and friends, Claude Code sends no
  cloud credential and the gateway signs requests. **documented**:
  llm-gateway-connect, "Route to a cloud provider through a gateway". The
  adapter's `gateway-bedrock` method uses this route with
  `AWS_BEARER_TOKEN_BEDROCK=acp-proxy` (`providers.js:64-75`). **verified**
  (source read).
- Same property as mechanism 1 (key only in the proxy), but ties billing to a
  cloud account; not needed for a Console API key. **inferred**.

## Not covered or not verified

- No end-to-end ACP run through the adapter's `gateway` method; only its
  source was read. The CLI-level behavior it relies on (placeholder bearer,
  custom headers, base URL) was verified with CLI 2.1.332 in `-p` mode, not
  in the SDK's stream-json mode the adapter uses.
- No real proxy that rewrites headers to Anthropic was built; the capture
  server only recorded headers.
- `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB` semantics and Claude Code's non-model
  traffic (version checks, telemetry, WebFetch preflight) under a proxy base
  URL were not checked; `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` is the
  documented switch (llm-gateway-connect, "Turn off traffic outside the
  gateway path").
- Whether the placeholder route stays supported: it rests on the adapter's
  source and on the CLI accepting any non-empty `ANTHROPIC_AUTH_TOKEN`, not on
  a documented guarantee for credential-free clients.

## Open risks

1. **Capability, not secrecy.** The proxy keeps the key unreadable but
   usable. Bind it per run (nonce header, short lifetime, model and budget
   limits) and keep it unreachable from run commands (`--unshare-net`).
2. **Launch isolation still missing.** Even with a proxy, ticket 09 needs
   the adapter, CLI and descendants inside the read restriction; otherwise the
   CLI process can read whatever Emacs can.
3. **Header leakage.** Anything put in ACP gateway `headers` or
   `ANTHROPIC_CUSTOM_HEADERS` is in the CLI's environment; never put the
   provider key there.
4. **Upstream drift.** The adapter's placeholder string and gateway method
   are undocumented and changed between comment and code already; pin and
   test them on adapter upgrades.
