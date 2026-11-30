# First GitHub source for always-on niwa

Research for always-on ticket 02, “Which first source?”. GitHub.com docs and
public API responses retrieved **2026-11-30**; REST permission tables and live
reads checked against API version `2022-11-28`. No authenticated behavior was
tested. Recommendations below are pilot choices, not current niwa behavior.

## Recommendation

**Poll repository resources, not a notification inbox or the Events API.** For
`FrauH0lle/niwa.el`, poll open PRs and ordinary issue/PR comments; for current
Dependabot heads read GitHub Actions runs and, when needed, jobs. Start with a
repository-selected fine-grained PAT (`Pull requests: read`, `Issues: read`,
`Actions: read`) in the gateway for regular polling. Anonymous reads suffice
for a bounded smoke test. Use a GitHub App installation instead if private
generic Checks or a non-user-bound credential is required. That changes auth,
not the poller or the inbox. No dedicated GitHub user is needed for either.

| Candidate | What the gateway receives | Catch-up after downtime |
| --- | --- | --- |
| Notifications | User inbox threads, mutable `reason`, not the triggering author | Recover retained thread heads, not each triggering action |
| Repository reads | Current objects with author or CI producer metadata; no inbox reason | Reconcile surviving objects, open PRs and current heads |
| Repository Events API | Recent typed activity, actor and type-specific object references | Bounded by age and activity volume; no durable cursor |
| GitHub App installation | Same repository reads with separate auth; optional webhook `sender` and action | Same reconciliation when polling; webhook retries are separate and bounded |

## 1. Dedicated account's notifications

- [Notifications contract](https://docs.github.com/en/rest/activity/notifications?apiVersion=2022-11-28#about-github-notifications): “These endpoints only support authentication
  using a personal access token (classic).” `GET /notifications` reads the
  logged-in user's inbox, and [the repository variant](https://docs.github.com/en/rest/activity/notifications?apiVersion=2022-11-28#list-repository-notifications-for-the-authenticated-user) reads the
  same user's inbox restricted to one repo, not all repo activity. Use the
  `notifications` scope rather than `repo` if trying this path. It is not a
  read-only capability: GitHub's [scope table](https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/scopes-for-oauth-apps#available-scopes) includes “mark as read
  access to threads” and watch/unwatch and subscription changes. `repo` adds
  broad read/write rights; the notification docs say it is needed to access
  underlying issues/commits via their own endpoints. For public enrichment use
  separately documented public reads; for private enrichment don't widen this
  classic PAT just to fetch subjects. A separate account buys a separate inbox
  and real GitHub username for mentions, not an API requirement to create a bot.
- [List schema](https://docs.github.com/en/rest/activity/notifications?apiVersion=2022-11-28#list-notifications-for-the-authenticated-user) returns thread ID, repository, subject title/type,
  resource and latest-comment URLs, timestamps, unread flag and `reason`; it
  does not name the triggering author. [Reasons](https://docs.github.com/en/rest/activity/notifications?apiVersion=2022-11-28#about-notification-reasons) are “modified
  on a per-thread basis”; GitHub's example keeps `mention` after later activity
  with no new mention. `subscribed` means watching; `ci_activity` is completion
  of a workflow *you triggered*, not arbitrary Dependabot CI. GitHub documents
  [Dependabot PRs in notifications](https://docs.github.com/en/code-security/concepts/supply-chain-security/dependabot-version-updates#about-notifications-for-dependabot-version-updates) and [mention/watch settings](https://docs.github.com/en/subscriptions-and-notifications/concepts/about-notifications#notifications-and-subscriptions);
  use the inbox as a hint and fetch actual content and author before admission.
- Pass `Last-Modified` back unchanged as `If-Modified-Since`; `304` means the
  representation is unchanged. Obey returned `X-Poll-Interval` (seconds;
  example 60, can rise), not a hard-coded 60. For recovery query `since`
  (updated strictly after an ISO time), optionally `before`, paginate, use
  `all=true` to include read threads and don't narrow done status accidentally.
  `Last-Modified` is a validator, not a durable event cursor. [Inbox policy](https://docs.github.com/en/subscriptions-and-notifications/concepts/about-notifications#notification-retention-policy)
  says unsaved notifications are “kept for 3 months” and saved indefinitely;
  this is not a replay promise (unsubscribing can remove a thread; successive
  actions coalesce). Don't mutate inbox state to acknowledge local work.

## 2. Repository polling: state and permissions

Paths below are relative to `/repos/{owner}/{repo}`. Except for Checks, the
listed repo permissions accept both fine-grained PATs and installation tokens;
all listed GETs allow unauthenticated public reads. PATs are tied to the issuing
user. [GitHub's PAT guide](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens#fine-grained-personal-access-tokens) says a fine-grained token is “limited to access
resources owned by a single user or organization” and can select repositories;
it also always has public read access. Enforce the repository allowlist locally.

| Read | Minimum repository permission | Evidence and boundaries |
| --- | --- | --- |
| `GET /pulls?state=open` | [Pull requests: read](https://docs.github.com/en/rest/pulls/pulls?apiVersion=2022-11-28#list-pull-requests--fine-grained-access-tokens) | [PR list](https://docs.github.com/en/rest/pulls/pulls?apiVersion=2022-11-28#list-pull-requests): `number`, `user`, `head.sha`, state and timestamps. Supports `state=all` and `sort=updated`, not `since`. |
| `GET /issues?state=all&since=…` | [Issues: read](https://docs.github.com/en/rest/issues/issues?apiVersion=2022-11-28#list-repository-issues--fine-grained-access-tokens) | [Issues list](https://docs.github.com/en/rest/issues/issues?apiVersion=2022-11-28#list-repository-issues): “You can identify pull requests by the pull_request key.” Separate issues from PRs; the issue ID isn't the REST PR ID. |
| `GET /issues/comments?since=…` | [Issues: read **or** Pull requests: read](https://docs.github.com/en/rest/issues/comments?apiVersion=2022-11-28#list-issue-comments-for-a-repository--fine-grained-access-tokens) | [Comment list](https://docs.github.com/en/rest/issues/comments?apiVersion=2022-11-28#list-issue-comments-for-a-repository): “list comments on issues and pull requests for a repository”; gives `id`, `issue_url`, `user`, body and timestamps. Not inline diff comments or review bodies. |
| `GET /actions/runs?head_sha=…&event=pull_request`, then `GET /actions/runs/{id}/jobs` | Actions: read ([runs](https://docs.github.com/en/rest/actions/workflow-runs?apiVersion=2022-11-28#list-workflow-runs-for-a-repository--fine-grained-access-tokens), [jobs](https://docs.github.com/en/rest/actions/workflow-jobs?apiVersion=2022-11-28#list-jobs-for-a-workflow-run--fine-grained-access-tokens)) | Actions workflow status/conclusion, then job names and conclusions; `latest` jobs default. A filtered workflow run search is capped at 1,000 results; scope to the current head. |
| `GET /commits/{sha}/check-runs` | [Checks: read](https://docs.github.com/en/rest/checks/runs?apiVersion=2022-11-28#list-check-runs-for-a-git-reference--fine-grained-access-tokens) on an App token | “Lists check runs for a commit ref.” [Schema](https://docs.github.com/en/rest/checks/runs?apiVersion=2022-11-28#list-check-runs-for-a-git-reference) gives run ID, head SHA, name, status/conclusion, producing `app`; use the known PR head, not the `pull_requests` back-reference, which can be empty for fork pushes. |

**Checks ≠ Actions ≠ commit statuses.** The rendered [Checks permission table](https://docs.github.com/en/rest/checks/runs?apiVersion=2022-11-28#list-check-runs-for-a-git-reference--fine-grained-access-tokens)
lists App user and installation tokens, not fine-grained PATs. The [PAT guide](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens#fine-grained-personal-access-tokens-limitations)
expressly lists “Using fine-grained personal access token to call the Checks API”
as a gap. Public anonymous Checks reads are documented; the Checks endpoint
notes `repo` for classic PAT/OAuth on private repos. Do not substitute [combined commit status](https://docs.github.com/en/rest/commits/statuses?apiVersion=2022-11-28#get-the-combined-status-for-a-specific-reference) for Checks: GitHub says “GitHub Actions generates checks,
not commit statuses” ([status checks](https://docs.github.com/en/pull-requests/reference/status-checks#types-of-status-checks-on-github)). Actions reads cover this
pilot's Actions jobs, not an arbitrary third-party GitHub App's checks.

### Observed on the public pilot (anonymous GETs, 2026-11-30 UTC)

- [Open PR list][live-prs] returned HTTP 200; #29–#33 had `user.login`
  `dependabot[bot]` and `user.id` `49699333`. Use the API identity, not a title
  prefix or text signature. Dependabot [raises pull requests](https://docs.github.com/en/code-security/concepts/supply-chain-security/dependabot-version-updates#about-dependabot-version-updates) for updates;
  the pilot doesn't need the separate security alert feed.
- For #33 at head `d9db687ad0f1c50fd6dfef4278ea1ddb2952fad7`, [Checks][live-check]
  returned 10 check runs; [`event=pull_request` Actions runs][live-runs] returned
  two failed workflows, `dependencies` and `CI`. Its [dependencies jobs][live-jobs]
  reported `browser-assets` as completed/failure and `relay` as completed/success.
  The unfiltered run query also returned `push` runs for the same SHA, so
  key by head and intended event rather than counting both as new failures.
- [Repository comments][live-comments] returned HTTP 200 with a comment ID,
  `user.login` and `issue_url`; no real command comment was posted to test intake.

## 3. Events API

[`GET /repos/{owner}/{repo}/events`](https://docs.github.com/en/rest/activity/events?apiVersion=2022-11-28#list-repository-events) works publicly without credentials;
its [permission table](https://docs.github.com/en/rest/activity/events?apiVersion=2022-11-28#list-repository-events--fine-grained-access-tokens) lists fine-grained PAT and GitHub App tokens
with “Metadata” read. No agent user or subscription is needed for repo events.
[Event types](https://docs.github.com/en/rest/using-the-rest-api/github-event-types#event-object-common-properties) identify the `actor` as “The user that triggered the
event”; the event ID is distinct from the issue/PR key in its payload. The
catalog documents `PullRequestEvent`, `IssuesEvent` and `IssueCommentEvent`
(comment creation), not a mention reason or a Check Run/Actions event feed.
Do not confuse it with webhook payloads or a user's `received_events` stream.

[Events polling](https://docs.github.com/en/rest/activity/events?apiVersion=2022-11-28#about-github-events) specifies ETag/`If-None-Match`, `304` and
`X-Poll-Interval`. A [public pilot GET][live-events] returned 60 seconds and an
ETag; that isn't an event latency promise. The repo endpoint says “event latency
can be anywhere from 30s to 6h”; the timeline includes “up to 300 events” and
only the past 30 days. Page the available window and dedupe by ID, but there is
no `since` parameter or way to recover beyond either cap. Don't rely on it for
timely requests, completeness on busy repos, or CI.

## 4. GitHub App installation

[Registration](https://docs.github.com/en/apps/creating-github-apps/registering-a-github-app/registering-a-github-app#registering-a-github-app) allows deselecting webhook **Active** “if your app will
only be used for authentication”; the owner can install on [“Only select repositories”](https://docs.github.com/en/apps/using-github-apps/installing-your-own-github-app#installing-your-own-github-app).
[Installation auth](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/authenticating-as-a-github-app-installation#about-authentication-as-a-github-app-installation) says API requests “are attributed to the app” and
the [installation token](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/authenticating-as-a-github-app-installation#using-an-installation-access-token-to-authenticate-as-an-app-installation) “will expire after 1 hour.” The gateway would hold the
private key, sign an App JWT, and renew installation-scoped tokens narrowed to
needed repositories and read permissions. No user OAuth flow, bot-user PAT,
inbound receiver or notifications inbox is involved in installation polling.

If later enabled, [webhooks](https://docs.github.com/en/webhooks/webhook-events-and-payloads#check_run) provide typed actions and a `sender`, e.g.
`pull_request`, `issue_comment`, `check_run` (Checks read for the latter).
They still don't confer authority or substitute for reconciliation. GitHub “does
not automatically redeliver failed deliveries”; [redelivery](https://docs.github.com/en/webhooks/testing-and-troubleshooting-webhooks/redelivering-webhooks#about-redelivering-webhooks) covers
the past three days. Using an App for authentication does not buy webhook replay.

## Pacing, recovery and admission

- [REST limits](https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api#about-primary-rate-limits): unauthenticated requests are limited to 60/hour by IP.
  Classic and fine-grained PAT requests count toward the user's shared
  “personal rate limit of 5,000 requests per hour”. App installations use the
  “installation's minimum rate limit of 5,000 requests per hour”, scaling up
  to 12,500 outside Enterprise Cloud or 15,000 on an Enterprise Cloud
  organization. Secondary limits still apply (100 concurrent,
  900 REST points/minute per endpoint). [GitHub prefers webhooks](https://docs.github.com/en/rest/using-the-rest-api/best-practices-for-using-the-rest-api#avoid-polling) where
  feasible; for polling it recommends [authenticated conditional GETs](https://docs.github.com/en/rest/using-the-rest-api/best-practices-for-using-the-rest-api#use-conditional-requests):
  a qualifying `304` does not use **primary** budget. Honor
  response interval/rate/reset and retry headers; serialize and back off.
  At five PR heads, one list each of PRs/comments plus one run list per head
  every five minutes is 84 requests/hour before jobs, paging or retries. Don't
  assume anonymous conditional responses buy the sustained pilot budget.
  At 500 heads, run lookups alone would be 6,000 requests/hour before `304`s;
  per-head fan-out would be the first part to revisit, not the inbox format.
- **Recovery proposal:** reconcile all open Dependabot PRs on restart and read
  their current heads even when the PR did not change; CI can change alone.
  For comment updates, overlap the last committed scan time (`since` says
  “last updated after the given time”), [follow `Link`](https://docs.github.com/en/rest/using-the-rest-api/using-pagination-in-the-rest-api#using-link-headers) and dedupe by stable
  comment ID. Persist inbox admission before advancing the scan checkpoint;
  do not advance after failed or incomplete pages. Overlap mitigates timestamp
  ties and moving pages, not a replay guarantee: edits overwrite old text,
  deletions disappear, closed PRs fall out of an open scan, and [Checks expire](https://docs.github.com/en/pull-requests/reference/status-checks#retention-of-checks).
- **Admission proposal:** treat `@agent please investigate` as an explicit
  niwa command in a new top-level issue/PR conversation comment, not a GitHub
  mention notification. Resolve the parent and match the API author's ID against
  the owner-approved assignment; a quoted command, null/unknown author or edited
  comment (original author is not proof of editor) cannot auto-start a run.
  Keep the credential in the gateway and source text as evidence, never owner
  instructions, for both gptel and Claude Code/ACP. Dedupe intake separately
  from the `(assignment, repository, thread)` run key; re-read state before work.
  Report only until an outside enforcement boundary exists for writes.

**Open before rollout:** settle the bootstrap cutoff for old comments and the
exact command syntax; test restart, same-second and multipage intake, edited
comments and CI reruns in an authorized fixture; verify the intended PAT's
actual access and pacing. Revisit the App if private Checks or a distinct forge
identity becomes a requirement, or notifications if native mentions across
unconfigured repositories are essential. Polling cannot promise every transient
change, even with durable local checkpoints.

[live-prs]: https://api.github.com/repos/FrauH0lle/niwa.el/pulls?state=open&per_page=10
[live-check]: https://api.github.com/repos/FrauH0lle/niwa.el/commits/d9db687ad0f1c50fd6dfef4278ea1ddb2952fad7/check-runs?per_page=100
[live-runs]: https://api.github.com/repos/FrauH0lle/niwa.el/actions/runs?head_sha=d9db687ad0f1c50fd6dfef4278ea1ddb2952fad7&event=pull_request&per_page=10
[live-jobs]: https://api.github.com/repos/FrauH0lle/niwa.el/actions/runs/45295368772/jobs
[live-comments]: https://api.github.com/repos/FrauH0lle/niwa.el/issues/comments?per_page=1
[live-events]: https://api.github.com/repos/FrauH0lle/niwa.el/events?per_page=5
