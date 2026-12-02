# niwa event gateway

The gateway publishes bounded, untrusted GitHub and GitLab snapshots to niwa's host inbox.
It runs separately from Emacs and reads only the configured repositories.
It tracks Dependabot pull requests, including Actions and base-staleness facts.
A pull request missing from the open list stays tracked until GitHub confirms
it closed or merged.

The gateway reads **conversation comments** on issues, GitHub pull requests,
and GitLab merge requests, including closed ones. It does not publish inline
review comments, review bodies, commit comments, or GitLab system notes.
The first scan reads available history. GitLab backfills it in creation order,
resuming at the saved page when a poll runs out of budget. Bot merge requests
are still published if the notes scan fails. Later GitHub scans overlap their last
cutoff by one minute; GitLab scans look for parents updated since two minutes
before the last scan's server time, then read notes at or above the cutoff.
The overlap covers GitLab throttling updates to the parent's timestamp. If a
row repeats across pages, the gateway keeps the cutoff for the next scan.
Polling cannot recover deleted comments, intermediate edits, or offset shifts
that leave no evidence in the fetched pages.

## Build and configuration

On Linux with Go 1.24 or newer, from `gateway/`:

```sh
go build -o niwa-gateway .
install -Dm755 niwa-gateway "$HOME/.local/bin/niwa-gateway"
```

Save `~/.config/niwa-gateway/config.json`. Use absolute paths and replace
`/home/alex` with your home directory (JSON paths do not expand `~` or `$HOME`).

```json
{
  "inbox": "/home/alex/.local/state/niwa-gateway/inbox",
  "poll_interval": "30s",
  "sources": [
    {
      "name": "github",
      "kind": "github",
      "repositories": ["FrauH0lle/niwa.el"],
      "token_file": "/home/alex/.config/niwa-gateway/token"
    }
  ]
}
```

Move the old top-level `repositories` and `token_file` into `sources`; the
gateway refuses the old shape. `github` is reserved for github.com. Omit
`base_url` on that source: polling still uses `https://api.github.com`.

The gateway keeps its private state (publication ledger, checkpoints, event
evidence, forge and spend ledgers) in `state_dir`, default `gateway-state`
beside the inbox. It must be outside the inbox and writable only by the
gateway user; in a split deployment, put it on a volume only the gateway
mounts. Earlier versions kept this state in `inbox/.gateway/`, which the host
can write; the gateway refuses to start while that directory exists. Stop the
gateway and run `niwa-gateway -config PATH -migrate-state` once, as the
gateway user. It moves the ledger, checkpoints, staged batch, and spend and
forge ledgers to `state_dir`, then removes `inbox/.gateway/`. It discards the
broker lock, temporary files and the `event-*.json` trigger evidence, logging
each discarded file: the host could have written that evidence. Entries
published before migration therefore need a one-call approval rather than a
standing mandate. It refuses, before writing, unknown files and files present
in both places.

A `gitlab` source takes an HTTPS `base_url` such as
`https://git.example.org:8443/gitlab` and full project paths such as
`group/subgroup/project`. Names are unique and match `[a-z0-9][a-z0-9.-]*`.
If omitted for GitLab, the name defaults to the lowercased hostname without
the port. Use distinct names for distinct installations. Configure MR intake
in the GitLab source, keyed by the exact project path in `repositories`:

```json
"change_request_authors": {"group/subgroup/project": [42, 137]}
```

Only those numeric user IDs qualify; an omitted or empty list publishes no
MR snapshots but still polls conversation notes. Intake is not authorization.
The gateway checks the full open list
each cycle and requires a detail read that says `closed` or `merged` before
publishing `pr_closed`. It reports the head pipeline, failed jobs, behind
count and merge-base pipeline; missing CI evidence is `unknown`. A pending
pipeline or a change only to the raw behind count doesn't trigger an entry.

An optional `ca_bundle` is an absolute path to PEM certificates. The file
must be owned by root or the gateway user and must not be writable by group
or others. The gateway adds the bundle to the system roots only for that
source. Hostname checks stay enabled and polling does not follow redirects.

There is one polling token per instance. A GitLab project access token
covers one project; do not list other projects for a source using one.
GitLab polling requires 18.11 or later and a token that can report its own
scopes, with `read_api` and optionally `read_repository` only. Do not add
broader scopes to make introspection succeed. The gateway checks the
version at startup and the token at startup, on replacement and daily.
The instance record in `gateway.json` reports `version_status` and
`credential` (`status`, numeric `id` when known, and `expires_at` as a UTC
date or `unknown`). A refusal does not disable other instances.
Use a fine-grained GitHub PAT scoped to the configured repositories with
**Pull requests**, **Issues**, **Actions**, and **Contents** set to **read**.
Keep it outside the inbox in
`~/.config/niwa-gateway/token`, mode `0600`. The gateway sends it only in
GET requests to `https://api.github.com` and does not follow redirects.
The gateway refuses inbox paths (including symlink aliases) for the token and
any group or other permissions on its file. It never accepts
a token in the config, on the command line, or from the environment. Keep the
desktop config, every source token, and the inbox on the restricted-run deny
list. These modes do not hide the credential from other processes running as
your user.

To run in the foreground:

```sh
niwa-gateway -config "$HOME/.config/niwa-gateway/config.json"
```

Or save `~/.config/systemd/user/niwa-gateway.service`:

```ini
[Unit]
Description=niwa repository event gateway

[Service]
ExecStart=%h/.local/bin/niwa-gateway -config %h/.config/niwa-gateway/config.json
Restart=on-failure
RestartSec=5s
UMask=0077

[Install]
WantedBy=default.target
```

Then run `systemctl --user daemon-reload` and
`systemctl --user enable --now niwa-gateway.service`.

## Inbox contract

Use one gateway process per inbox. Put the inbox on a local filesystem;
`tmp/` and `new/` must support atomic rename. The gateway creates private
directories and files. Share the inbox with the consumer under the same UID
(or provision explicit read/claim/delete access), not the credential path.

Each schema-1 change is `new/<id>.json`. Consumers treat the ID as opaque
and deduplicate it separately from the thread key. Source and author text is
untrusted. `snapshot.truncated` lists the fields clipped to fit the combined
64 KiB UTF-8 snapshot text budget, measured before JSON escaping, and marks
failing job lists clipped to 128 items. Each entry is limited to 512 KiB on
disk and 128 items per list. An oversized entry rejects that poll rather than
advancing its checkpoint.

Dependabot snapshots include the latest final Actions conclusions for
the PR head and the merge base on the base branch. A failing workflow takes
priority over a successful one, and a pending rerun keeps the last final
result. Missing conclusions and merge-base SHA are `"unknown"`; a missing
`behind` means the compare did not establish it. `context` carries the raw
`behind_by` count and pending Actions statuses without triggering publication.
New final failures add `check_failed` (alongside `pr_updated` if the PR also
changed); a recovery, rebase or first flip to behind publishes `pr_updated`.

For `comment` entries, `url` points to the comment, `snapshot.parent` points
to the parent conversation, and `thread` is the parent's stable thread key.
`mentions` lists up to 128 distinct `@handle` spellings in prose, in order of
appearance; `mentions_truncated` indicates additional handles were omitted.
On GitLab a nested path such as `@group/sub` is one handle, distinct from
`@group`, and fenced `>>>` quote blocks do not contribute mentions.
These are source facts, not permission to act on a comment.

After loading Niwa, set `niwa-dispatcher-inbox-directory` to the gateway's
absolute inbox path with Customize or `setopt`. One Niwa host consumes the
inbox, recovering `cur/` on startup and polling every 30 seconds, even with no
schedules. It claims `new/` entries into `cur/` and removes the claimed copy only
after syncing the record and its directory under the store lock, even on a
verified replay. Unsupported, invalid or over-limit files go to `rejected/`.
An incomplete schedule inventory or failed record commit leaves the claim for
the next poll; repair malformed or unreadable schedule files before retrying.
Records live in the private `dispatcher/` directory beside the inbox. Intake
matches indexed standing assignments and records waiting, context-only and
unassigned entries even when unattended launches are disabled. The host can
dispatch eligible entries as [restricted event reports](../docs/tools.md#event-assignments);
the gateway itself never launches runs or grants authority. Set the inbox
option to nil to stop polling.

```text
stage replay batch -> publish to new/ -> commit ledger and event evidence -> advance checkpoints
```

Keep `state_dir` when restarting. If publication stops before the ledger
commit, the next cycle republishes the staged entries with the same IDs and
timestamps, even if a consumer already claimed them or the source changed.
After the ledger commit, recovery finishes the private `event-*.json` evidence
and the checkpoint without republishing. This evidence records the repository,
thread, event kinds, GitHub author ID and any observed head for standing forge
actions. The host can claim inbox entries but must not be able to replace
`state_dir` or write its contents. Entries published before evidence recording
was installed remain eligible only for a one-call approval.

The poll source supplies the instance name used in entries and ledger keys.
Only the built-in `github` source records standing forge evidence. It keeps
bare repository checkpoint keys and reads staged batches without a source
name as its own.
Each repository advances independently, only after its whole scan succeeds.
An incomplete poll publishes no entries for that repository. Pagination must
be consecutive; each repository poll is limited to 1,000 requests and
128 MiB of decoded response bodies, including bodies reused after a 304.
An invalid repository checkpoint is kept for diagnosis, not reset.
An invalid ledger or staged batch stops polling and is left in place for
diagnosis. Do not delete these files to clear an error: that can lose change
history and lead to duplicate entries.

`gateway.json` is atomically replaced after each cycle. Times are UTC;
`committed_through` is the latest committed publication time, or null before
the first publication. `sources` maps each instance name to its `kind` and
canonical `base_url` (including any nondefault port and relative root).
`repositories` uses `<instance>:<repo>` keys. GitHub keeps its bare-repository
checkpoint keys and existing entry and ledger keys. Per-repository success
and rate are null until known in the current process, and an empty `last_error`
means no current error.
The poll interval is a duration string. See the shared
[schema-1 fixtures](testdata/contract/) for exact field names and types.
GitHub's rate-limit and polling headers may delay a request beyond the
configured interval; conditional response caches are kept only in memory.

## Model broker

To enable the model route, add a `broker` object to the gateway config:

```json
{
  "socket": "/srv/niwa/shared/model/anthropic.sock",
  "isolation": "container",
  "model_key_file": "/run/niwa-credentials/anthropic-key",
  "max_run_tokens": 2000000,
  "host_cap_tokens": 10000000
}
```

Use a scoped Anthropic API key, separate from the GitHub token. The key file
must be in the gateway's private credential volume, mode `0600` or stricter.
For OpenAI Responses, set `openai_key_file` to a separate private OpenAI API
key. Configure either or both key files; the two providers share one socket
and host cap.
Run the gateway in a container or as a separate user to keep the key out of
the Emacs user's reach. Desktop model brokers may also use `same_user`:
unrestricted Emacs sessions running as that user can read the key. `isolation`
declares the deployment mode, not the result of an isolation test. This desktop
option does not enable the forge broker.

`grants/` and `grants-status/` sit beside the inbox on the shared volume.
Provision ownership and group access before starting a split-user deployment:

| Path | Writer | Reader |
| --- | --- | --- |
| `grants/` (and each grant file) | Niwa host | Gateway |
| `grants-status/` and socket directory | Gateway | Niwa host via shared group |
| `inbox/` entries and `gateway.json` | Gateway (`0640`) | Niwa host via shared group, which claims entries |
| `state_dir` | Gateway only | Gateway only |

Use shared-group setgid directories (for example `2750`), group-readable grant
files, and parent directories that do not let an untrusted process replace
these paths. The gateway writes status files, inbox entries and the heartbeat
as `0640`, and the listener as `0660`. The host claims entries by renaming
them, so give its group write access to `inbox/new` and `inbox/cur` (for
example `2770`). Grant writers must publish
by atomic rename. Pass only the socket, not its parent, credentials, grant
directories, or inbox, into a restricted adapter box. Do not mount the broker
socket in its tool sandboxes.

Run `M-x niwa-claude-code-restricted-self-test` on the Emacs host after
configuring the model route. It sends one fixed, billable Sonnet 4.6 request
through the isolated adapter, without the owner's Claude login. Niwa records
the result in `$XDG_STATE_HOME/niwa/restricted-acp-self-test.json` (default
state root `~/.local/state`) and tests new runtime installations automatically
when the broker is healthy. A restricted launch requires a fresh gateway
heartbeat and a passing record for the current CLI, adapter and socket. It
does not send a test request to repair a missing or stale record.

Niwa's grant writer uses `niwa-model-grant-limit` for the requested allowance
(2,000,000 weighted tokens by default, capped by `max_run_tokens`). Each
adapter process gets a fresh nonce and a grant named by its SHA-256 hash.
The grant is published before spawn, renewed hourly with a 24-hour expiry,
and removed when the process closes. Process replacement revokes the old grant
first; it does not reset the root run's accounting. Niwa displays the gateway's
last observed weighted spend and effective limit in the root session status.

[`inbox/gateway.json`](testdata/contract/heartbeat-broker-v1.json) reports
`broker.socket`, `broker.isolation`, and `broker.routes` with `up` and
`key_configured` for each configured route. Both accept POST only, with a 32 MiB
body limit. They use gateway credentials instead of client authorization and
never follow redirects.

| Route (heartbeat and grant) | Path | Provider contract |
| --- | --- | --- |
| `model` | `/v1/messages` (also literal `?beta=true`) | `max_tokens`; forwards `Anthropic-Version` and `Anthropic-Beta` |
| `openai` | `/v1/responses` | `max_output_tokens`, `store: false`; gateway Bearer key |

Only inline input and client-defined tools are admitted. The OpenAI route
accepts text and inline images, not files, remote content references, saved
response IDs, provider-hosted tools or MCP servers.

[`model-grant-v1.json`](testdata/contract/model-grant-v1.json) describes a grant
file named `<lowercase SHA-256 of X-Niwa-Run>.json`. `session_id` identifies the
adapter's session, `allowance` identifies its root run, and `run_key` is for
display only. Both model routes require `model` and `limit`, and only accept
grants that name the requested route in `routes`.
Deleting a grant prevents the next request, but does not stop a stream already
admitted. Children and replacement grants on the same allowance share one
budget. The broker holds at most four requests across all allowances, including
body readers, waiters and active requests. Excess requests are refused before
reading their bodies. An admitted body waits for its allowance's current call
to settle for at most five minutes. Both refusals return `429` with `Retry-After`
without spending.

[`model-status-v1.json`](testdata/contract/model-status-v1.json) describes
`grants-status/<allowance>.json`. The gateway records admission before sending
the request, and settles usage before returning a JSON response or sending the
terminal stream event. Input and output each weigh 1, cache creation 1.25, and
cache reads 0.1. OpenAI cached tokens are subtracted from input and billed as
cache reads; reasoning is already included in output. A run
at its limit stops on the next request. An interrupted or unaccounted request
holds the allowance as `usage_unknown`. Spending refusals return `403` with
error type `budget_exhausted`, `usage_unknown`, `host_cap_reached` or
`allowance_retired`. After 30 days without a request, the gateway expires the
detailed status but keeps a private retirement marker. A new grant for that
allowance cannot reopen its budget.

The host cap uses confirmed usage over a rolling 24-hour window plus durable
admission reservations shared by both providers. The broker estimates inline
input from body size and reserves `max_tokens` or `max_output_tokens` for output;
unaccounted requests keep their
reservation through the window, including after a crash. This is a token cap,
not an exact provider bill: the input estimate is not a provider-guaranteed
bound. Set the provider-side spend limit as a backstop. Keep
`model-spend.json` and `model-retired-*.json` in `state_dir`, and
`grants-status/` across restarts; deleting them loses accounting evidence.

For hermetic tests only, start `niwa-gateway -config PATH -test-mode` with
`broker.test_upstream` set to a loopback HTTP origin with an explicit port.
The executable skips GitHub polling in this mode and refuses a configured
broker without the fake upstream. The fake origin handles both paths if both
routes are configured. Outside `-test-mode` the origins are fixed to
`https://api.anthropic.com` and `https://api.openai.com`.

## Owner devices

Add this optional `owner_devices` object inside `broker`:

```json
{
  "socket": "/var/lib/niwa/owner-device.sock",
  "admin_socket": "/var/lib/niwa-owner-devices/admin.sock",
  "state_dir": "/var/lib/niwa-owner-devices"
}
```

Use `container` or `separate_user` broker isolation. Keep `state_dir` on a
gateway-only persistent volume, owned by the gateway user and mode `0700`.
The admin socket inside it is `0600`; **never mount the directory or admin
socket into Emacs or any run**. Give the Emacs host access only to the `0660`
carrier socket, in a gateway-owned directory that only the gateway can write.
Protect the parent paths against replacement. No owner-device state goes into
the inbox. Preserve `state_dir/registry.json` (mode `0600`); it holds the stable
host ID and active keys. An unreadable or invalid registry stops startup rather
than resetting it.

Run the following on the server shell with access to the gateway's admin socket:

```sh
admin=/var/lib/niwa-owner-devices/admin.sock
niwa-gateway -owner-devices code -owner-device-socket "$admin"
niwa-gateway -owner-devices list -owner-device-socket "$admin"
niwa-gateway -owner-devices activate -owner-device-socket "$admin" -fingerprint "$fingerprint"
niwa-gateway -owner-devices remove -owner-device-socket "$admin" -fingerprint "$fingerprint"
```

`code` prints 16 space-separated words; use that one line as the payload for a
local QR encoder if needed. The code is valid for 10 minutes and at most five
attempts. A successful proof consumes it and creates an inactive candidate,
visible only as a `pending FINGERPRINT` line in `list`, until the original
deadline. Set `fingerprint` to the exact value shown by the viewer and compare
it against the shell before activating. `list` also prints an
`active FINGERPRINT` line per active key. Fingerprints are the first 16 bytes of
SHA-256 of the public key, upper-case hex in groups of four separated by `-`.
If all browsers have lost their keys, request another code: it replaces any
old code/candidate, not the active keys. Remove lost keys explicitly.

The carrier accepts `POST /v1/owner/device`, with a JSON body up to 12 KiB:

| `action` | Other fields | Success |
| --- | --- | --- |
| `state` | none | `{host, devices: [{key}], pending: [{key, challenge}], bootstrap?: challenge}` |
| `bootstrap` | `key`, `challenge`, `proof` | `{}` (shell activation still required) |
| `request` | `key` | `{}` (creates or reuses a 10-minute pending challenge, with an active device required) |
| `add` | `key`, `signer`, `challenge`, `proof` | `{}` |
| `prepare-remove` | `key`, `signer` | `{challenge}` (10 minutes) |
| `remove` | `key`, `signer`, `challenge`, `proof` | `{}` |
| `prepare-sign` | `payload` (typed object) | `{payload}` (canonical JSON string with host and fresh challenge) |
| `submit-sign` | `payload` (that exact string), `signer`, `proof` | `{}` (verified and consumed; a mandate is also committed) |

Each of the active and pending lists is capped at 64; replies are under 16 KiB.
The admin route is not available on the carrier. Carrier errors use the broker
JSON error envelope. `bootstrap_refused` requires a fresh shell code;
`no_enrolled_device` requires shell recovery; `device_proof_refused` means
refresh the device state before trying again. Only the owner-validated viewer
connection should use this carrier; a carrier caller cannot activate a key
without an enrolled device's proof or separate shell activation.

Host IDs and challenges are 32 bytes, `key` and `signer` are 65-byte uncompressed
SEC1 P-256 keys, and all use unpadded base64url, as do proofs. Authenticate the UTF-8 bytes
`niwa-owner-device-v1\nACTION\nHOST\nCHALLENGE\nKEY` (literal newlines, none at
the end). `bootstrap` uses HMAC-SHA256 with the 16 raw code bytes as the key;
the high nibble selects a prefix, the low nibble a suffix, concatenated with
no delimiter. The ordered lists are:

```text
ash blue bright clay cloud dawn dusk fern frost gold green grey oak red snow white
bank bell bird brook cliff field fish hill leaf moon peak pine reed rock shore stone
```

`add` and `remove` use WebCrypto ECDSA SHA-256 with 64-byte raw `r || s` proofs.
The signer must be active and cannot remove itself. Mutations are serialized;
challenges do not survive restart. An accepted bootstrap candidate and active
key changes are committed by atomic rename and directory sync before success.
If a write fails, the registry stops serving until restart; an interrupted
client can check the shell list or carrier state instead of assuming success.

### Signed mandates and one-call approvals

Mandate signing requires an isolated gateway with an available forge route
and at least one active enrolled device. The host independently checks the
fresh `gateway.json` forge advertisement before offering a card or launching.
In `broker.owner_devices`, set `build` to the current deployment release ID
and `viewer_origin` to the exact HTTPS origin (no trailing slash). Change the
build ID when the tested deployment changes. Keep both configuration and the
matching `state_dir/live-admission.json` outside Emacs' write authority. The
deployment operator records a real-device pass there, for example:

```json
{"build":"release-123","viewer_origin":"https://viewer.example","device":"iPhone","browser":"Safari","result":"pass"}
```

Install the record atomically with mode `0600`, readable by the gateway. A
missing or mismatched record denies signing and resumption without disabling
device enrollment or ordinary proposals. Hosts cannot override build or origin
in a request. The gateway inserts `build` and `viewerOrigin` in the exact
payload it offers for signing; the viewer must be on that origin.

The payload has `kind` (`mandate` or `approval`), `mandateId` (the assignment
ID), positive `version`, `repository` (`owner/repo`), exact `thread`, `operation`
(`merge` or `dispatch`), and `expiresAt` (Unix seconds). For `merge`, include
`base` and `method` (`merge`, `squash` or `rebase`); a mandate also carries
`authors`, while an approval gives `author`, `pr`, and the full `head` SHA.
For `dispatch`, a mandate lists up to eight `workflows`. Each entry has
the `workflow` filename, `ref`, `refKind` (`branch` or `tag`), `refMode`
(`evolving` or `reviewed`), and `inputs`. Each input is a fixed value or a
nonempty array of allowed values. The one-call approval has these fields
directly and chooses one value per input. Values are bounded printable ASCII
strings, booleans, or safe integers; `niwa_op` is reserved for the broker.
An evolving ref may move. Reviewed mode requires a tag that GitHub reports
as an immutable published release, not a branch or an ordinary tag.

A mandate can also explicitly include `standing`, for its one operation:
`{"kinds":["pr_opened"],"authors":[49699333],"dailyCap":1}`. The authors in
this object are numeric GitHub IDs of approved **event senders**, separate
from the merge mandate's list of PR author logins. Omitting `dailyCap` removes
the daily cap; omitting `standing` requires a tap for every write.

The gateway adds `host` and `challenge`. Sign the UTF-8 bytes of
`niwa-owner-approval-v1\n` followed by the exact returned JSON string (up
to 4 KiB); send an ECDSA SHA-256 proof in the same raw format as device
proofs. The gateway compares the exact challenge bytes, verifies the active
key, rechecks expiry, scope and version, and consumes the challenge under
the device registry lock. Challenges are held for at most five minutes and
lost on restart. A refusal requires a fresh signing request.

New mandates require `format: 2` and a signed `binding` of
`{"name":"github","kind":"github","baseUrl":"https://github.com"}`.
Already signed mandates with neither field are GitHub.com-only. Verification
uses the original payload and proof; the gateway does not rewrite either.

On the same host-only carrier, `mandate-support` takes no payload (or `{}`).
`mandate-status`, `mandate-pause`, `mandate-resume`, and `mandate-revoke`
take `payload: {"mandateId":"assignment-id","version":1}`. Status returns
the exact signed `payload` string only for the current unexpired, unpaused,
unrevoked version with an active signer and matching deployment. The other
actions return `{}` on success and do not require a device signature. Pause
and revoke still work when support is lost. Submission stores a mandate
paused; the host attaches it to the existing assignment before resuming it,
so a lost submit response leaves no active mandate. After pause, resume preserves
the mandate signature but requires a fresh challenge for each one-call
approval. The gateway orders pause acknowledgement against starting either
write under the registry lock; an already-sent write may still land.

Preserve `mandate-*.json` in `state_dir`: each atomically stores the latest
signed version and its pause or revocation state. Never delete these files to
revoke: a revoked, expired, or superseded version never falls back to an older
one. A new signed version must increase the version number. Device-carrier
submission does not authorize an independent forge write. Merge and dispatch
consume the one-call challenge on the forge socket, with the original signed bytes.

## Forge broker

Add this optional `forge` object inside `broker` for GitHub proposals:

```json
{
  "socket": "/srv/niwa/shared/forge/github.sock",
  "pat_file": "/run/niwa-credentials/proposal-agent-pat",
  "repositories": {
    "owner/project": {
      "fork": "agent/project",
      "agent_id": 123,
      "base": "main",
      "branches": ["niwa/s/*", "niwa/a/*/*"],
      "operations": ["push", "pr_open", "pr_update"]
    }
  }
}
```

For public repositories, use a classic proposal PAT with only `public_repo`
and `workflow`. Store the proposal PAT on the gateway's private credential
volume with mode `0600` or stricter. The forge listener requires
`broker.isolation` to be `container` or `separate_user`. Verify that Emacs
cannot read that volume; the setting alone does not establish isolation.
The model and forge socket
directories must be disjoint; grant
the Niwa host access to both, but **never mount the forge socket or its
directory in a run or ACP box**. The heartbeat advertises `broker.forge_socket`
and `broker.routes.forge.{up,key_configured,app_configured}`. App credentials
are configured separately from the propose PAT. The production origins are
`https://api.github.com` and `https://github.com`, with no redirects. A
`test_upstream` override is only accepted under `-test-mode` and must be a
loopback HTTP origin. See [the cutover procedure](../docs/propose-checks.md#cut-over-github-to-the-broker).

`POST /v1/forge/read` takes `schema: 1`, `repository`, and a `kind` on the
host-only socket. `check` returns bounded readiness facts (identity, public
repository permissions, fork parent and access, and configured base). A
missing fork on an upstream that allows forking is ready with
`fork_needed: true`. `ref`
takes a `side` (`upstream` or `fork`) and `branch`; `pull_request` takes a
positive `number`; `branch_pull_request` takes a configured proposal `branch`.
These are read-only and use static repository policy, not write grants.

The host sends `POST /v1/forge/operations` over the forge socket with one
`X-Niwa-Run` header. Publish a fresh [forge grant](testdata/contract/forge-grant-v1.json)
as for model grants, with only `routes: ["forge"]`, no `model` or `limit`, and
at most five minutes remaining. Its scope must match the repository, thread,
operation kind and at least one of branch and head. If both are supplied,
both must match. Static repository keys are lowercase. Branch patterns use Go
`path.Match` (a `*` does not match `/`). `pr_open` names the configured fork
and base plus the approved title and body; it never grants maintainers write
access to the fork. `pr_update` only PATCHes title and body on the open PR
matching the configured agent, fork, base and reviewed head.
`fork` names the configured fork and creates it in the bot's namespace from
the upstream; any policy that permits `push` permits it. Its grant must name
the approved branch and head, and it is `done` once the fork exists with the
upstream as its parent.

An [operation](testdata/contract/forge-operation-v1.json) has a retry-stable,
repository-scoped ID bound to its content. Keep `forge-*.json` in `state_dir`
across restarts: intent is durable before writes, and outcome is durable before
receipt publication. A replay returns the recorded outcome without another
upstream request; a changed payload under the same ID returns `409`
(`operation_conflict`). Pending entries are observed on an authorized retry
or before a new write on their thread; they are never resent. Use
`POST /v1/forge/receipt` with the same operation and a fresh grant to reconcile
without sending a write. An exact open PR on the reviewed head and base, with
approved text, means `done`. Absence (for open) or previous text (for update)
means `not_done` only if the write is known not to land. Otherwise the outcome
is `outcome_unknown` and further writes on the thread are held (`409`,
`thread_held`). The broker reads before and after PATCH. GitHub offers no
conditional PR PATCH, so the broker also reads the PR's body edit history
(`userContentEdits`) and title renames through GraphQL just before and after
it. If someone other than the bot edited either one after the pre-read and
before the PATCH, the broker records `collision` and Emacs notifies the owner
to restore their edit from the PR's edit history. With
`forge.restore_github_collisions: true` the broker instead restores the title
and body that were in place just before its PATCH and adds
`reason: "restored"`. That restore takes the body from GraphQL's
`UserContentEdit.diff`, which GitHub documents only as "a summary of the
changes", so leave the setting off until the E10 live check confirms that
`diff` is the full body.

On GitLab 19.7 and later, whose merge request response includes
`lock_version`, an update sends the `lock_version` it read; GitLab's `409`
leaves the edit in place and is `collision` with `reason: "kept"`
(`lib/api/merge_requests.rb`, gitlab-org/gitlab commit `8d900f2a`). An older
instance gets the same detection as GitHub without a restore: the broker
compares the merge request's "changed title" and "changed the description"
system notes just before and after its update, and an edit by someone other
than the bot before its own change is `collision`. A `collision` is final,
does not hold the thread, and is never resent: Emacs keeps the approved text
in its publication record and the owner decides whether to approve it again.

The credential-free [receipt](testdata/contract/forge-receipt-v1.json) is both
the `200` response and `forge-receipts/<digest>.json` next to `grants-status/`,
where `digest` is lowercase SHA-256 of `lowercase(repository) + "\n" + operation_id`.
A push the forge definitely refused for lack of the token's `workflow` scope
adds `reason: "workflow-scope"`; the receipt never relays forge text.
For a GitLab instance the repository part is `instance + ":" + lowercase(path)`.
Give the host group read access to `forge-receipts/`; the gateway writes receipts
as `0640` and prunes them after 30 days without a write. Receipt pruning does
not remove ledger evidence, and a replay can restore a missing receipt.

### Propose on a GitLab instance

GitLab proposals use the same routes, grants, ledger and receipts. Add the
instance under `forge.instances`, keyed by the name of a configured `gitlab`
source; the broker takes the base URL and CA bundle from that source:

```json
"instances": {
  "lab": {
    "token_file": "/run/niwa-credentials/lab-proposal-bot",
    "repositories": {
      "team/project": {
        "fork": "bot/project",
        "agent_id": 42,
        "base": "main",
        "branches": ["niwa/s/*", "niwa/a/*/*"],
        "operations": ["push", "pr_open", "pr_update"]
      }
    }
  }
}
```

The token is the bot's personal access token with `api` (no `sudo` or
`admin_mode`). It must differ from the source's polling token and from
every other broker credential. The fork is the bot's same-name project, and
the broker creates it on the first approved publication if it is missing,
forking is enabled and the bot may create a project. The heartbeat lists
instances that have a propose credential in `broker.routes.forge.instances`.

Grants, operations, reads and receipts for a GitLab instance carry its name
in `instance`. An absent `instance` means only the built-in `github`, so the
GitHub contract bytes are unchanged. An explicit `"github"`, an unconfigured
name, or a grant for another instance is refused before any GitLab request.
A GitLab grant also names, in `forge.destination`, the base URL that the host
checked against the heartbeat. The broker refuses each write whose grant
names a different URL from the configured source.
Merge and dispatch requests take their instance from the thread key
(`<instance>:<project>/merge_requests/<iid>`). Each ledger entry records the
instance's base URL. If the configured URL changes, a pending entry is held,
and the broker does not reconcile it against the new server.

`check` applies the Emacs route's GitLab rules with the bot token: own user,
own token, `enterprise: false` metadata, effective upstream membership and
project permissions at most Reporter with no custom role, a protected default
branch the bot cannot push, and a fork whose parent is the upstream. It also
returns the bot's `commit_email`. This is `null` when GitLab reports only the
primary address, because the broker never returns that address. The check
also returns `ci_config_path`, the instance `version`, and the token's
`token_id` and `token_expires_at`. A refusal still returns the expiry facts
and `credential_rejected` for the host's expiry notice.

The broker finds a merge request by source project, branch and target project.
It opens the merge request from the fork with `allow_collaboration: false`,
and updates only title and description. Pushes use the same ref inspection
as GitHub and send the bot token to the instance's Git endpoint with Basic
authentication. A `409` from GitLab on open (another open merge request uses
the branch) counts as a definite rejection.

### Use a standing authorization

For merge or dispatch, send `action: "standing"` with the usual typed
approval intent in `payload`, but without a signing challenge or proof. The
fresh forge grant must additionally name `mandate_id`, `mandate_version`,
and `inbox_entry_id` inside its `forge` scope. The broker loads the current
signed mandate and matches the gateway's private publication evidence against
its repository, thread, event kinds and sender IDs. A merge also requires the
event head to equal the pinned head. All other merge and workflow checks still
apply.

The operation ledger records each use before sending the write. It permits
one use per event ID per operation, and counts uses against the mandate's
cap across versions for the current UTC day. An uncertain or rejected write
does not refund a use. If no qualifying standing authorization exists,
`403 approval_required` means the host can offer a one-call approval. Do not
fall back on a lost response: reconcile the original operation instead.
Owner-session requests always use a one-call approval. Standing actions use
the same receipts and outcome notices as one-call actions.

### Push the approved commit

On the forge socket, use `/v1/forge/git` as the Git smart-HTTP remote path.
Send `X-Niwa-Run` and `X-Niwa-Operation` (the retry-stable operation ID) on
both Git requests: `GET /v1/forge/git/info/refs?service=git-receive-pack` and
`POST /v1/forge/git/git-receive-pack`. The socket is not a TCP Git remote.
The host transport must carry the HTTP requests over that Unix socket.

Use a [push grant](testdata/contract/forge-push-grant-v1.json) with `push`
in `forge.operations`, an exact `branch`, the approved SHA-1 in `head`, and
the previously recorded SHA-1 in `lease` (40 zeroes for a new ref). Push only
`<head>:refs/heads/<branch>` with `--force-with-lease=refs/heads/<branch>:<lease>`
(an empty Git lease argument expects an absent ref). The broker advertises
only that branch and accepts exactly one matching create or update command.
It builds the authenticated request for the configured fork and streams the
pack. It does not support deletes, tags, push options, or other Git services.

Whether Git succeeds, fails, or loses the connection, obtain the durable
outcome from the receipt file or `GET /v1/forge/git/receipt` with the same ID
and a fresh matching grant. If Git sends no push because the branch is already
at the approved SHA, use the GET to record and publish `done`. Without existing
intent or an exact approved SHA, the GET returns `404`. Operation ID conflicts
and thread holds still apply. For existing intent, the approved remote SHA
means `done`. The lease SHA (or absence for a new branch) means `not_done` only
if the write is known not to land. Anything else is `outcome_unknown` and holds
further writes on the thread. Recovery never sends another push. The Git response
reports only the broker's conclusion, not raw upstream diagnostics.

### GitHub App setup and readiness

For niwa-host deployment, create a private GitHub App (webhook inactive) and
install it only on the selected repositories. Approve permission changes on
the installation after editing the App. Do not add the App to any ruleset
(including organization or enterprise rules) or branch protection bypass list.

| Target operation | Repository permissions requested for its token |
| --- | --- |
| `merge` | Contents: write; Pull requests: read; Administration: read |
| `dispatch` | Actions: write; Contents: read; Administration: read |

Give the App only the permissions needed for the operation types the host
will use. GitHub adds Metadata: read. Administration read is for inspecting
protection; the broker does not request Administration write. Generate the
private key in the App settings. On the host, install the downloaded RSA PEM
as mode `0600`, readable only by the gateway user, in the gateway-only
credential volume. Mount the volume read-only into the gateway, not into
Emacs, the viewer, or a run. Configure `broker.isolation` as `container` or
`separate_user` and verify that the Emacs user cannot read the key. Set
`broker.forge.app_id` to the numeric App ID and `broker.forge.app_key_file` to
the absolute path inside the gateway. Never put the PEM in the config, flags,
or environment. With no propose routes, omit `pat_file` and list the App's
repositories with empty policy objects, e.g. `"repositories":{"owner/project":{}}`.

For a card check, use `POST /v1/forge/app-check` on the same host-only socket
with `{"repository":"owner/project","kind":"merge"}` (or `"dispatch"`).
Use one `X-Niwa-Run` header for a live forge-only grant scoped to that
repository and target kind. A `200 {"ready":true}` confirms installation,
operation permissions and no observed bypass. `409` reports a configuration
refusal (install the App, grant the named permission, or remove the bypass);
`503` reports checks that could not be completed. These use the same JSON
error envelope as the other broker routes. The check is not write approval
and publishes no operation receipt. `app_configured` only reports that the
gateway loaded a key; it does not mean the repository is ready.

The gateway signs a short-lived App JWT for installation lookup and minting,
then uses a fresh, one-repository token to inspect bypasses. It verifies both
inherited and repository rulesets and legacy branch protection rules, including
wildcard rules. Missing or truncated bypass evidence fails closed. It revokes
the token even when the check fails or the caller disconnects. If the gateway
dies or loses the mint response before it learns the token, GitHub's one-hour
expiration is the backstop. The key, JWT and tokens are never returned or
persisted by the broker. This check grants no merge or dispatch write.

### Merge an approved pull request

Send `POST /v1/forge/merge` on the forge socket with `X-Niwa-Run` naming a
fresh forge-only grant scoped to the exact repository, PR thread, `merge`
operation and head SHA. The JSON body contains `schema: 1`, `operation_id`,
`repository`, `thread`, and the one-call approval's canonical `payload`
string, `signer` and `proof`. Preparing the signature alone makes no forge
write. A changed head returns 409 and needs a new request.

The broker verifies the current mandate and device, mints and checks an App
token for that repository, reads the PR, and persists the intent before it
sends `PUT /repos/{owner}/{repo}/pulls/{number}/merge` with `sha` and the signed
method. GitHub enforces branch rules and reviews. The merge API pins the head,
not the base: the broker checks the base before and after the write and
records an incident hold, including the actual base, if it no longer matches.

The ledger distinguishes confirmed, observed, not done, waiting for review,
unknown and incident outcomes. For an unknown outcome, send the same ID,
repository and thread with `action: "reconcile"` or `action: "close"`, a fresh
forge grant, and no signature fields. Reconciliation only reads GitHub;
closing does not retry the merge or erase an incident hold. Closing first
reads the pull request once: if it now targets another base, the entry
becomes an incident hold instead of closed (on GitLab too).

### Dispatch a signed workflow

The workflow must declare `workflow_dispatch.inputs.niwa_op` as `string`
and use `${{ inputs.niwa_op }}` in `run-name`, with the marker separate from
other text (for example `run-name: Deploy ${{ inputs.niwa_op }}`). Declare
all other dispatch inputs in the signed scope, even if they have defaults.
The broker checks the workflow at its explicit branch or tag on the card,
at assignment launch, and again before sending. An evolving ref can move
between check and send; the owner is approving that ref, not a specific revision.

Send `POST /v1/forge/dispatch` with a live grant for the exact repository and
thread, `forge.operations: ["dispatch"]`, and no grant branch, head, or lease.
The request contains `schema: 1`, `operation_id`, `action: "dispatch"`,
`repository`, `thread`, and the challenge's exact `payload`, `signer`, and
`proof`. The broker verifies them against the active mandate and consumes
the challenge at the write boundary. Use `action: "reconcile"` or `"close"`
with the same ID and a fresh grant, omitting the three proof fields. Neither
recovery action dispatches a workflow.

The broker records intent before the request. A returned run ID is recorded
as `run_id`. Otherwise, only a unique matching marker in `display_title`
for the App actor, `workflow_dispatch` event, and a run created since intent
counts as evidence. If it cannot prove the outcome, the broker holds the
thread as `outcome_unknown`, with up to 20 `candidate_runs` IDs. The owner can
reconcile with later evidence or close without retry. A restart restores
recent missing receipts from the ledger, projecting an interrupted request
as unknown, never resending it. A `done` receipt means **workflow run
created**, not workflow succeeded. Keep secrets out of input values.

### Merge and operate on a GitLab instance

GitLab merges and pipeline runs use one standing project access token per
project, in the gateway-only credential volume. It is not minted per
operation, unlike the GitHub App token. List it under the instance; a
`token_file` and `repositories` are needed only for propose:

```json
"instances": {
  "lab": {
    "apply_token_files": {"team/project": "/run/niwa-credentials/lab-team-project-apply"}
  }
}
```

Create the token in the project under **Settings > Access tokens** with only
the `api` scope (GitLab has no narrower scope that can merge or create a
pipeline) and an expiry date. Give it the Developer role when the target's
merge rule allows Developers, and Maintainer only otherwise. One token serves
merge and operate. It must differ from every other broker credential. Install
the file as mode `0600`, readable only by the gateway user. Instances named
`github` or `github.com` are refused. The heartbeat lists instances with such
tokens in `broker.routes.forge.apply_instances`.

Rotate by hand: create the replacement at the same role and scope, swap the
file, restart the gateway, then revoke the old token. A forge read
`{"schema":1,"kind":"apply_check","instance":"lab","repository":"team/project"}`
returns `ok`, `token_id`, `token_expires_at` and `credential_rejected` (and a
`reason` and `fix` on refusal), which the host shows in its credential expiry
notice.

When a card is signed or resumed, and before every write, the broker reads
the following with the token and refuses with one fix per case:

| Refusal | Cause |
| --- | --- |
| `target_unprotected` | The target branch is unprotected, or no protected branch rule matches it. |
| `target_pushable` | The token's role, or the branch read for the token, may push (and so force-push) to the target. |
| `bot_in_branch_rule` | The token's bot user is named in a push, merge or unprotect rule. |
| `merge_not_allowed` | The token's role cannot merge into the target. |
| `apply_role_too_high` | The token is Maintainer although Developers may merge. |
| `apply_role_invalid`, `apply_token_invalid`, `apply_token_rejected` | Not a Developer or Maintainer project bot, a scope other than exactly `api`, revoked, expired, unknown expiry, or rejected. |
| `pipeline_variables_role` | Operate only: the project's minimum role for pipeline variables is above the token's role. The gateway never changes it. |
| `rules_unreadable` | Any of the above could not be read with the token, including more than 100 protected branch rules. |

Whether GitLab lets a Developer token read protected branch rules and the
pipeline-variables setting is not yet verified on a live instance; the
broker fails closed until it can.

Signed GitLab mandates and approvals carry `format: 2` and a `binding` of
`{"name","kind":"gitlab","baseUrl"}`. The broker accepts them only when the
binding names the thread's instance and that instance's configured base URL.
Unbound (legacy) signatures retain their bytes and authorize only `github`
at `https://github.com`. Merge authors are numeric GitLab
user IDs, and the method is `merge` or `squash`. A merge sends
`PUT /projects/:id/merge_requests/:iid/merge` with `sha` set to the signed
head and never requests auto-merge. The broker reads the target branch,
author, head and `diff_refs` before the write and again after it. A target
other than the signed base, before or after, is an incident hold, because
GitLab cannot pin the target. A retarget between the pre-read and the merge
can land on another branch before the broker detects it. A Developer token
can reach unprotected branches or branches that allow Developer merges; a
Maintainer token can also reach branches that allow Maintainer merges. A
`200` that did not merge at once stays
`outcome_unknown`.

An operate scope names a protected branch `ref` (`refKind: "branch"`,
`refMode: "evolving"`, no `workflow`) and string `inputs`, which become
pipeline variables. The broker creates one pipeline on that ref with those
variables plus `NIWA_OP`, and records the returned pipeline ID as `run_id`. A
lost response is reconciled only by exactly one API pipeline of the token's
bot on that ref, created since the intent, whose `NIWA_OP` variable equals
the operation's marker. Otherwise the outcome is unknown, and the pipeline
is never created again. Standing authorizations require gateway event
evidence from the same instance (`source` in the evidence record).

The apply token is never used for Git: pushes use only the propose bot's
token, and an instance without one has no push route.

The checks prove only that the token cannot push to the signed target and
that its bot is named in no protected branch rule. The `api` scope still lets
the token push to unprotected branches (including merge request source
branches), run pipelines on unprotected refs, and edit issues and merge
requests; a Maintainer token can also change branch rules and CI settings,
undoing what was checked. The broker makes none of these calls, so this is the
reach of a compromised gateway credential: keep the token in the
gateway-only volume and prefer the Developer role.
