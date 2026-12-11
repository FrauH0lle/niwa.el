# Interactive Workspace Trust Includes Plugin Hook Consent

Executable plugin hook consent is part of the plugin trust boundary, not just
plugin metadata. When an enabled plugin's hook surface changes, niwa keeps
plugin skills active but withholds executable hooks until the user reviews the
changed surface.

Consent identifies each hook file by its path relative to the plugin root and
the hash of its contents. Niwa executes rules parsed from the same snapshot
whose hash it verified. Editing or reordering declarations in one file does
not revoke consent for other files.

Consent also records the hash of each script the handlers' commands name, as
project hook trust does. A changed script does not withhold the whole plugin:
its handler alone is skipped with a warning until the user reviews the change.
The command line alone does not show what runs, so approving it would
approve whatever a later pull puts in its script.
Literal script arguments are resolved under the plugin root and launched by
their verified absolute paths; the working directory still comes from the
event or session. Otherwise review and launch could see different files.

On interactive workspace open, the [workspace trust question](../hooks.md#trust-and-permissions)
includes eligible hook files and scripts from enabled plugins alongside other
project files that need trust. Niwa remembers a refusal per file and content.
The workspace question and ordinary plugin activation respect explicit hook
opt-outs. Only explicit hook enable reverses them, for example through
`/plugin hooks NAME on`.

Until the user approves the changed hook surface, the session continues with
those hooks withheld and the plugin cockpit continues to show the pending
consent state. Noninteractive and batch contexts do not prompt or block.

Pending consent is user configuration and security state, not model context.
It is shown in the user-facing session/view surfaces and messages, not
injected as a model-visible reminder.

Consent is stored outside the workspace, in `plugin-consent.eld` under
`niwa-user-dir` beside project hook trust, keyed by workspace identity, plugin
and source, with the approved hook file and script hashes. Workspace files
hold activation only, so a copied or restored workspace carries no consent and
a revocation cannot be undone by restoring old state. Remote workspaces are
keyed by their TRAMP identity, so consent is per client machine.

## Decision history

Consent first lived in the workspace's plugin state file. A checkout or
restored workspace could then carry what looked like the user's approval, and
restoring old state undid a revocation. Signing that file with a per-user key
was considered and dropped; the user chose to move consent to user storage
(needs-user #10, 2026-11-28).

Previously, startup warned about pending consent and routed review to the
cockpit, one plugin at a time. The workspace question replaces that separate
review on open so users can make one decision without having to discover the
manual commands. It keys approvals to file contents rather than a list of
handlers so changes in order or multiplicity still require review.
