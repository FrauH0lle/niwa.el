---
name: "Deployment access and diagnostic references"
description: "Find the authoritative SSH, host Compose, and relay installation configuration without mistaking a release for a running deployment."
type: reference
modified: 2026-12-09
---

- **SSH access:** Use the machine-local `~/.ssh/config` for current connection and identity settings. `niwa-host` and `niwa-relay` replaced the old `mevedel-*` aliases in the November 21, 2026 cutover; recheck aliases and reachability rather than assuming the cutover snapshot still holds.
- **Host configuration:** The host kit is `FrauH0lle/niwa-host`, locally under `~/Projekte/niwa-host`, not `~/niwa-host`. For the configured public/private lobby boundary start with `~/Projekte/niwa-host/compose.yaml`; its opening comment identified the per-lobby container as the boundary in the December 9, 2026 local source inspection. That inspection did not establish the running deployment. For live configuration, inspect the kit and the `niwa` user's `niwa-host.service`, `niwa-host-update.timer`, `niwa-host-update.service`, and `niwa-host-refs.timer`. In the November 29 snapshot the kit was at `/home/niwa/niwa-host`, with updater `update` and source checkout `src/niwa`. Reading the revision as `niwa` worked when root's Git reported dubious ownership. The checkout establishes the installed source revision, not which artifacts a running Emacs has loaded.
- **Relay:** `relay/README.md` and `.github/workflows/relay.yml` describe release publication. Check the relay host's `relay-update.timer`, `relay-update.service`, and `/usr/local/sbin/relay-update` for installation, and `niwa-relay.service` for what is running. A push or published release does not establish installation or activation. See `relay/AGENTS.md` and `relay/README.md` for current build and viewer contracts.
- **Desktop:** The November 21 cutover moved the source checkout from `~/Projekte/mevedel` to `~/Projekte/niwa.el`; it recorded the installed build under `~/.emacs.d/straight/build/niwa`. Find the relay setting in the local Emacs configuration (`~/.emacs.d/site-lisp/secrets.el` in that snapshot). Repository diagnostics are under `benchmark/collab-latency/`.

These are dated pointers for locating current configuration, not authorization to deploy, restart, or otherwise mutate remote state.

**Sources:** November 21 post-cutover login observations; November 29 deployment journal, session `2026-11-29T12-38-3dc10b84ee22`, turn 8; December 9 local Bash and Read results, session `2026-12-08T12-35-74e10973ab23`, `segment-0003.chat.org`, turn 57; earlier Claude project memories `mevedel-host-access.md` and `collab-relay-deployment.md`, curated on October 19 without a host connection.
