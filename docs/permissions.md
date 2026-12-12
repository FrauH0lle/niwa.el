# Tool execution and access

Niwa runs tools directly, without per-tool approval or OS confinement for
Bash and Monitor. The deployment is the security boundary. For hosted work,
use a dedicated operating-system account, container, or VM with only the
files, credentials, and network access that admitted work needs.

## Admission and Outbox

- **Admission** controls who can queue work. Room links and Inbox routing
  decide whether input can enter a session. A link revocation can block
  queued room input. To stop unclaimed Inbox work, veto the author, close
  the source thread, or release its binding. Editing a start or follow-up
  matcher does not revoke a decision already made within its epoch.
- **Outbox** controls what gets posted. A draft is not a send, and approval
  applies only to the exact Outbox content reviewed. A tool result or internal
  report does not authorize an external post.

After admission, the sender does not change the session's tool authority.
Share posting-capable links and enable Inbox routes only for input you are
willing to let run with the deployment's access.

## Local workflow controls

Plan and Note drafts choose where preparatory work happens; they are not
sandboxes. Note Apply remains a separate user action. Rewind remains available
for reviewing and undoing recorded file changes. Native write tools check
protected Niwa state paths to avoid bypassing their normal state handlers;
that check is not an OS boundary.

Optional command review can use a [`PreToolUse` hook](https://github.com/FrauH0lle/niwa.el/blob/master/README.md#hooks)
matched to Bash. No review hook is enabled by default. A hook can block a
call or add advice; it does not grant authority or approve a post. The `Ask`
tool still lets an assistant ask the user a question.
