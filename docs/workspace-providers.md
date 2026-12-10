# Workspace provider connections

The GitHub adapter connects one pinned issue to the workspace Inbox and Outbox
([`niwa-workspace-inbox.el`](../niwa-workspace-inbox.el),
[`niwa-workspace-outbox.el`](../niwa-workspace-outbox.el)). Configure it in Lisp;
it runs only when you call a command. No timer or service starts.

## GitHub: one pinned issue

```elisp
(setq niwa-github-connections
      `(("issue-42"
         :api "https://api.github.com" :repo "owner/name" :issue 42
         :agent "my-agent-login"
         :token-function ,(lambda () (auth-source-pick-first-password :host "api.github.com"))
         :settings (:connection "issue-42"
                    :outbox (:reply_permission reviewed)
                    :inbox (:start_rules ((:name "alice-mention"
                                           :when (:author "alice" :mentions_agent t)
                                           :reply_permission inherit))
                            :follow_up_when (:author (:any "alice" "bob")))))))
```

- `M-x niwa-github-start` registers the connection and recovers saved state.
- `M-x niwa-github-poll-now` reads the issue's comments once. A comment that
  mentions the agent as a whole `@login` (not in code, quotes or an email) from
  an allowed author starts work; later comments on the bound issue continue the
  same session only when `:follow_up_when` allows them, and a rejected one is
  recorded as no-match so a later replay cannot start work from it.
- At first delivery, the Inbox checks the original recipient, binding
  generation, and current admission matchers again. A released or replaced
  binding, changed matcher, or unreadable or unverifiable admission holds the
  unread input. Replay does not retarget it; send a new qualifying event if the
  work is still needed. This does not cancel a running turn, hold unrelated
  owner reports, or change Outbox reply authority.
- Admitted comments run like the owner's prompts, with the deployment's access
  to files, shell, network, and live Lisp. Enable Inbox routes only for input you
  trust with that access. See [Tool execution and access](permissions.md).
- A `#issuecomment-N` reference on the pinned issue is added as quoted context;
  an unavailable one is noted, and a lookup that may succeed later stops the
  poll with a warning so it is retried.
- Replies are drafts by default. With `reviewed`, approval covers only the
  exact text and destination shown in Outbox review. With `allow` a standing
  grant posts to this issue only. A tool result or internal report does not
  authorize a post. The first reviewed or allowed grant waits for
  `M-x niwa-workspace-inbox-accept-pending-settings`,
  which explains what admitted work can access. Posted replies are public.
  Nothing posts before you accept the disclosure. If you wrote the settings
  directly (no pending update), sends are refused with a visible warning until
  you run `M-x niwa-workspace-inbox-accept-disclosure`. A send refused earlier
  stays refused, so stage a fresh draft afterwards.
- `M-x niwa-github-watch-pr-now` asks for one owner notice when a pull request
  merges. The session that opened it keeps its private context.
- The token may be your own account's. `:agent` is then a handle you mention,
  not a real login; the adapter recognizes its posted replies by comment ID, so
  they never come back as your follow-ups. A post whose response was lost can
  come back once.
- The API origin must be HTTPS (or loopback HTTP); redirects are refused and the
  token is read from `:token-function` per request and stored nowhere.

## One delivering Emacs per workspace

Several Emacs processes may share a workspace's `.niwa/` store, but only one
writes its Outbox ([`niwa-workspace-writer.el`](../niwa-workspace-writer.el)).
The first to stage or send claims it; the claim lasts as long as that Emacs
lives, and passes to another only when the first is proven gone. A second
Emacs leaves its sends `staged`, warns that another host owns delivery, and
sends nothing. It never takes over from a host that is merely paused, and no
deadline or confirmation prompt overrides that. A send the dead host had
started stays `unknown`; it is never resent.

Supported: every host runs on one Linux kernel and PID namespace, as the same
user, with a local `.niwa/` store. Not supported: a store on a network or
TRAMP file system, or hosts on different machines. They stay held rather than
deliver. The cost is availability: while an Emacs is alive, paused or not, no
other Emacs delivers. After a reboot, or when a claim names another boot, PID
namespace or user, or cannot be read, every host stays held and its
sends stay `staged`. Niwa offers no override or recovery step; only independent
proof that the old sender cannot act could justify clearing the claim.
