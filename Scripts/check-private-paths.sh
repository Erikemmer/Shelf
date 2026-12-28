#!/bin/bash
# Fails when a tracked file names somebody's home folder. This repository is
# public, and what a script photographs or dumps on one Mac is committed here:
# a path with an account name in it is not test material.
#
# `/Users/x/` and other made-up names of one letter are for tests.
#
# Usage: Scripts/check-private-paths.sh [folder]
set -uo pipefail
cd "${1:-$(dirname "$0")/..}" || exit 1

FOUND="$(git grep -nIE '/Users/[A-Za-z0-9._-]{2,}/' -- . ':!Scripts/check-private-paths.sh' \
    | grep -vE '/Users/(Shared|USER|runner|name|you)/' | cut -c1-160)"
if [ -n "$FOUND" ]; then
    echo "$FOUND"
    echo "check-private-paths: FAILED – write ~ instead of the home folder" >&2
    exit 1
fi
echo "check-private-paths: ok"
