# Event gateway

These instructions apply to `gateway/` and its descendants.

Read [README.md](README.md) for configuration, the inbox contract, and recovery.

- Keep credentials in the gateway. Publish bounded untrusted facts, never
  trust decisions, credentials, or raw source errors.
- Coordinate schema changes with inbox consumers and update the contract
  fixtures and the tests on both sides.
- Preserve publication before ledger commit, and ledger commit before scan
  checkpoint advancement. Exercise recovery through real inbox files.

## Checks

From `gateway/`, run `gofmt`, `go vet ./...`, `go test ./...`, and `go build .`.
Host-side Elisp checks follow [the development guide](../docs/development.md).
