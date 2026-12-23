#!/bin/sh
# One fail-fast entry point for CI, local merge checks and, with --no-tests,
# the pre-commit hook.
set -eu

# Nested standalone Eask invocations must start as Eask, not plain Node.
unset PKG_EXECPATH

python3 scripts/check-standards.py
eask clean elc
# Keep warnings, errors and Eask's one-line total; drop a per-file success line
# for every library.
log=$(mktemp)
trap 'rm -f "$log"' EXIT
status=0
eask compile --strict >"$log" 2>&1 || status=$?
grep -v -e '^Compiling .*\.\.\. done' -e '^[[:space:]]*$' "$log" || true
[ "$status" -eq 0 ] || exit "$status"
if [ "${1-}" = --no-tests ]; then
    # Compiled files would shadow later edits.
    exec eask clean elc
fi
# The existing runner cleans the compiled files before loading test sources.
eask run script test -- "$@"
