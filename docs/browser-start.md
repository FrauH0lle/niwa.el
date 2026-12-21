# Start in the browser

For a researcher who has never used Niwa. You need the private **owner link**
your host administrator sent you, and a GitHub repository you can spare. Nothing
here needs a command line.

Treat the owner link like a password: whoever opens it controls your Niwa
instance. Ask your administrator for a replacement if it leaks.

## First run

1. **Open the owner link.** You land on your workspace list. Bookmark the page;
   the link is how you come back.
2. **Sign in.** Choose **Sign in** (later **Account**) and follow the steps for
   your model provider. The account serves the whole instance, including
   background tasks, so it spends that account's quota. Enter keys here, never
   in chat. If it is the only usable provider and you have not chosen a default
   yet, Niwa makes it the default. Signing out or removing a key never changes
   a choice you made.
3. **Check Models.** The **Models** section below Account shows what each role
   uses. Under **All roles**, the provider you signed in to should be listed
   and usable. With more than one provider, or if a role reports that it needs
   setup, choose **All roles**, then a provider and model, then **Apply**. A
   provider with an API key field and no stored key is marked unusable.
4. **Make a workspace for the project.** **New workspace** creates one that
   is private to you; use it for the project instead of Personal, your first
   workspace, so its repositories, notes and tasks stay together.
5. **Connect GitHub.** Open the workspace's **Connections** tab. In its GitHub
   panel choose **Connect GitHub**, enter the shown code on github.com, install
   the Niwa GitHub App on your test repository and pick it. If approval comes later,
   choose **Check again** and verify again to refresh the entire list, even
   when other repositories already appear. This replaces the previous choices.
   Use **Next page** and **Previous page** for long lists. **Connect & check out**
   verifies the repository, clones it into its own `github-<id>` folder
   in the workspace (existing files stay untouched) and shows it as a row.
   Then **Start watching**. Use **Add repository** for more repositories;
   **Pause** and **Resume** stop and restart watching. GitHub access is
   read-only. Initially only your verified account can start work. Each row
   shows the accepted account IDs, collaborator access and any blocks.
   **Watching** means a live connector last polled all its feeds successfully.
   If a feed fails, the panel reports the failure until a successful retry.
   **No feeds enabled** means issues, pull requests and discussions are all off.
   You can still pause an enabled connection while it reconnects.
6. **Try the example.** **Copy example**, open a new issue in that repository
   and paste it. It names the bot and asks where the version is defined and for
   one test, privately and without edits. Nothing is posted to GitHub.
7. **Find the answer.** A task appears in the workspace list, marked **Needs
   you** if it is waiting for you. Open it for the issue, progress and answer,
   which stay in Niwa and not on GitHub. Later comments on that issue reach the
   same task without another mention.

## Boards as specs

A board is a whiteboard in the workspace's **Artifacts** tab. Draw what you want
built, **Attach** it to the task and ask the AI to follow it. The AI reads the
board as a picture and as a list of shapes. It reads when it looks and does not
watch: after you change a board, tell the task in the same conversation to
look again. Each reading names the board's revision, so you can check which
version it used. A model that cannot take images gets only the list of shapes.

## Review before anything leaves

Nothing reaches GitHub until you approve it, unless you set a connection's
**Draft pull request permission** to Allow (see below).

- **Review draft PR** or **Review draft reply** shows the exact text, repository
  and changes. **Approve** publishes one draft pull request or one reply, and a
  reply is public to everyone who can see the issue. **Reject** sends nothing.
- Only the host owner link can approve. Other links can read the proposal.
- Review comments on the draft PR come back to the same task, which updates the
  same branch. You merge it yourself; Niwa never merges.
- **Draft pull request permission** (host owner only, in the connection's
  settings) is **Reviewed** by default. **Allow** lets a task open and update
  draft pull requests on that connection without asking each time. Replies still
  follow **Reply permission**. Each draft is still checked against the exact
  request, and the list and receipt show it was sent under Allow. Switching back
  to Reviewed stops any not yet sent, and also any reply not yet sent. The
  setting appears only for a connection that can publish.

## Share and unshare

- **Share** on a workspace row first shows who will gain access, then lets host
  guests open it. **Unshare** ends that and keeps the files.
- **Invite** makes a labelled link at the level you choose. Revoking one link
  ends only that link; a link someone received separately keeps working.
- A board can be copied into another workspace as an independent copy, after the
  audience is shown.

## Disconnect

**Disconnect** in the GitHub panel stops watching and forgets the binding. The
checkout, tasks and history stay. It does not uninstall the app; do that in your
GitHub settings under Applications. Signing out under **Account** stops model
use for the whole instance but does not undo work already running.

## What the AI can reach

Know this before inviting anyone. A task is not confined to its workspace. It
runs as an account on the host, with that account's files, tools and network
and no per-command approval. The host administrator can read everything too.
Approval protects what is published, not what is read. The AI can read the
GitHub App key and any token on that account. Watching is read-only, and an
approved reply or pull request gets a short-lived token for that one action.
Niwa enforces your approval but shares the AI's account, so treat the host as
the trust boundary. Start with a disposable repository. See [tool access](permissions.md) and
[provider setup](workspace-providers.md).

## Checks only a person can do

The automated tests simulate sign-in and the GitHub connection. Before relying
on this page, one person should do the real sign-in and the real GitHub connect
in a desktop browser and again in a phone-sized one (375 by 629), then repeat
the first run from the owner link.
