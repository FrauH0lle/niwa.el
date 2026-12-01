---
name: "Deployment access and diagnostic references"
description: "Locate the authoritative host and relay configuration, and distinguish a published release from the installed deployment."
type: reference
modified: 2026-12-01
---

# Deployment access and diagnostic references

## SSH configuration

The authoritative machine-local connection details are in `~/.ssh/config`.

As of the November 21, 2026 cutover, `niwa-host` was the rebuilt Emacs host CT (Ubuntu 26.04, Proxmox CT 102, new host key) and `niwa-relay` was the YunoHost relay server. Both aliases used root and pinned the LAN identity with `IdentitiesOnly yes`; bare batch logins had failed. The old `mevedel-host` and `mevedel-relay` aliases had been removed. Recheck the aliases and reachability rather than assuming this snapshot still holds.

## Where to check what is deployed

- **Relay:** `relay/README.md` and `.github/workflows/relay.yml` describe release publication. The relay server's `relay-update.timer`, `relay-update.service`, and `/usr/local/sbin/relay-update` are separate pointers for installation. The November 29 deployment observed the service install a published release. A push or a published release alone does not establish that `niwa-relay.service` is running it. The November 21 snapshot placed the service at `127.0.0.1:7466` behind `niwa.skadonk.me`.
- **Emacs host:** The host kit is maintained in `~/Projekte/niwa-host` (`FrauH0lle/niwa-host`). Its live counterpart was `/home/niwa/niwa-host`, owned by `niwa`, with rootless containers `niwa-private` and `niwa-public` and Emacs socket `niwa`. Inspect the kit and the `niwa` user units (`niwa-host.service`, `niwa-host-update.timer`, `niwa-host-update.service`, `niwa-host-refs.timer`) for the current layout. The November 29 update used `/home/niwa/niwa-host/update`. Its installed source checkout was `/home/niwa/niwa-host/src/niwa`; reading the revision as `niwa` worked, while root's Git reported dubious ownership. That checkout establishes the installed source revision, not which artifacts a running Emacs has loaded.
- **Desktop:** The source checkout moved from `~/Projekte/mevedel` to `~/Projekte/niwa.el` on November 21. The package was built under `~/.emacs.d/straight/build/niwa`. The desktop relay setting is in the local Emacs configuration (`~/.emacs.d/site-lisp/secrets.el` in that snapshot). Repository diagnostic tooling is under `benchmark/collab-latency/`.

Browser/phone collaboration is actual usage: the relay was recorded as deployed on YunoHost and used from iPhones on August 18, 2026. Consult `relay/AGENTS.md` and `relay/README.md` for current build and viewer contracts.

These are dated pointers for checking current configuration and authority, not authorization to deploy, restart services, or mutate remote state.

**Sources:** November 21 post-cutover login observations; November 29 deployment journal, session `2026-11-29T12-38-3dc10b84ee22`, turn 8 (observed deployment and revision check); earlier Claude project memories `mevedel-host-access.md` and `collab-relay-deployment.md`, curated at the user's request on October 19 without a host connection.
