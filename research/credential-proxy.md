# External facts for a niwa credential proxy (GitHub writes for unattended runs)

Research for the credential-proxy design, 2026-12-01. Goal: unattended agent runs
write to GitHub (comment, open/update PR, push a branch, set a label; later merge =
"apply", workflows/deploy = "operate") without ever holding a token, bound per run
to repo / thread / allowed actions, with idempotent writes.

Evidence labels:

- **documented**: stated in a primary source, cited.
- **verified**: run here against a local capture server (no GitHub account, no
  token, no real credential used).
- **inferred**: reasoning from the above; not tested.
- **unknown**: not found in a primary source.

Sources are primary: the `github/docs` content repo (the source of
docs.github.com; `GH-docs:` below means `github/docs@main`), GitHub's
`rest-api-description` OpenAPI file (`GH-openapi:`), `git/git` documentation and
source, vendor docs. Local scratch copies were in `/tmp/rs/` and are not tracked.

## Summary

1. An installation token can be narrowed to repos and permissions at mint time,
   expires in one hour, but has **no branch or path scope**. Branch scope must come
   from rulesets; the proxy supplies per-run and per-thread scope.
2. A ruleset can confine an app to `agent/**` on **free personal public repos**
   (exclude `agent/**` from the target, restrict create/update/delete, leave the
   app off the bypass list). Push rulesets (path filters) need Team and a private repo.
3. A receive-pack POST starts with the ref-update pkt-lines, so a proxy can read
   and authorise them from the first bytes without buffering the pack (**verified**).
4. GitHub REST has **no Idempotency-Key**. Idempotency must be built by the proxy:
   hidden marker + list-before-retry, or natural compare-and-swap (`sha` on merge,
   `old-id` on ref update).
5. Merge needs `contents: write`; dispatch needs `actions: write`; deployments need
   `deployments: write`. A classic `public_repo` PAT cannot be limited to one repo.

## Q1. GitHub App installation access tokens

Mint: `POST /app/installations/{installation_id}/access_tokens`, authenticated
with the app JWT.

- **Repository subset: documented.** Body `repositories` (names) or
  `repository_ids`; "Up to 500 repositories can be listed"; the token "cannot be
  granted access to repositories that the installation was not granted access to".
  GH-openapi `apps/create-installation-access-token`.
- **Permission subset: documented.** Body `permissions`; omitted means all granted
  permissions; "cannot be granted permissions that the app was not granted". So a
  token can be narrower than the app, never wider. Same source. The permission
  levels per endpoint are in the table in Q5.
- **Lifetime: documented.** "Installation tokens expire one hour from the time you
  create them"; an expired token gives `401`. Same source.
- **Revocation: documented** for the classic format: `DELETE /installation/token`
  revokes the token used to authenticate that call (`204`). GH-openapi
  `apps/revoke-installation-access-token`. A token pushed to a public repo or gist is
  revoked automatically (GH-docs `content/authentication/keeping-your-account-and-data-secure/token-expiration-and-revocation.md`).
- **New format: documented.** From 27 April 2026 GitHub rolls out stateless
  `ghs_`-prefixed JWT installation tokens (about 520 characters, two dots). The
  header `X-GitHub-Stateless-S2S-Token: enabled|disabled` on the mint call forces a
  format temporarily and "will no longer be respected" at a later date
  (<https://github.blog/changelog/2026-05-15-github-app-installation-tokens-per-request-override-header/>).
  **Unknown:** whether `DELETE /installation/token` can revoke a stateless token
  before expiry. Do not rely on early revocation; keep tokens short-lived in the
  proxy and never expose them to the run.
- **Mint rate limit: unknown.** The docs give no separate limit for the mint call.
  The installation's request budget is 5,000/h minimum, +50/h per repo above 20 and
  +50/h per user above 20 on organisations, capped at 12,500; 15,000 on Enterprise
  Cloud (GH-docs `data/reusables/rest-api/primary-rate-limit-github-app-installations.md`).
  Inferred: mint once per run (or per few minutes) and cache; one hour is long
  enough for most runs.
- **Branch or path restriction: none documented.** Neither `repositories` nor
  `permissions` accepts a ref or path. `contents: write` covers every branch the
  token can reach, subject to rules (Q2).
- **App permissions vs. user:** the app acts as `app[bot]`; whoever sets
  the permissions at registration decides the ceiling. Changing the ceiling asks the
  installer to approve (inferred from the UI; not cited).

### Comparison: fine-grained PATs

- **Cannot be minted programmatically: inferred.** The docs describe only the
  browser form and a URL that prefills it (`/settings/personal-access-tokens/new?...`);
  no creation API is documented. GH-docs `content/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens.md`.
- Resource owner is one user or one organisation; repository access can be "only
  selected repositories"; "Tokens always include read-only access to all public
  repositories".
- **Documented gaps:** fine-grained PATs cannot "contribute to public repos where
  the user is not a member", nor to repos where the user is an outside or repository
  collaborator. Same file, "limitations".
- Lifetime is chosen by the user (expiry optional but recommended), not one hour.

Conclusion: only the App path gives mint-time scoping from code. The proxy should
own the app key; runs get nothing.

## Q2. Branch-level limits

- **Availability: documented.** "Rulesets are available in public repositories with
  GitHub Free and GitHub Free for organizations, and in public and private
  repositories with GitHub Pro, Team, and Enterprise Cloud" (GH-docs
  `data/reusables/gated-features/repo-rules.md`). So **free personal public repos
  can use branch/tag rulesets**.
- **Push rulesets: documented.** Only for private and internal repos and their fork
  networks, on Team and up. They filter by file path, path length, extension and
  size and need no branch targeting (same reusable;
  `data/reusables/repositories/push-rulesets-overview.md`). They cannot confine to a
  ref prefix, and are not available on free personal public repos.
- **Rules: documented.** "Restrict creations": only bypass actors can create
  branches or tags matching the pattern. "Restrict updates": only bypass actors can
  push to matching refs. "Restrict deletions" is on by default. Also "Block force
  pushes" and "Require a pull request before merging". GH-docs
  `content/repositories/configuring-branches-and-merges-in-your-repository/managing-rulesets/available-rules-for-rulesets.md`.
- **Targeting: documented.** `fnmatch` patterns for branches and tags
  (`releases/**/*`), multiple rulesets aggregate with the most restrictive rule
  winning; up to 75 rulesets per repo (`about-rulesets.md`). Include and exclude
  lists exist in the ruleset UI and API (the excludes are not in the files read
  here; treat the exact syntax as **unverified**).
- **Bypass list: documented.** Bypass can be roles, teams or GitHub Apps
  (`about-rulesets.md`; `available-rules-for-rulesets.md`).

**Can an app be restricted to creating branches only under a prefix?** No ruleset
says "allow only `agent/**`". Rulesets work as deny-by-default for matching refs
with a bypass allow-list. The workable inverse is **inferred**: a ruleset that
targets all refs *except* `agent/**`, with creation/update/deletion restricted and
the agent app **not** on the bypass list. The app then can write only under
`agent/**`. Needs one real test on a throwaway repo before it is relied on.
Caveats:

- Repo admins can bypass unless the bypass list is set otherwise; keep the app
  below admin permission.
- Forbidding merge: use "Require a pull request before merging" with required
  approvals on the default branch, with the app not bypassing. An app with
  `contents: write` could otherwise `PUT .../merge` (Q5).
- Classic branch protection "Restrict who can push" is limited to public repos
  of *organisations* on Free and all repos of Team/Enterprise orgs (GH-docs
  `about-protected-branches.md`, "Restrict who can push to matching branches"). It
  does not apply to a personal free repo; rulesets do.

## Q3. Git smart HTTP: ref updates in a receive-pack POST

- **Documented.** The request body is `update-requests` then `packfile`:
  `command-list = PKT-LINE(command NUL capability-list) *PKT-LINE(command) flush-pkt`,
  with `command = create / delete / update`, `update = old-id SP new-id SP name`,
  followed by the packfile (`"PACK"...`). A pack is not sent if every command is a
  delete. Git `Documentation/gitprotocol-pack.adoc`, "Reference Update Request
  and Packfile Transfer". The HTTP framing is `POST $GIT_URL/git-receive-pack` with
  `Content-Type: application/x-git-receive-pack-request` (`gitprotocol-http.adoc`).
  Optional `shallow` lines and a `push-cert` block can precede/replace the list;
  push options follow the flush when negotiated.
- **Verified.** I pushed with git 2.56.1 to a local HTTP capture server. The body was
  `0069<zero-id> <new-sha> refs/heads/agent/x\0<caps>` then `0000` then `PACK` at
  byte 109 of 244. Headers: `Content-Type: application/x-git-receive-pack-request`,
  `Content-Length: 244`; no gzip.
- **Streaming read: inferred, consistent with the verification.** All commands end
  at the first flush-pkt, before `PACK`. A proxy can parse pkt-lines (4 hex length
  each) until `0000`, authorise every ref name, then forward bytes and stream the
  pack unbuffered. Handle:
  - **Chunked bodies.** `remote-curl.c` switches to `Transfer-Encoding: chunked` when
    the request exceeds `http.postBuffer` (large pushes); the HTTP spec says servers
    SHOULD support chunked (`gitprotocol-http.adoc`). Decode chunks before parsing.
  - **`gzip`.** `remote-curl.c` sets `gzip_request` for upload-pack (fetch) and in a
    second RPC setup near line 1511; I did not establish whether pushes use it (the
    small push above did not). A proxy must handle `Content-Encoding: gzip` or
    refuse it. **Unverified.**
  - **Protocol version.** `GIT_PROTOCOL` "currently only affects clones and fetches;
    it is not yet used for pushes" (`git.adoc`), so pushes use v0. Protocol v2 has no
    receive-pack command (`gitprotocol-v2.adoc` mentions push only in passing).
  - **`atomic` and push options** are capability flags in the first line; allow-list
    capabilities so a client cannot ask for features the policy does not cover.
  - **Ref names in non-obvious places:** push-cert wraps the same commands inside the
    cert; either reject `push-cert` or parse it. Shallow lines precede commands.
- **Compare-and-swap built in: documented by grammar.** `update` carries `old-id`;
  the server rejects the update if the ref no longer matches (the pack doc says the
  result is reported per ref; the rejection wording is not quoted here, so inferred).
  This makes a retried push naturally idempotent: same command, ref already at
  `new-id`, "Everything up-to-date" on the client (**verified** only client-side).

## Q4. Write idempotency and duplicate detection

- **No `Idempotency-Key` header: documented by absence.** Searching the 14.5 MB
  OpenAPI description (`GH-openapi`) finds `idempotency_key` only on an unrelated
  "automation tag" endpoint body field. No core write endpoint (comment, pull,
  labels, refs, merge, dispatch, deployments) takes one. The rate limit docs advise
  retrying with backoff but say nothing about duplicates.
- **Retry rules: documented.** If `retry-after` is present wait that many seconds;
  if `x-ratelimit-remaining` is `0` wait until `x-ratelimit-reset`; otherwise wait at
  least one minute and back off exponentially (GH-docs
  `rate-limits-for-the-rest-api.md`, "If you exceed a secondary rate limit").
- **Secondary limits: documented.** Content creation: "no more than 80
  content-generating requests per minute and no more than 500 per hour" (some
  endpoints lower; web UI actions count). 100 concurrent requests; 900 points/min
  per REST endpoint with POST/PATCH/PUT/DELETE costing 5; "subject to change
  without notice" (GH-docs `data/reusables/rest-api/secondary-rate-limit-rest-graphql.md`).
  Best practice: serial requests and "wait at least one second" between mutative
  requests (`best-practices-for-using-the-rest-api.md`).
- **Duplicate comments: unknown.** Nothing documents what happens on a retried
  `POST /issues/{n}/comments` after a lost response; assume a second comment.
- **Detection pattern: inferred, endpoints documented.**
  - Put a hidden marker in the body: `<!-- niwa:run=<id> op=<n> -->`. Comments are
    Markdown and GitHub renders HTML comments as hidden (not cited here; verify).
  - Before retrying, `GET /repos/{o}/{r}/issues/{n}/comments?since=<ts>&per_page=100`
    (PRs share issue comments; `since` is a documented parameter, GH-openapi) and
    scan for the marker, paginating. Then PATCH the found comment instead of
    posting a new one ("update in place" is also the cleanest idempotent write).
  - The proxy should persist its own idempotency ledger (run id, op id, GitHub
    object id) and treat the marker as recovery after a crash between send and record.
- **Natural idempotency by endpoint (inferred from documented responses):**
  - `PUT /pulls/{n}/merge` takes `sha`, "SHA that pull request head must match";
    `409` on mismatch; `405` if not mergeable. Retry after success returns `405`
    (already merged): treat as success after checking `GET .../merge` (`204` if merged).
  - `POST /pulls` returns `422` when invalid (documented list: 201/403/422); a second
    PR for the same head/base is, to my knowledge, a `422` ("already exists"). The
    message text is **unverified**; look the PR up by `head=owner:branch` first.
  - `POST /git/refs` documents `409` and `422`; creating an existing ref is a `422`
    in practice (**unverified**). Prefer the push protocol with `old-id`.
  - `POST /issues/{n}/labels` "Adds labels to an issue": set-style, safe to repeat.

## Q5. Merge, auto-merge, operate APIs and their permissions

Fine-grained/App permission per endpoint, from the docs' generated data
(GH-docs `src/github-apps/data/fpt-2022-11-28/fine-grained-pat-permissions.json`):

| Operation | Endpoint | Permission |
| --- | --- | --- |
| comment on issue/PR | `POST /repos/{o}/{r}/issues/{n}/comments` | `issues: write` **or** `pull_requests: write` (flagged "additional permissions") |
| set label | `POST /repos/{o}/{r}/issues/{n}/labels` | `issues: write` or `pull_requests: write` |
| open PR | `POST /repos/{o}/{r}/pulls` | `pull_requests: write` |
| update PR | `PATCH /repos/{o}/{r}/pulls/{n}` | `pull_requests: write` |
| create/update ref | `POST /git/refs`, `PATCH /git/refs/{ref}` | `contents: write` (and `workflows: write` if touching workflow files) |
| **merge** (apply) | `PUT /repos/{o}/{r}/pulls/{n}/merge` | `contents: write` |
| **workflow dispatch** (operate) | `POST /repos/{o}/{r}/actions/workflows/{id}/dispatches` | `actions: write` |
| re-run workflow | `POST /repos/{o}/{r}/actions/runs/{id}/rerun` | `actions: write` |
| **create deployment** (operate) | `POST /repos/{o}/{r}/deployments` | `deployments: write` |
| deployment status | `POST /repos/{o}/{r}/deployments/{id}/statuses` | `deployments: write` |
| fork | `POST /repos/{o}/{r}/forks` | `administration: write` + contents/repository_creation |

Notes:

- **Merge needs only `contents: write`, not `pull_requests: write`: documented**
  (above). So "comment and open PRs" tokens (`pull_requests` + `issues`, without
  `contents`) cannot merge, but a token that can push needs `contents: write` and
  therefore *can* call the merge endpoint, limited only by rulesets and required
  reviews. Hence apply/merge must be separated at the proxy (allow-list by
  endpoint) *and* by a ruleset requiring review (Q2). Mint separate tokens: one
  with `contents: write` for pushes, one with `pull_requests: write` for the rest.
- Merge is documented as notification-triggering and prone to secondary limits; the
  OpenAPI notes "We recommend using the asynchronous merge API instead" and that the
  sync endpoint "does not support ... merging with a merge queue".
- **Auto-merge (`enablePullRequestAutoMerge` GraphQL): permission unknown.** The
  docs say people with write permissions can enable it and the repo must have "Allow
  auto-merge" on; branches with a merge queue can use "Merge when ready" even if
  the setting is off (GH-docs `managing-auto-merge-for-pull-requests-in-your-repository.md`).
  GraphQL works with fine-grained PATs and Apps since 2023
  (<https://github.blog/changelog/2023-04-27-graphql-improvements-for-fine-grained-pats-and-github-apps/>),
  but I found no per-mutation permission table. Treat `contents: write` plus
  `pull_requests: write` as the likely requirement (**inferred**); a community
  thread (non-primary) reports that is not always enough on protected branches.
  A proxy for GraphQL must parse the query body (operation names), not just a path.
- **Classic PAT:** `public_repo` "Limits access to public repositories", including
  "read/write access to code, commit statuses, repository projects, collaborators,
  and deployment statuses" (GH-docs `content/apps/oauth-apps/building-oauth-apps/scopes-for-oauth-apps.md`).
  Writing workflow files needs the separate `workflow` scope. Classic scopes are
  coarse: one scope covers comments, merge, dispatch alike.

### Can a classic `public_repo` PAT of a machine user be limited to its fork?

**No (documented by absence; confirmed against the primary docs).** Classic scopes
(`repo`, `public_repo`) grant access across all repositories the account can reach
in that class; there is no repo selector. Only fine-grained PATs and App
installation tokens have per-repo selection, and fine-grained PATs cannot "contribute
to public repos where the user is not a member" (Q1), so a fork-to-upstream PR
flow is a documented gap for them. Practical limit for a machine user is the
account's own reach: it can push to any repo where it was made a collaborator and
comment on any public repo. Mitigation: keep the machine user a collaborator nowhere;
the proxy allow-lists `owner/repo`. Whether a token-bound-to-fork scheme exists
via GitHub Apps installed on the fork is **unknown** (not researched).

## Q6. Clients, proxies and CA (lower priority; unattended runs may have no network)

| Client | Proxy env | Custom CA | Evidence |
| --- | --- | --- | --- |
| git (libcurl) | `http_proxy`, `https_proxy`, `all_proxy` (via curl); `http.proxy` config | `http.sslCAInfo` / `GIT_SSL_CAINFO` | documented (`Documentation/config/http.adoc`) |
| git, `HTTPS_PROXY` upper-case | honoured | | **verified**: `HTTPS_PROXY=...:1 git ls-remote https://...` failed with "over proxy 127.0.0.1" |
| git, `https_proxy` | honoured | | **verified** same |
| Go `net/http` | `HTTPS_PROXY`/`https_proxy`, `NO_PROXY`/`no_proxy` | system roots / `SSL_CERT_FILE` (Go crypto/x509; not re-checked here) | documented for proxy (`golang.org/x/net/http/httpproxy/proxy.go`) |
| Node (`fetch`/undici, `http`) | only with `NODE_USE_ENV_PROXY=1` (or `--use-env-proxy`): reads `HTTP_PROXY`, `HTTPS_PROXY`, `NO_PROXY`; v24.0.0 / v22.21.0, "Stability: 1.1 - Active Development" | `NODE_EXTRA_CA_CERTS` (PEM, extends default roots); `NODE_USE_SYSTEM_CA=1` | documented (`doc/api/cli.md`) |
| Python `requests` | `http_proxy`, `https_proxy`, `no_proxy` | `REQUESTS_CA_BUNDLE`, falling back to `CURL_CA_BUNDLE`; note: env CA is ignored when `verify` is set explicitly | documented (`docs/user/advanced.rst`) |
| Rust `reqwest` | builder option `no_proxy()` exists; env handling not read in detail | `add_root_certificate()`; uses rustls/webpki or native roots by feature | partly read (`client.rs`); env var behaviour **unknown** here |
| `gh` CLI | not found in `gh help environment` | not found | **unknown**: the topic lists `GH_TOKEN`, `GH_HOST`, `GH_REPO`, `GH_PROMPT_DISABLED`; no proxy/CA entries. Go's stdlib proxy handling probably applies (inferred) |
| curl | `https_proxy`, `NO_PROXY`; `CURL_CA_BUNDLE`/`--cacert` | | not re-fetched; documented in curl(1) |

- **`GH_TOKEN` is read by `gh`** (precedence `GH_TOKEN`, `GITHUB_TOKEN`) and
  `GH_HOST` selects a host (`cli/cli@trunk` `pkg/cmd/root/help_topic.go`).
  A placeholder token plus `GH_HOST` pointing at a proxy is **inferred**
  workable for GitHub Enterprise-style hosts; not tested.
- **Certificate pinning:** none found for git, curl, Go, Node, Python among the
  documents read. `cargo`/`npm`/`gh` pinning: **unknown**, not researched. A
  MITM proxy needs each tool to trust the proxy CA (table above); an alternative that
  avoids TLS interception is a **host-side URL rewrite**, below.
- **`url.<base>.insteadOf`: verified.** `git -c url.http://127.0.0.1:8765/.insteadOf=git@github.com: push git@github.com:o/r.git`
  went to `http://127.0.0.1:8765/o/r.git/info/refs?service=git-receive-pack` and then
  POSTed the receive-pack request. So ssh remotes can be rewritten to an http(s) proxy
  endpoint with no TLS interception. Authentication then happens at the proxy.
- **`--config-env`** passes values from the environment rather than argv
  (`git.adoc`), useful for `http.extraHeader` carrying a per-run proxy token without
  `/proc/*/cmdline` exposure.
- **Git over SSH through an HTTP proxy:** `GIT_SSH_COMMAND` replaces ssh
  (`git.adoc`); `ProxyCommand` with an HTTP CONNECT helper is standard OpenSSH but
  not cited here. Using it means the proxy tunnels opaque SSH and cannot see ref
  names: prefer the HTTPS rewrite so pkt-line inspection (Q3) is possible.

## Q7. Anthropic and OpenAI gateway patterns and provider-side limits

### Gateway overrides

- **Claude Code:** `ANTHROPIC_BASE_URL` and `ANTHROPIC_AUTH_TOKEN` are documented in
  `research/restricted-acp-auth` (branch `research/restricted-acp-auth`, citing
  <https://code.claude.com/docs/en/llm-gateway> and
  <https://code.claude.com/docs/en/authentication>). Not re-verified here.
- **Codex:** custom model providers are configured under `model_providers` in
  `config.toml`. The config schema (`openai/codex@main`, `codex-rs/core/config.schema.json`,
  `ModelProviderInfo`) lists: `base_url` ("Base URL for the provider's
  OpenAI-compatible API"), `env_key` ("Environment variable that stores the user's API
  key"), `env_http_headers` and `http_headers` (extra headers, value from env or literal),
  `auth` ("Command-backed bearer-token configuration"), `requires_openai_auth`
  (default false: no OpenAI login prompt), `wire_api` (only `responses`),
  `stream_max_retries`, `stream_idle_timeout_ms`. **Documented.** Consequence: a
  run can hold a throwaway `env_key` value and `base_url` pointing at the proxy. The
  provider must speak the Responses API. The `auth` command lets the host supply a
  rotating bearer without an env value (details of the command schema not read).
  The prose config page now only links out (`docs/config.md`); the reference is at
  <https://developers.openai.com/codex/config-reference> (not fetched).

### Provider-side spend limits (alternative or backstop to proxy limits)

- **Anthropic: documented.** Spend limits are monthly dollar caps. Organization cap
  by tier (Start $500, Build $1,000, Scale $200,000; Custom none). You can set your
  own lower limit in the Console, and "custom spend and rate limits for each
  workspace" (<https://platform.claude.com/docs/en/api/rate-limits>, "Spend limits",
  "Setting lower limits for workspaces"). Behaviour at the cap: your own limit returns
  HTTP 400 `invalid_request_error` ("You have reached your specified ... limits");
  the tier cap returns 429 with `error.details.error_code: enforced_spend_limit_reached`
  and **no `retry-after`**. API keys are scoped to one workspace or to the
  organization; a workspace-scoped key can only reach that workspace
  (<https://platform.claude.com/docs/en/manage-claude/workspaces>). So one
  workspace per run class with its own spend limit and key is a real, provider-
  enforced budget. Caveats from the same page: a limit on the default workspace
  may not count some usage; a Spend Limits Admin API exists but organization and
  workspace limits via API are "early access preview" (`api/admin/spend_limits/create`).
  Granularity is a calendar month, not per run.
- **OpenAI: documented.** Spend alerts (notify only) and **hard spend limits** at
  organization and project level; at the limit affected requests return 429 with
  `organization_spend_limit_exceeded` or `project_spend_limit_exceeded`;
  "Enforcement is not instantaneous ... recorded spend can slightly exceed the
  configured amount" (<https://developers.openai.com/api/docs/guides/spend-limits>).
  Per-project rate and spend limits are described in the production guide
  (<https://developers.openai.com/api/docs/guides/production-best-practices>), which
  also covers project service accounts, per-key expiry and an organisation-enforced
  maximum key lifetime.
- **Takeaway: inferred.** Provider limits bound the damage per project/workspace per
  month with no code in niwa, but cannot cap a single run, cannot be released per
  thread, and can lag. The proxy still needs a per-run token/request budget; use the
  provider limit as an outer backstop and keep a key per environment that the proxy
  alone holds.

## Open items (not resolved)

- Whether `DELETE /installation/token` revokes stateless `ghs_` JWT tokens before
  expiry (changelog silent).
- Per-mutation permissions for `enablePullRequestAutoMerge`.
- Exact ruleset "exclude" targeting semantics for an `agent/**`-only allow; test on a
  throwaway repo before relying on it.
- Whether `git push` ever gzips receive-pack bodies (verified only for a tiny push).
- `gh`, `cargo`, `npm`, reqwest proxy/CA/pinning behaviour; ssh `ProxyCommand`.
- Documented server behaviour for a duplicate PR/ref creation and a retried comment.

## Follow-up: dispatch run ID, run matching, merge `sha`

Checked 2026-12-01 against the OpenAPI descriptions in `github/rest-api-description@main`
(`GH-openapi`, both `api.github.com.2022-11-28.json` and `api.github.com.2026-03-10.json`)
and `github/docs` `workflow-syntax.md`.

- **(a) Run ID from dispatch: documented.** In API version 2022-11-28 the body of
  `POST /repos/{o}/{r}/actions/workflows/{id}/dispatches` accepts boolean
  `return_run_details` ("Whether the response should include the workflow run ID and
  URLs"). With `true` the response is `200` with `workflow_run_id`, `run_url`,
  `html_url`; otherwise `204` with no body. In API version **2026-03-10** the
  parameter is gone and the endpoint always returns `200` with those fields. Other body
  fields: `ref` (required), `inputs` (max 25 properties, from the workflow file).
  **Since when: unknown from primary sources**; GitHub's changelog was not
  retrievable. Earliest third-party use found: a `github/gh-aw` pull request dated
  2026-03-03 ("Use workflow_dispatch return_run_details to get run ID directly"), and
  API version 2026-03-10 exists, so the field dates to about March 2026 (inferred).
  The proxy should send the header `X-GitHub-Api-Version` explicitly and set
  `return_run_details: true` for 2022-11-28.
- **(b) `display_title` and listing filters: documented.** The `workflow-run` schema
  describes `display_title` as "The event-specific title associated with the run or
  the run-name if set, or the value of `run-name` if it is set in the workflow".
  `run-name` "can include expressions and can reference the `github` and `inputs`
  contexts" (example: `run-name: Deploy to ${{ inputs.deploy_target }} by @${{ github.actor }}`).
  So a dispatch input echoed in `run-name` appears in `display_title` and is matchable.
  Not run here: confirm on a real run that the title is populated before the run's
  first job (the docs do not say). `GET /repos/{o}/{r}/actions/runs` has parameters
  `actor`, `branch`, `event`, `status`, `created`, `head_sha`, `check_suite_id`,
  `exclude_pull_requests`, `per_page`, `page`. `event=workflow_dispatch` is a valid
  event name (documented list of events; the parameter text gives `push`/`pull_request`
  as examples). `actor` filters by the login of the user who created the push or run.
  Caveat: with these filters the endpoint returns "up to 1,000 results for each
  search". With the dispatch returning the run ID (a), listing is needed only as a fallback.
- **(c) `sha` on merge: documented, not per merge method.** `PUT .../pulls/{n}/merge`
  body: `sha` ("SHA that pull request head must match to allow merge"), `merge_method`
  (`merge`, `squash`, `rebase`). Responses: `409` "if sha was provided and pull request
  head did not match", `405` if the merge cannot be performed. The `sha` and `409`
  statements are not conditioned on `merge_method`, so by the documentation they apply
  to squash and rebase too. No primary source states that per method; **verifying it
  needs a live test** on a throwaway repo (unrun).
