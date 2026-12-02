# GitLab forge facts for niwa Spec F (GitLab support)

Planning research only; facts, not design. Target: self-managed GitLab first, gitlab.com second, polling only.

**Method and evidence base.** Read on 2026-12-01 from the GitLab docs and source tree at `master` `d7b9a617`
(`VERSION` 19.6.0-pre, committed 2026-10-23). It was read through the read-only GitHub mirror `gitlabhq/gitlabhq`
because gitlab.com refused the clone under load. Citations point at the canonical `docs.gitlab.com` pages and
`gitlab.com/gitlab-org/gitlab` source paths. The newest release tag seen in the mirror is `v19.5.1`. Source reads
cover the FOSS (CE) code only; EE-only overrides were not read.

Markers: **[src]** confirmed in source code; **[live]** observed against the gitlab.com API on 2026-12-01;
**UNVERIFIED** means not confirmed from a primary source. Unmarked claims come from the cited docs page.

Abbreviations: `D:` = `https://docs.gitlab.com/`, `S:` = `https://gitlab.com/gitlab-org/gitlab/-/blob/master/`.

## Recommended minimum GitLab version: 18.11

- GitLab ships a minor release every month and a major release every May. Patch releases fix bugs only in the current
  release and security issues in the current release plus the previous two monthly releases
  (D:policy/maintenance/#patch-releases). Today that window is roughly 19.4 to 19.6. 19.6 is UNVERIFIED as released;
  the mirror's newest tag is v19.5.1.
- The required upgrade stops for 18.x are 18.2, 18.5, 18.8 and 18.11 (D:update/upgrade_paths/). Self-managed instances
  commonly park on such a stop. 18.11 is the last 18.x minor.
- Version-gated facts niwa may rely on, all at or below 18.11:
  - `detailed_merge_status`: 15.6.
  - Token rotation API: 16.0.
  - Instance setting "Require expiration date": 17.3.
  - `self_rotate` scope: 17.9.
  - Revoked bot users are retained: GA in 17.9.
  - Merge API `auto_merge` parameter, replacing `merge_when_pipeline_succeeds`: 17.11.
  - Pipeline `inputs`: GA in 18.1.
  - Merge request pipelines' access to protected variables is controllable: 18.1.
  - CI job tokens can push: GA in 18.4.
  - Service accounts on the Free tier, plus subgroup and project service accounts: GA in 18.11.
- Why 18.11:
  - It is the oldest version that has everything listed above.
  - It is a required upgrade stop.
  - Everything older is long out of security maintenance.
- The core REST calls (MRs, notes, pipelines, merge with `sha`) also work on 17.x. Below 17.11 niwa would have to send
  `merge_when_pipeline_succeeds`. Below 17.9 it could not self-rotate tokens.
- Test against: 18.11 plus the current maintained window.

## 1. Identity

- **Project access tokens (PrATs).**
  - Each token creates a bot user that is a project member, with the role and scopes chosen at creation. The bot
    cannot be added to other groups or projects.
  - Username `project_{project_id}_bot_{random}`; email `…@noreply.{host}`.
  - Bot users are non-billable.
  - Creation needs the Maintainer or Owner role.
  - Git over HTTPS: any non-blank username, with the token as password.
  - Tier: any license on self-managed; Premium or Ultimate on gitlab.com, where a trial allows one token.
  - Source: D:user/project/settings/project_access_tokens/
- **Group access tokens.** Same bot model, with the bot as a group member. On gitlab.com they need Premium or Ultimate
  (D:user/group/settings/group_access_tokens/).
- **Roles and scopes.**
  - `access_level` values: 10 (Guest), 15 (Planner), 20 (Reporter), 25 (Security Manager), 30 (Developer), 40
    (Maintainer), 50 (Owner). The default is 40. A token cannot get a role above its creator's.
  - Scopes: `api` (full read/write), `read_api`, `read_repository` (pull), `write_repository` (pull and push),
    `self_rotate` (17.9, rotates only itself).
  - Sources: D:api/project_access_tokens/#create-a-project-access-token, D:security/tokens/access_token_scopes/
- **Expiry.**
  - Tokens expire at midnight UTC on `expires_at`, which has date granularity.
  - Without a date, a token gets 365 days.
  - The maximum is 365 days, or 400 days with feature flag `buffered_token_expiration_limit` (17.6, off by default,
    unavailable on Dedicated).
  - Admins can set a lower "Maximum allowable lifetime". That setting is Ultimate-only on self-managed and Dedicated.
    When set, older tokens beyond the limit are revoked after 3 hours.
  - "Require expiration date" is an admin setting (17.3, all tiers, on by default). It covers PATs, group and project
    tokens, and impersonation tokens. Service-account PATs use `service_access_tokens_expiration_enforced` instead.
  - Source: D:administration/settings/account_and_limit_settings/
- **Rotation.**
  - `POST /projects/:id/access_tokens/:token_id/rotate` (API since 16.0; D:releases/16/gitlab-16-0-released/). It
    revokes the old token at once. `expires_at` defaults to one week when expiry is required.
  - Self-rotation: `POST /projects/:id/access_tokens/self/rotate` or `POST /personal_access_tokens/self/rotate`,
    needing the `api` or `self_rotate` scope (scope added in 17.9). Earlier releases supported self-rotation with an
    `api`-scoped token (UNVERIFIED version).
  - Rotating an already-revoked token revokes the whole token family (reuse detection).
  - Sources: D:api/project_access_tokens/#rotate-a-project-access-token,
    D:api/personal_access_tokens/#rotate-a-personal-access-token
- **Who can disable tokens.**
  - A top-level group Owner can restrict group and project token creation for the whole hierarchy; existing tokens
    stay valid. On gitlab.com this needs Premium. Source:
    D:user/group/settings/group_access_tokens/#restrict-the-creation-of-group-and-project-access-tokens
  - An admin can tick "Disable access tokens" (17.3; Premium or Ultimate, self-managed and Dedicated). This blocks
    PATs, group and project tokens, impersonation tokens and service-account PATs instance-wide. API:
    `disable_personal_access_tokens`. Sources: D:user/profile/personal_access_tokens/ and D:api/settings/
  - Enterprise-user PAT disable is gitlab.com-only (Premium, GA in 17.3) and does not cover service accounts.
- **Dedicated user + PAT.** This is an ordinary user, so it is subject to all of the policies above (lifetime,
  required expiry, disable). It can be a member anywhere, owns a personal namespace and can fork.
- **Service accounts.**
  - Non-human users that authenticate with PATs and are added as members like users. Three kinds: instance
    (admin-created), group, and project.
  - Tier: Free since 18.11 (flag added in 18.10), limited to 100 per instance on Free self-managed or per top-level
    group on gitlab.com. Premium and Ultimate are unlimited.
  - Self-managed: only admins can create them, unless the setting "allow top-level group Owners" (GA in 17.6) is on.
    Project-level service accounts can be created by a project Maintainer or Owner.
  - Service accounts cannot log in to the UI; this holds for project bots too **[src]**
    (S:app/policies/global_policy.rb).
  - Source: D:user/profile/service_accounts/
- **Forking.**
  - `POST /projects/:id/fork` needs only authentication plus the `fork_project` ability (D:api/project_forks/).
  - The `reporter` role definition includes `fork_project` and `create_merge_request_in`; `create_merge_request_from`
    first appears in `developer` **[src]** (S:config/authz/roles/reporter.yml, S:config/authz/roles/developer.yml).
  - A fork's visibility must be at least as restrictive as both the upstream project and the target namespace
    (D:user/project/repository/forking_workflow/).
  - Private projects: non-members cannot see them and so cannot fork them.
  - Internal projects: any authenticated non-external user can clone, and external users cannot
    (D:user/public_access/). That such users can also fork is UNVERIFIED but implied.
  - Personal-namespace forks need `projects_limit_left > 0`, and a user whose highest role is Guest or below cannot
    create projects unless the instance allows it **[src]** (S:app/models/user.rb `can_create_project?`).
  - **Project and group bots forking: UNVERIFIED.** They cannot join other namespaces, and no doc says they can own a
    fork. Treat them as unable to fork. A "machine user without upstream rights that publishes from its own fork" must
    therefore be a regular user or a service account (members of some namespace that can hold the fork). A project or
    group token cannot do it.

## 2. Pushing

- **Protected branches (all tiers).**
  - The default branch is protected by default.
  - Each rule has "Allowed to merge" and "Allowed to push and merge"; either can be set to "No one". Push and merge
    also grants merge.
  - Developer outcomes from the docs table:
    - Merge `Maintainers` + push `not configured`: no push, no merge.
    - Merge `Developers + Maintainers` + push `Maintainers`: merge via MR.
  - Wildcard rules (`niwa/*`) are allowed. When several rules match, the most permissive one wins.
  - Source: D:user/project/repository/branches/protected/
- **So: a Developer can push `niwa/*` branches yet cannot merge into `main`.** This holds when `niwa/*` is
  unprotected, or protected with push for Developers, while `main` has merge = Maintainers. Watch out: a broader
  wildcard covering `main` would widen access, because the most permissive rule wins.
- **Push rules** are Premium or Ultimate (D:user/project/repository/push_rules/).
- **Fork MR rights.**
  - The MR is created on the source (fork) project with `target_project_id`
    (D:api/merge_requests/#create-a-merge-request).
  - It needs `create_merge_request_from` on the fork and `create_merge_request_in` on the target (Reporter for private
    targets) **[src]** (role yml files).
  - Rights of non-members on public targets: UNVERIFIED.
  - "Allow commits from members who can merge to the target branch" (`allow_collaboration`) gives upstream members
    with merge rights write access to the fork's source branch. It applies only to publicly accessible forks
    (D:user/project/merge_requests/allow_collaboration/).
- **CI secrets.**
  - Protected variables reach only pipelines on protected branches or tags. Every unprotected project and group
    variable reaches any branch pipeline, so any Developer who can push a branch can read them
    (D:ci/variables/_index/).
  - Fork MR pipelines run in the fork with the fork's configuration and variables by default.
  - A parent-project member can run the fork MR's pipeline in the parent project. That pipeline uses the parent's
    variables, the fork's `.gitlab-ci.yml`, and the triggering member's permissions; the UI warns first, the API does
    not.
  - `ci_allow_fork_pipelines_to_run_in_parent_project` disables that.
  - Since 18.1, MR pipelines see protected variables only when source and target are both protected, in the same
    project, and the triggerer can push or merge to the target. Fork MR pipelines never see them.
  - Source: D:ci/pipelines/merge_request_pipelines/
  - A pipeline is not created if the user cannot push or merge to the source branch
    (D:user/project/repository/branches/protected/#cicd-on-protected-branches).

## 3. Merge requests REST

- **Create.** `POST /projects/:id/merge_requests` with required `source_branch`, `target_branch` and `title`.
  Optional: `description` (≤ 1,048,576 characters), `target_project_id` (for forks, `:id` is the fork),
  `allow_collaboration`, `remove_source_branch`, `squash`.
- **Update.** `PUT /projects/:id/merge_requests/:iid` can change `title`, `description`, `target_branch`,
  `state_event` and more.
- **Find by source branch and project.**
  - `GET /projects/:target/merge_requests?source_branch=X&state=opened`.
  - `source_project_id` is documented only for the group list, but sits in the shared list-params block used by the
    project list **[src]** (S:lib/api/helpers/merge_requests_helpers.rb). Its use on the project list is undocumented,
    so also check `source_project_id` on the client side.
  - For fork MRs, query the target project.
  - Each MR has a global `id` and a per-project `iid`.
  - Source: D:api/merge_requests/#list-project-merge-requests
- **Closing patterns.**
  - Keywords: Close, Fix, Resolve and Implement, with their variants.
  - References: `#N`, `group/project#N`, or a full issue or work-item URL.
  - Issues close when the MR merges into, or a commit is pushed to, the target project's **default branch**.
  - The merger's permission to close each issue is checked at merge.
  - The "Auto-close referenced issues on default branch" setting (Maintainer) only affects that project's issues.
  - The pattern is customizable on self-managed.
  - After auto-merge is set, the closing list is frozen.
  - `GET …/merge_requests/:iid/closes_issues` lists the issues to be closed, and `…/related_issues` lists mentioned
    ones.
  - Source: D:user/project/issues/managing_issues/#closing-issues-automatically
- **Cross-references.**
  - Mentioning an issue in an MR description or comment links them and creates a system note on the issue: "(user)
    mentioned in merge request !N" (D:user/project/issues/crosslinking_issues/).
  - Cross-project mentions are visibility-filtered (D:user/project/system_notes/).
  - System notes for MR-to-MR mentions: the mechanism is the same, but it is UNVERIFIED in docs for MRs.

## 4. "Cannot merge" enforcement

- The merge API calls `unauthorized!` (401) unless `merge_request.can_be_merged_by?(current_user)`, which is
  `UserAccess#can_update_branch?(target_branch)` on the target project **[src]** (S:lib/api/merge_requests.rb,
  S:app/models/merge_request.rb). So Developer + protected target with merge = Maintainers means no merge.
- **Auto-merge loophole check.**
  - Setting auto-merge also requires `can_be_merged_by?` **[src]** (S:app/services/auto_merge/base_service.rb
    `available_for?`).
  - The eventual merge runs as `merge_user` (the user who set auto-merge) and `MergeService#authorization_check!`
    re-checks that user's merge right at execution **[src]** (S:app/services/merge_requests/merge_service.rb).
  - So a token without merge rights can neither set auto-merge nor be the merger.
  - Auto-merge is cancelled when new commits are added to the MR (D:user/project/merge_requests/auto_merge/).
  - Residual risk: a Maintainer who sets auto-merge and then lets an unprivileged pusher push still triggers
    cancellation. Whether a collaborator commit via `allow_collaboration` cancels it the same way is UNVERIFIED.
- **Remaining loopholes.**
  - An unprotected target branch: any Developer can merge or push.
  - The token role is Maintainer.
  - A wildcard rule matching the target that is more permissive.
  - Free tier: approvals are optional and never block. Required approval rules need Premium
    (D:user/project/merge_requests/approvals/).
- **Fork owner without upstream membership: cannot merge.** The access check runs against the target project
  **[src]**.

## 5. Merge with SHA pinning

- **Endpoint.** `PUT /projects/:id/merge_requests/:iid/merge` with `sha`, `auto_merge`, `squash`,
  `merge_commit_message`, `should_remove_source_branch`.
  - If `sha` is present, it must equal the source branch HEAD; otherwise the merge returns 409 `SHA does not match
    HEAD of source branch`.
  - Groups or instances can require `sha` (19.2): missing → 400.
  - Source: D:api/merge_requests/#merge-a-merge-request
- **Errors.**
  - 401: no permission.
  - 405: cannot merge, meaning not mergeable or the pipeline is not succeeded.
  - 409: SHA mismatch.
  - 422: `Branch cannot be merged`, from the re-check right before merge.
  - 400: SHA required.
  - **[src]** `execute_merge`: if not `mergeable?` → `not_allowed!` (405).
- **No target-side guard.** `sha` pins only the source head; there is no target-SHA parameter. `target_branch` can be
  changed by `PUT` up to merge time.
- `diff_refs` = {`base_sha` (merge base), `start_sha` (target commit the diff starts from), `head_sha` (source HEAD)}
  for the latest diff version (D:api/merge_requests/#retrieve-a-merge-request). Comparing `diff_refs` and
  `target_branch` before merging is the client's job.
- **Auto-merge.**
  - `auto_merge=true` (the parameter was added when `merge_when_pipeline_succeeds` was deprecated in 17.11).
  - "Merge when checks pass" behavior became GA in 17.7.
  - On merge-train projects, `auto_merge` adds the MR to the train (19.1).
  - Cancel with `POST …/cancel_auto_merge`; the older `cancel_merge_when_pipeline_succeeds` was deprecated in 19.5
    **[src]**.
- **No bypass parameter.** The API has no documented parameter that lets a Maintainer skip "Pipelines must succeed",
  required approvals or other merge checks; `mergeable?` gates both the immediate and auto paths **[src]**. Admin or
  "skip" overrides: UNVERIFIED (not found in FOSS source).

## 6. Pipelines and staleness

- **Pipeline sources.** `source` values include `push`, `web`, `api`, `trigger`, `schedule`, `merge_request_event`,
  `parent_pipeline` (D:ci/jobs/job_rules/#ci_pipeline_source-predefined-variable).
  - Merge request pipelines run on the source branch or on `refs/merge-requests/:iid/head`.
  - Merged-results pipelines run on the merge ref.
  - `POST /projects/:id/merge_requests/:iid/pipelines` creates one.
  - Source: D:ci/pipelines/merge_request_pipelines/
- **`head_pipeline`.** The MR field is the pipeline on the source HEAD, preferred over the older `pipeline` field
  (D:api/merge_requests/#retrieve-a-merge-request).
- **Statuses.** `created`, `waiting_for_resource`, `preparing`, `waiting_for_callback`, `pending`, `running`,
  `success`, `failed`, `canceling`, `canceled`, `skipped`, `manual`, `scheduled` (D:api/pipelines/).
  - Final (`COMPLETED_STATUSES`): `success`, `failed`, `canceled`, `skipped` **[src]**
    (S:app/models/concerns/ci/has_status.rb).
  - `manual` and `scheduled` are blocked or stopped, not completed.
  - `canceling` is still executing.
- **Jobs.** `GET /projects/:id/pipelines/:pid/jobs` (D:api/jobs/).
- **External commit statuses.**
  - `POST /projects/:id/statuses/:sha` with `state` one of `pending`, `running`, `success`, `failed`, `canceled`,
    `skipped`, plus `name`, `target_url`, `pipeline_id`.
  - `GET …/repository/commits/:sha/statuses`.
  - Source: D:api/commits/#commit-status
- **Staleness.**
  - `GET …/merge_requests/:iid?include_diverged_commits_count=true` → `diverged_commits_count`, the commits behind
    target.
  - `detailed_merge_status` replaced `merge_status` (deprecated) in 15.6. Values: `approvals_syncing`, `checking`,
    `ci_must_pass`, `ci_still_running`, `commits_status`, `conflict`, `discussions_not_resolved`, `draft_status`,
    `jira_association_missing`, `mergeable`, `merge_request_blocked`, `merge_time`, `need_rebase`, `not_approved`,
    `not_open`, `preparing`, `requested_changes`, `security_policy_pipeline_check`, `security_policy_violations`,
    `status_checks_must_pass`, `unchecked`, `locked_paths`, `locked_lfs_files`, `title_regex`
    (D:api/merge_requests/#merge-status).
  - Mergeability is computed asynchronously, so `unchecked` and `checking` are transient; poll again.
- **Repository endpoints.**
  - `GET /projects/:id/repository/compare?from=&to=`.
  - `GET /projects/:id/repository/merge_base?refs[]=a&refs[]=b`.
  - A dedicated "diverging commit counts" endpoint exists only from 19.3, as beta behind a flag that is off by
    default.
  - Source: D:api/repositories/

## 7. Notes and mentions

- **Endpoints.**
  - `GET/POST/PUT/DELETE /projects/:id/{issues|merge_requests}/:iid/notes`.
  - Listing supports `order_by=created_at|updated_at` and `sort`.
  - The Discussions API groups notes into threads (D:api/discussions/).
  - Source: D:api/notes/
- **Note fields** **[src]** (S:lib/api/entities/note.rb): `id`, `type`, `body`, `author`, `created_at`, `updated_at`,
  `system`, `noteable_id`, `noteable_type`, `noteable_iid`, `resolvable`, `resolved`, `internal` (alias
  `confidential`), `imported`.
  - Bodies are normalized on save: quick actions are run and removed, CR characters dropped, trailing whitespace
    trimmed.
  - Label, state and milestone changes are separate resource-event APIs, not notes.
- **Author facts.**
  - `author` is `UserBasic`: `id`, `username`, `name`, `state`, `locked`, `avatar_url`, `web_url`. It has **no `bot`
    flag** **[src]** (S:lib/api/entities/user_basic.rb).
  - `bot` is exposed only on the full user entity, `GET /users/:id` **[src]** (S:lib/api/entities/user.rb).
  - Recognize project and group bots by username pattern `project_{id}_bot_*` / `group_{id}_bot_*`; the group pattern
    is UNVERIFIED.
- **Mentions.** @mentions in note bodies create to-do items for the mentioned user (actions `mentioned` and
  `directly_addressed`) (D:api/todos/).
- **Edits and `updated_at`.** Edited notes change `updated_at`. Resolving a note can also touch `updated_at` **[src]**
  (comment in note.rb).
- **Parent bump.** A new or updated note touches the parent `updated_at` via `after_save :touch_noteable` **[src]**
  (S:app/models/note.rb), except for commits and vulnerabilities.
  - Issue and MergeRequest use `ThrottledTouch`: the touch is skipped if the parent was updated less than **1 minute**
    earlier **[src]** (S:app/models/concerns/throttled_touch.rb).
  - Polling cursors therefore need ≥ 1 minute of overlap.
- **Stable ids.** MR `id`, plus `iid` per project; note `id`; pipeline `id`. Each has `updated_at`.

## 8. Polling

- **Filters and order.** MR and issue lists take `updated_after` / `updated_before` (ISO 8601 datetime, inclusive) and
  `order_by=updated_at&sort=asc` (D:api/merge_requests/).
- **Offset pagination.**
  - `page` and `per_page` (maximum 100).
  - Headers: `Link`, `x-next-page`, `x-page`, `x-per-page`, `x-prev-page`, `x-total`, `x-total-pages`.
  - For more than 10,000 records, gitlab.com omits some of these headers
    (D:user/gitlab_com/rate_limits/#pagination-response-headers).
  - **[live]** `x-total` was absent on gitlab.com for `gitlab-org/gitlab` MRs.
- **Keyset pagination.**
  - `pagination=keyset` is available only for listed resources: projects, groups, users, project issues, project jobs,
    audit events, and a few more.
  - **Not merge requests, notes or pipelines.**
  - Source: D:api/rest/_index/#keyset-based-pagination
- **ETag.** **[live]** REST v4 responses carry a weak `ETag`, and a repeated request with `If-None-Match` returned
  **304**, both for a project and for an MR list on gitlab.com.
  - This looks like Rack's content-hash ETag: the server still builds the response, so it saves bandwidth, not server
    work. UNVERIFIED as documented behavior.
  - Whether a 304 counts against rate limits: UNVERIFIED.
  - Redis ETag caching is for specific frontend polling routes (D:development/polling/).
- **gitlab.com rate limits.**
  - Authenticated API: 2,000 requests per minute per user.
  - All traffic per IP: 2,000 requests per minute.
  - Git HTTPS authenticated: 10,000 requests per minute.
  - Every response carries `RateLimit-Limit`, `RateLimit-Name`, `RateLimit-Observed`, `RateLimit-Remaining`,
    `RateLimit-Reset`. Throttled (429) responses add `Retry-After` and `RateLimit-ResetTime`. **[live]** headers
    present.
  - Sources: D:user/gitlab_com/rate_limits/, D:administration/settings/user_and_ip_rate_limits/
- **Self-managed rate limits.**
  - Authenticated and unauthenticated API and web limits are **disabled by default**.
  - When enabled, the authenticated API limit defaults to 7,200 requests per 3,600 s.
- **Events API.** `GET /projects/:id/events` takes `target_type` (e.g. `note`, `merge_request`), `action`, `before`
  and `after`.
  - `before` and `after` are typed `Date`: day granularity only **[src]** (S:lib/api/helpers/events_helpers.rb).
  - Not usable as a precise cursor.
  - Source: D:api/events/
- **To-dos.** `GET /todos?state=pending&action=…&project_id=…` is the per-user notifications equivalent.
  - Actions include `assigned`, `mentioned`, `directly_addressed`, `review_requested`, `build_failed`, `unmergeable`,
    `approval_required`.
  - Mark done: `POST /todos/:id/mark_as_done`.
  - Source: D:api/todos/
- **No project-wide notes endpoint.** There is no REST "notes updated since" endpoint for a whole project; notes are
  listed per noteable. The closest options are the MR or issue list with `updated_after` (via the note touch above),
  then each item's notes, or events with `target_type=note` at day granularity.

## 9. Dependabot equivalent

- **No GitLab-native equivalent on Free.** Renovate is a third-party bot, usually self-run as a scheduled CI job. Its
  MRs are authored by whatever identity its token belongs to: a regular "renovate-bot" user, a service account, or a
  project or group token bot. Setup details are Renovate's own docs, not GitLab's (UNVERIFIED here).
- **GitLab-native: dependency scanning auto-remediation** opens MRs that bump vulnerable dependencies. It is
  Ultimate-only and beta, introduced in 19.0
  (D:user/application_security/remediate/dependency_scanning_auto_remediation/).
  - Its authoring identity: UNVERIFIED. There is a `dependency_management_service_account` role definition **[src]**
    (S:config/authz/roles/).
- **Identifying such MRs.** Use author `username` or `id` from the MR, then `GET /users/:id` for `bot` (true for
  project and group bots and service accounts; UNVERIFIED for plain users named "bot").

## 10. Self-hosted

- **Base URL and CA.**
  - API base is `{base}/api/v4`, and the base may include a relative root (`https://host/gitlab`);
    D:install/relative_url/ notes known issues with Geo.
  - The CA bundle is purely client-side; there is no API involvement.
- **API stability.**
  - REST is semver'd at major version 4. Breaking changes come only with major GitLab releases.
  - Experimental or beta elements and fields behind default-off flags can change at any time.
  - Source: D:api/rest/_index/#versioning-and-deprecations
  - GraphQL is versionless with its own deprecation and removal process; global IDs may change
    (D:api/graphql/_index/#breaking-changes).
  - Every operation in this document has a REST endpoint; GraphQL is not required.
- **Git over HTTPS.**
  - The server accepts **Basic** auth (or Kerberos) only. There is no Bearer path in
    `Repositories::GitHttpClientController#authenticate_user` **[src]**.
  - Credentials are tried in order: CI job token (login `gitlab-ci-token`), LFS token, OAuth token as password (login
    conventionally `oauth2`), PAT or project/group/service-account token as password with **any username**, deploy
    token, user password **[src]** (S:lib/gitlab/auth.rb `git_client_checks`).
  - Bot and service-account tokens also need read access to the project.
  - So `http.extraHeader` must be `Authorization: Basic base64(anyuser:TOKEN)`; Bearer is not accepted for git.
- **Private commit email.** Format `{user_id}-{username}@{hostname}` **[src]** (S:lib/gitlab/private_commit_email.rb).
  - `hostname` defaults to `users.noreply.{gitlab host}`.
  - Self-managed admins can change it (Premium or Ultimate; D:administration/settings/email/).
  - Project bot emails are `…@noreply.{host}`, a different form.

## 11. Equivalents of a GitHub App installation token

- **No exact equivalent.** The closest options:
  - **Project or group access tokens:** user-independent bot identity with day-granular expiry. Revoke with `DELETE
    /projects/:id/access_tokens/:id`. Revoked bots are retained, 30 days by default.
  - **Service accounts with PATs:** stable machine user, can fork and be invited anywhere.
  - **OAuth applications:** access tokens expire after 2 hours (`expires_in` 7200) and refresh tokens rotate on use
    (D:api/oauth2/). They act as the authorizing user.
  - **CI job tokens:** valid only while the job runs, scoped by allowlist. Limited API surface: read MRs, etc. Git
    push is GA in 18.4 when the project opts in (D:ci/jobs/ci_job_token/).
- **On-demand short-lived project access token.**
  - `POST /projects/:id/access_tokens` must be called with a **personal** access token (a project token cannot create
    tokens) by a Maintainer or Owner, and the new token's role cannot exceed the creator's
    (D:api/project_access_tokens/).
  - `expires_at` is a date; the token expires at midnight UTC that day. Minimum lifetime is "until next UTC midnight"
    if today's date is accepted. Whether a same-day date is accepted is UNVERIFIED.
  - Each creation makes a new bot user and sends email to Maintainers on expiry (7/30/60 days).

## 12. Operate (dispatch a pipeline)

- **Create pipeline.** `POST /projects/:id/pipeline` with `ref`, `variables` (array of `{key, value, variable_type}`)
  and `inputs` (hash; GA in 18.1).
  - The response is the pipeline object (`id`, `iid`, `sha`, `ref`, `status`, `source`=`api`, `web_url`), which
    identifies it directly.
  - Source: D:api/pipelines/#create-a-new-pipeline
  - Role: Developer or higher, plus push or merge rights on a protected `ref`
    (D:user/project/repository/branches/protected/#cicd-on-protected-branches).
- **Pipeline variables are restricted separately.** `ci_pipeline_variables_minimum_override_role` takes one of
  `no_one_allowed`, `owner`, `maintainer`, `developer`.
  - The default is `maintainer` on self-managed and `no_one_allowed` for new gitlab.com projects in new namespaces
    (since 17.7).
  - The setting was introduced in 17.1.
  - `inputs` are an alternative not covered by this variable restriction (UNVERIFIED).
  - Source: D:ci/variables/_index/#restrict-pipeline-variables
- **Trigger tokens.** `POST /projects/:id/trigger/pipeline` with `token`, `ref`, `variables` (hash) and `inputs`.
  Trigger tokens are managed via `/projects/:id/triggers` (D:api/pipeline_triggers/).
  - The response carries the pipeline `id`; source is `trigger`.
  - The pipeline runs as the token owner's identity (UNVERIFIED wording).

## Not verified

- Whether project and group bot users can fork. This was not found in docs; the FOSS `fork_project` enable rule was
  not located.
- Rights of non-members on public projects: fork and MR-from-fork rights were inferred, not read from policy code.
- The release that first allowed self-rotation with an `api`-scoped token.
- Whether `expires_at` can be today.
- Whether 304 responses count toward rate limits, and whether REST ETags are a documented contract.
- The username pattern for group bots, and the identity that auto-remediation MRs are authored by.
- EE-only overrides of the merge and auto-merge checks, including admin bypass, since only CE source was read.
- Whether 19.6 was released by 2026-12-01.

