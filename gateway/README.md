# niwa event gateway

The gateway publishes bounded, untrusted GitHub snapshots to niwa's host inbox.
It runs separately from Emacs and reads only the configured repositories.
It tracks Dependabot pull requests, including Actions and base-staleness facts.
A pull request missing from the open list stays tracked until GitHub confirms
it closed or merged.

The gateway also reads issue and pull request **conversation comments**, not
inline review comments, review bodies, or commit comments. The first scan reads
available history; later scans overlap their previous cutoff by one minute. If a
comment repeats across pages, the gateway keeps the cutoff for the next scan.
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
  "repositories": ["FrauH0lle/niwa.el"],
  "token_file": "/home/alex/.config/niwa-gateway/token"
}
```

Use a fine-grained GitHub PAT scoped to the configured repositories with
**Pull requests**, **Issues**, **Actions**, and **Contents** set to **read**.
Keep it outside the inbox in
`~/.config/niwa-gateway/token`, mode `0600`. The gateway sends it only in
GET requests to `https://api.github.com` and does not follow redirects.
The gateway refuses inbox paths (including symlink aliases) for the token and
any group or other permissions on its file. It never accepts
a token in the config, on the command line, or from the environment. Keep the
desktop config, token, and inbox on the restricted-run deny list. These modes
do not hide the credential from other processes running as your user.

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
unassigned entries; it does not start runs. Set the option to nil to stop polling.

```text
stage replay batch -> publish to new/ -> commit ledger -> advance checkpoints
```

Keep `.gateway/` when restarting. If publication stops before the ledger
commit, the next cycle republishes the staged entries with the same IDs and
timestamps, even if a consumer already claimed them or the source changed.
After the ledger commit, recovery finishes the checkpoint without republishing.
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
the first publication. Per-repository success and rate are null until known
in the current process, and an empty `last_error` means no current error.
The poll interval is a duration string. See the shared
[schema-1 fixtures](testdata/contract/) for exact field names and types.
GitHub's rate-limit and polling headers may delay a request beyond the
configured interval; conditional response caches are kept only in memory.
