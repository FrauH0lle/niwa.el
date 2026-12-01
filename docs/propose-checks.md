# GitHub proposal readiness

Niwa's host-side preflight checks whether a dedicated agent account can
propose a change from its fork without being able to push to the upstream
repository. The preflight makes only authenticated GitHub reads; it never
creates a fork or changes repository settings.

## Set up the agent account

1. Create a dedicated GitHub machine user. Do not give it push, maintain, or
   admin rights through a collaborator role, team, or organization default.
2. As the machine user, create a **classic** personal access token with an
   expiry and `public_repo` scope. Leave `workflow` off unless you explicitly
   want the agent to be able to push workflow-file changes. A private
   organization repository requires an approved classic token with `repo`
   scope, read access, and forking permitted by both the organization and
   repository. Private personal repositories are not supported.
3. Fork the upstream directly into the agent account, keeping the repository
   name. Niwa checks the fork's owner, immediate parent, and push access.
4. Put the token in a local, file-backed Emacs `auth-source` entry, preferably
   `~/.authinfo.gpg` with mode `0600`. The default lookup is `api.github.com`,
   the configured agent login, and port `https`. For example:

   ```text
   machine api.github.com login my-proposal-agent port https password TOKEN
   ```

   Set `niwa-propose-auth-source-host` to select a different `machine` entry
   without changing the forge endpoint. Keep this file and token out of
   checkouts, process arguments, and the host's exported environment.
5. In your host Emacs configuration, set the account, your commit author
   identity, and the upstream for each workspace that needs owner-session
   proposals. Niwa does not consult the checkout's `origin` for this setting.

   ```elisp
   (setq niwa-propose-agent-login "my-proposal-agent"
         niwa-propose-author-name "My Name"
         niwa-propose-author-email "12345+my-login@users.noreply.github.com"
         niwa-propose-workspace-repositories
         '(("/absolute/workspace/path/" . "my-login/project")))
   ```

   Your commit author email is visible in published history. For privacy,
   use the exact noreply address shown in your GitHub email settings.
6. On upstream default branches, disable force pushes. This is a recommended
   repository setting, not a condition the preflight sets or relies on.

## What the preflight verifies

| Authenticated REST read | Evidence |
|---|---|
| `GET /user` | The token identifies the configured login and has the repository scope. |
| `GET /repos/{owner}/{repo}` | The caller's `permissions.push` and `permissions.admin` are explicitly false. A non-public upstream also needs an organization owner, `permissions.pull`, and `allow_forking: true`. |
| `GET /repos/{agent}/{repo}` | The agent owns and can push to the fork, and the fork's immediate `parent` matches the upstream. |

The [repository read endpoint](https://docs.github.com/en/rest/repos/repos#get-a-repository)
provides this caller permission evidence without the privileged
`/collaborators/{username}/permission` lookup. The private fork check uses the
repository's `allow_forking` field together with the agent's existing fork;
it does not require the agent to read the organization's admin settings. If
the API omits required evidence or the token cannot see the repository,
preflight refuses and returns a setup action. Readiness is a point-in-time
check, not proof GitHub will accept a particular push or pull request.

The ordinary check result contains no credential. The host can lend the
verified token to a Git child as a fork-scoped HTTPS header without storing
it in Git config or invoking inherited credential helpers. The
[restricted child profile](permissions.md#restricted-child-processes)
excludes auth-source files and isolates `/proc`; this does not protect the
credential from unrestricted code running as the same host user.

## Approve a proposing assignment

Set `niwa-dispatcher-dedicated-execution-host` to `t` only in the configuration
of a dedicated Niwa execution host. It defaults to nil, so a desktop's event
assignments stay at `report` even if owner-session `Propose` is configured.
The host still needs to pass the dispatcher engine, preset, and restricted
execution checks. This setting does not enable unattended execution.

A new event assignment defaults to `propose` only when every named repository
passes preflight on that host. Its Schedule card names the verified agent and
explains that publication awaits separate owner approval. If preflight fails,
the card defaults to `report` and explains why; an explicit `propose` is
refused rather than downgraded. Explicit and existing `report` mandates stay
at `report`. If an approved assignment loses proposal readiness, the next
launch attempt pauses it and records one notice with the failing check.

## Review a proposal from an assignment

When a run has a current `propose` mandate, `Propose` holds its committed
change on the host. The run can finish while the proposal awaits you.
Choose **Publish** in owner notices to open the review card. Opening it does
not publish: only approving the exact diff, PR text, and destination does.
**Discard proposal** removes the pending change without publishing it.

The proposal stays listed after being seen, even if the assignment is
paused. A newer proposal on the same thread replaces it and invalidates the
old card. A source PR closed without merging ends the proposal. When the
source PR merges into the target, Niwa re-applies just the held change; it
offers fresh review, reports that the change is already included, or offers
**Start** if the changes conflict. If an earlier forge write is unconfirmed,
Niwa keeps the record rather than overwriting or repeating the write.
