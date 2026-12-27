#!/bin/bash
# Checks two things no script under Scripts/ may do again, inside `make lint`:
#
#   * `rm -rf "$SOMETHING"` in a script that never calls `require_own_folder`
#     (Scripts/own-folder.sh), or calls it only further down. Three scripts
#     deleted whatever folder they were given.
#   * `tell application "Shelf" to quit`, which ends a Shelf by name — Erik's,
#     if this run's own is already gone. `quit_own_shelf <pid>`
#     (Scripts/no-foreign-shelf.sh) is the way.
#
# A grep, not a parser, like the other guards here.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
FAILED=0

# Not guarded, and why: these delete only names they build themselves.
#   release.sh                 its own output folder, never an argument
#   test-*.sh                  their own `mktemp -d`
exempt() { case "$1" in release.sh | test-*.sh | own-folder.sh | check-own-folder-guard.sh) return 0 ;; esac; return 1; }

code_lines() { grep -nE "$2" "$1" | grep -vE '^[0-9]+:[[:space:]]*#'; }

for script in "$HERE"/*.sh; do
    name="$(basename "$script")"
    [ "$name" = "check-own-folder-guard.sh" ] && continue

    line="$(code_lines "$script" 'tell application \\?"Shelf\\?" to quit' | head -1)"
    if [ -n "$line" ]; then
        echo "own-folder: Scripts/$name:${line%%:*} ends Shelf by name; use quit_own_shelf <pid>" >&2
        FAILED=1
    fi

    exempt "$name" && continue
    removal="$(code_lines "$script" '(^|[^A-Za-z])rm -[a-zA-Z]*r' | grep -v 'echo ' | head -1)"
    [ -n "$removal" ] || continue
    guard="$(code_lines "$script" 'require_own_folder ' | head -1)"
    if [ -z "$guard" ] || [ "${guard%%:*}" -gt "${removal%%:*}" ]; then
        echo "own-folder: Scripts/$name:${removal%%:*} deletes a folder before require_own_folder was asked" >&2
        FAILED=1
    fi
done

[ "$FAILED" -eq 0 ] || exit 1
echo "own-folder: every script that deletes a folder asks first, and none ends Shelf by name."
