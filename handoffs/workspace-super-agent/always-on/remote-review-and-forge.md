# Historical snapshot: remote review and forge actions

Sources: the always-on design map and the PRDs and companion reports for
**C: Propose path**, **D: Phone remote requests**, **E: Credential proxy**, and
**F: GitLab support and the forge interface**. These are historical design
choices, not current workspace behavior or proof of live readiness. See the
[index](README.md#which-branch-to-read) for tracked contracts.

## Preparing work and sending it are different decisions

Spec C kept source-triggered work in a private checkout. The run could
prepare a change but could not publish it. The owner reviewed the exact
change and destination; host code, not the run, published it. A bot fork
limited the bot's authority at the forge as well: it could propose without
being able to push to the upstream branch or merge. An owner-directed session
had a separate publication path. The design report called out a key review
hazard: if the comparison changes, approval of the old view is not approval
of the new one.

| Historical ceiling | External effect | Boundary that matters |
| --- | --- | --- |
| Report | Tell the owner what happened | Source access does not imply source write authority. |
| Propose | Publish a reviewed change request | The exact reviewed revision and destination matter; proposal authority does not include merging. |
| Apply | Merge that change request at the approved head | Verify the target and approved state at the write boundary. |
| Operate | Dispatch a specifically authorized workflow | Authority to merge or to ask for work does not include authority to dispatch. |

Spec E proposed keeping forge write credentials in the gateway and separating
code-owned forge operations from the run-facing model broker. Evidence
supplied by the requesting session would not be enough to widen authority:
the gateway would check separate owner authorization and its own records.
The proposal called for recording write intent before a call and checking
forge evidence after interruption. **Unknown** means hold, not resend. This
is a useful parallel to the workspace Outbox's uncertain-send rule, not the
same ledger or takeover mechanism.

## A phone changes the review surface, not the grant

Spec D kept the workspace lobby as the phone's starting point. The lobby's
waiting state would reflect what that link could actually see and answer;
push would carry no decision content. The design distinguished a link's
**scope** (session, workspace, or host) from its **tier** (what it can do
there). The owner-only host overview was separate from a workspace owner
link; a workspace link was not meant to expose notices for other projects.
Typing an ordinary owner request on a phone was not a standing assignment,
and tapping through a shortened view was not approval of an unseen diff.
The companion report treated narrow-screen and engine behavior as things to
verify, not guaranteed by the mockup.

Workspace integration's [narrowed interactions](../../../docs/collaboration.md#narrowed-interactions)
are the current comparison point: admission to work does not grant the
right to settle a private decision. The decision, its response, and its
wake are kept within the authorized audience.

## Forge identity is part of the approval

Spec F used GitLab as the second forge to test what was genuinely shared.
It separated source polling, broker operations, and host publication, while
keeping common review and recovery semantics. A repository path or numeric
actor ID is not a global identity: the forge instance scopes thread and author
keys, checkpoints, and approvals. The older branch's tracked forge guide is
the source for its actual GitHub and GitLab support. None of that implies
GitLab support, a host-wide phone lobby, or brokered merge and dispatch on
workspace integration.
