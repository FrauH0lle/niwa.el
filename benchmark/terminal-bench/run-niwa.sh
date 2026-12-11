#!/usr/bin/env bash
# Run one Terminal-Bench trial with niwa against a running task container.
#
# Usage: run-niwa.sh CONTAINER INSTRUCTION-FILE OUT-DIR
#
# Required environment: NIWA_TB_PROVIDER (exported provider file) and
# NIWA_TB_MODEL.  Optional: NIWA_TB_EFFORT, NIWA_TB_PRESET, NIWA_TB_TIMEOUT,
# NIWA_TB_QUIET, NIWA_TB_WORKDIR, NIWA_TB_EMACS_PACKAGES (directory whose
# subdirectories hold the dependency builds; default: the user's straight
# builds, so the trial loads the same gptel as the configured Emacs).
set -euo pipefail

if [ $# -ne 3 ]; then
  echo "usage: $0 CONTAINER INSTRUCTION-FILE OUT-DIR" >&2
  exit 64
fi

container=$1
instruction=$(realpath "$2")
out=$(realpath -m "$3")
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
packages=${NIWA_TB_EMACS_PACKAGES:-$HOME/.emacs.d/straight/build}

export DOCKER_HOST=${DOCKER_HOST:-unix:///run/user/$(id -u)/podman/podman.sock}
mkdir -p "$out"

# niwa starts remote children with an empty process environment, and TRAMP's
# docker method starts a fresh local client for each asynchronous child, so
# that client cannot rely on DOCKER_HOST from the environment.
docker_client="$out/docker-client"
printf '#!/bin/sh\nDOCKER_HOST=%q exec %q "$@"\n' "$DOCKER_HOST" "$(command -v docker)" > "$docker_client"
chmod +x "$docker_client"
export NIWA_TB_DOCKER_PROGRAM=$docker_client

# niwa's remote workspaces need rg, bash, setsid and python3 in the target.
docker exec "$container" sh -c '
  missing=""
  for p in rg bash setsid python3; do command -v "$p" >/dev/null 2>&1 || missing="$missing $p"; done
  [ -z "$missing" ] && exit 0
  echo "installing niwa target tools:$missing" >&2
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ripgrep bash util-linux python3 >/dev/null
  elif command -v apk >/dev/null 2>&1; then
    apk add --quiet ripgrep bash util-linux python3
  else
    echo "no supported package manager for:$missing" >&2; exit 1
  fi' 2>&1 | tee "$out/target-setup.log"

load_args=(-L "$repo")
for dir in "$packages"/*/; do
  case $(basename "$dir") in niwa) continue ;; esac
  load_args+=(-L "${dir%/}")
done

NIWA_TB_CONTAINER=$container NIWA_TB_INSTRUCTION=$instruction NIWA_TB_OUT=$out \
  emacs --batch -Q "${load_args[@]}" --eval '(setq load-prefer-newer t)' \
  -l "$here/niwa-tb-run.el" 2>&1 | tee "$out/emacs.log"
exit "${PIPESTATUS[0]}"
