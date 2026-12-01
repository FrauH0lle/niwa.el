# niwa event gateway

The gateway publishes bounded, untrusted snapshots of repository changes to
niwa's host inbox. It runs separately from Emacs. This core build has no
GitHub adapter: it validates configuration and writes a heartbeat reporting
that the repository source is not configured, but does not contact GitHub.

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

Keep the token outside the inbox in `~/.config/niwa-gateway/token`, mode
`0600`. The gateway refuses inbox paths (including symlink aliases) for the
token and any group or other permissions on its file. It never accepts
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

After loading Niwa, set `niwa-dispatcher-inbox-directory` to the gateway's
absolute inbox path with Customize or `setopt`. One Niwa host consumes the
inbox, recovering `cur/` on startup and polling every 30 seconds, even with no
schedules. It claims `new/` entries into `cur/` and removes the claimed copy only
after a locked record commit (or a verified replay). Invalid or unsupported
files go to `rejected/`; a failed record write leaves the claim for retry.
Records live in the private `dispatcher/` directory beside the inbox. Intake
alone does not match assignments or start runs. Set the option to nil to stop
polling.

```text
stage replay batch -> publish to new/ -> commit ledger -> advance checkpoints
```

Keep `.gateway/` when restarting. If publication stops before the ledger
commit, the next cycle republishes the staged entries with the same IDs and
timestamps, even if a consumer already claimed them or the source changed.
After the ledger commit, replay is no longer needed. Checkpoints advance only
after a complete cycle; incomplete polls publish no entries for that repo.
An invalid ledger or staged batch stops polling and is left in place for
diagnosis. Do not delete these files to clear an error: that can lose change
history and lead to duplicate entries.

`gateway.json` is atomically replaced after each cycle. Times are UTC;
`committed_through` is the latest committed publication time, or null before
the first publication. Per-repository success and rate are null until known
in the current process, and an empty `last_error` means no current error.
The poll interval is a duration string. See the shared
[schema-1 fixtures](testdata/contract/) for exact field names and types.
