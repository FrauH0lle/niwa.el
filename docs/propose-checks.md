# Forge proposal setup and readiness

Niwa publishes committed changes as change requests (pull requests on
GitHub). The setup below is for GitHub. Preflight makes only authenticated
reads and never creates a fork or changes repository settings.

Elisp dispatches GitHub's protocol, Git authentication, thread keys and
change request links through `niwa-forge.el`. The proposal publisher still
owns approval and recovery; the forge methods do not change saved proposal
or dispatcher records.

## Set up the optional bot account

1. Create a dedicated GitHub machine user. Do not give it push, maintain, or
   admin rights through a collaborator role, team, or organization default.
2. As the machine user, create a **classic** personal access token with an
   expiry and the `public_repo` and `workflow` scopes. Do not grant broader
   scopes such as `repo`.
   Private organization assignments stay at `report` until the owner
   explicitly chooses a credential policy for private repositories. Private
   personal repositories are not supported.
3. Niwa creates the bot's same-named fork on the first approved publication
   if it does not exist. You may instead create it yourself. In either case,
   Niwa verifies its owner, immediate parent, and push access before pushing.
4. Put the token in a local, file-backed Emacs `auth-source` entry, preferably
   `~/.authinfo.gpg` with mode `0600`. The default lookup is `api.github.com`,
   the configured bot account, and port `https`. For example:

   ```text
   machine api.github.com login my-proposal-agent port https password TOKEN
   ```

   Set `:auth-source-host` for the `github` instance to select a different `machine` entry
   without changing the forge endpoint. Keep this file and token out of
   checkouts, process arguments, and the host's exported environment.
5. In your host Emacs configuration, set the account, your commit author
   identity, and the upstream for each workspace that needs owner-session
   proposals. Niwa does not consult the checkout's `origin` for this setting.

   ```elisp
   (setq niwa-forge-instances '(("github" :agent-login "my-proposal-agent"))
         niwa-propose-author-name "My Name"
         niwa-propose-author-email "12345+my-login@users.noreply.github.com"
         niwa-propose-workspace-repositories
         '(("/absolute/workspace/path/" "github" . "my-login/project")))
   ```

   Your commit author email is visible in published history. For privacy,
   use the exact noreply address shown in your GitHub email settings.
6. On upstream default branches, disable force pushes. This is a recommended
   repository setting, not a condition the preflight sets or relies on.

## What the preflight verifies

| Authenticated REST read | Evidence |
|---|---|
| `GET /user` | The token identifies the configured account. A bot token has only `public_repo` and `workflow`. |
| `GET /repos/{owner}/{repo}` | The bot has no upstream write access and external change requests are allowed. The owner path instead requires upstream push access and an enabled change request feature. |
| `GET /repos/{bot}/{repo}` | Either the bot owns and can push to the fork and its immediate `parent` matches the upstream, or the fork is absent and can be created. |

The [repository read endpoint](https://docs.github.com/en/rest/repos/repos#get-a-repository)
provides this caller permission evidence without the privileged
`/collaborators/{username}/permission` lookup. If the API omits required
evidence or the token cannot see the repository,
preflight refuses and returns a setup action. Readiness is a point-in-time
check, not proof GitHub will accept a particular push or pull request.

The ordinary check result contains no credential. The host can lend the
verified token to a Git child as a destination-scoped HTTPS header without storing
it in Git config or invoking inherited credential helpers. The
[restricted child profile](permissions.md#restricted-child-processes)
excludes auth-source files and isolates `/proc`; this does not protect the
credential from unrestricted code running as the same host user.

## Publish from your own session

When you ask `Propose` to publish committed changes in an owner session that
did not take in source text, your request is the approval. Niwa publishes
without a card and puts the change request URL in the transcript. If it
creates the bot's fork, the transcript names that fork too. A session started
from a suggestion still requires an owner-only card, which names any fork
to be created. The change request body links to the source thread when there
is one; Niwa does not post a thread comment.

On the Emacs route, without a bot, set `:owner-credential (:user "my-login")`
in the `github` entry and keep the author and workspace settings above. Put an expiring fine-grained token
for that account in the matching host `auth-source` entry. Select the
upstream repository and grant **Contents: Read and write** and **Pull requests:
Read and write**; grant **Workflows: Read and write** if you publish workflow
changes. Niwa will push just the session's `niwa/s/<session-id>` branch with
an exact lease. You are both the author and committer. Without a bot account,
source-text sessions cannot publish and assignments cannot select `propose`.

For the separate niwa-host interactive Git cutover, switch project remotes to
HTTPS and use a credential helper with an expiring, repository-scoped owner
token. Keep the token and `git/HOST` on the restricted-run deny list. Verify
an interactive HTTPS push and rerun `M-x niwa-dispatcher-prove-host-credentials`
for the new credential paths before removing SSH keys, SSH configuration,
and `sshCommand` from `git/HOST`. Do not move the SSH keys to the gateway.

## Cut over GitHub to the broker

Cutover is per forge instance. `github.com` can use the gateway; this switch
does not move any GitLab instance to it. A same-user gateway must not receive
the proposal PAT; keep the Emacs publisher on that host.

1. Quiesce publication on the old route. Resolve its pending intents, or
   keep them held. Do not copy uncertain writes to the new route or replay
   an old intent with a new operation ID.
2. Set up the [gateway forge socket](../gateway/README.md#forge-broker) and
   policy on a `container` or `separate_user` gateway. From Emacs's actual
   execution identity verify that the credential volume is not readable. Do
   not mount the forge socket in any run.
3. Configure `niwa-propose-broker-forges` to include `"github.com"` in host
   Emacs. Check readiness and verify a new test proposal via the broker.
   A cut-over forge never falls back to Emacs on failure. The broker needs
   a configured `:agent-login` in the `github` entry. Like Emacs, it creates
   the bot's fork on the first approved publication. It never uses owner
   credentials.
4. Revoke the old agent PAT in GitHub and confirm it is rejected there.
   Provision the replacement only in the gateway's private volume, restart
   the gateway, verify readiness again, and delete the old auth-source
   entry. Deleting the entry alone does not revoke the credential.

The host runs the same card-time, launch and pre-publication checks via the
gateway. Each approved write uses a short-lived forge-only grant; the gateway
keeps the operation ledger, and the publication record stores its receipts as
outside actions. Recovery reads those receipts rather than inferring a write
from a forge listing. An unknown outcome stops publication and is never
retried automatically. The brokered Git push requires Git with Unix SOCKS
proxy support and libcurl 7.84 or later.

## Approve a proposing assignment

Set `niwa-dispatcher-dedicated-execution-host` to `t` only in the configuration
of a dedicated Niwa execution host. It defaults to nil, so a desktop's event
assignments stay at `report` even if owner-session `Propose` is configured.
The host still needs to pass the dispatcher engine, preset, and restricted
execution checks. This setting does not enable unattended execution.

A new event assignment defaults to `propose` only when every named repository
passes preflight on that host. Its Schedule card names the verified bot and
explains that publication awaits separate owner approval. If preflight fails,
the card defaults to `report` and explains why; an explicit `propose` is
refused rather than downgraded. Explicit and existing `report` mandates stay
at `report`. If an approved assignment loses proposal readiness, the next
launch attempt pauses it and records one notice with the failing check.

## Review a proposal from an assignment

When a run has a current `propose` mandate, `Propose` holds its committed
change on the host and frees the run slot without waiting for another model
response.
Choose **Publish** in owner notices to open the review card. Opening it does
not publish: only approving the exact diff, change request text, and destination does.
**Discard proposal** removes the pending change without publishing it.

The proposal stays listed after being seen, even if the assignment is
paused. A newer proposal on the same thread replaces it and invalidates the
old card. A source PR closed without merging ends the proposal. When the
source PR merges into the target, Niwa re-applies just the held change; it
offers fresh review, reports that the change is already included, or offers
**Start** if the changes conflict. A stopped publication explains why in the
notice. Publish becomes available again only if Niwa verifies that retrying
is safe. If an earlier forge write is unconfirmed, Niwa keeps the record
rather than overwriting or repeating the write.

## Extend your own auto-merge policy

Niwa does not merge proposals, enable auto-merge, or change branch protection.
If you already enable auto-merge for Dependabot, you can separately choose
to admit your proposal bot in that owner-controlled policy. On GitHub, match
the exact bot account and expected fork, not a title, body, or branch prefix
alone. Match successful CI to the current head of the pull request and keep
required branch checks and reviews enforced by GitHub.

Niwa's [Dependabot workflow](../.github/workflows/dependabot-auto-merge.yml)
is a metadata-only example, not a drop-in policy for fork pull requests. To
adapt it, account for the verified fork in both the workflow-run repository
filter and the head-repository/branch lookup, then validate the exact pull
request and its head before enabling GitHub's native auto-merge. Do not
checkout or execute code from the fork in the write-enabled workflow. This
uses your workflow's authority; it does not grant upstream rights to the bot.

## GitLab proposals

Configure a GitLab instance in `niwa-forge-instances` and use its name in
`niwa-propose-workspace-repositories`. Use its HTTPS base, including any
installation path, and optionally a host-owned `:ca-bundle`. A GitLab
instance publishes through Emacs until you
[cut it over to the broker](#cut-over-a-gitlab-instance-to-the-broker), even
after GitHub has moved.

For bot publishing, set `:agent-login`, numeric `:agent-id`, and
`:auth-source-host` for a dedicated regular user or service account's personal
`api` token (not a project or group access token). Give the bot no more than
Reporter upstream and no custom role. Never name it or any of its groups in
branch rules. Protect the default branch and enable forking into the bot's
namespace. The preflight requires positive evidence that custom
roles are absent; only a GitLab metadata response with `enterprise: false`
passes. On Enterprise or when the edition is unknown, use report-only or
explicit owner publishing instead. Select the bot's GitLab private commit
email or configure `:agent-commit-email` explicitly; Niwa refuses a fallback
to the primary email.

Set `:owner-credential` for owner publishing if no bot is configured and a
separate `:read-credential` with only `read_repository` for host fetches.
These are auth-source selectors rather than token strings. Do not put either
token in a workspace or run environment. Review the exact published diff:
GitLab allows project members to run a fork merge request's pipeline in the
parent project with its resources.

## Cut over a GitLab instance to the broker

Cutover is per GitLab instance and works like the GitHub cutover. Do it only
on a host whose gateway is `container` or `separate_user`. After cutover the
bot token lives only in the gateway, and Emacs never publishes to that
instance itself again.

1. Quiesce Emacs publication to the instance. Resolve or hold its pending
   intents; never replay an Emacs intent through the broker.
2. Enable forking on the upstream and let the bot create projects. The
   broker creates the bot's same-name fork on the first approved
   publication; an existing project there must be the upstream's fork.
3. Add the instance under the gateway's
   [`forge.instances`](../gateway/README.md#propose-on-a-gitlab-instance).
   Reference the existing GitLab source by name and put the current bot
   token in a file on the private credential volume. Keep `:agent-login` and
   `:agent-id` in Emacs; the gateway's policy names the same fork and agent
   ID. Restart the gateway. Check that `gateway.json` lists the instance
   under `broker.routes.forge.instances` and advertises the same base URL as
   Emacs.
4. Add the instance name to `niwa-propose-broker-forges` in host Emacs.
   Check readiness and verify a new test proposal through the broker.
5. Revoke the old bot token in GitLab and confirm the instance rejects it.
   Create a replacement personal token for the bot with `api`, put it only
   in the gateway's token file, restart the gateway, and check readiness
   again.
6. Delete the bot's auth-source entry. Deleting it alone does not revoke the
   token. Keep `:read-credential`: host fetches still use the owner's
   read-only token.

A cut-over instance refuses when the gateway is unavailable, does not list
the instance, or advertises a different base URL. Owner publishing is not
available through the broker. The broker returns the bot's commit email;
`:agent-commit-email` still overrides it, and the primary address is never
used. Token expiry reported by the broker feeds the same owner notice as the
Emacs route.
