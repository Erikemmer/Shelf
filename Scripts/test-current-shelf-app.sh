#!/bin/bash
# Self-test for find_current_shelf_app (Scripts/current-shelf-app.sh) against a
# fixture DerivedData, never the real one: two working trees on the *same*
# commit, each with its own build, must each choose their own — the failure
# measured on 11 November 2026 ("2 built candidates are stamped with HEAD").
#
# Builds nothing and starts nothing; it only writes plists. Everything goes
# under a temporary folder this script makes and removes itself.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
. "$HERE/current-shelf-app.sh"

HEAD_SHA="$(git -C "$REPO" rev-parse HEAD)" || exit 1
TMP="$(mktemp -d "${TMPDIR:-/tmp}/shelf-find-app.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
FAILED=0

# make_build <derived-data-root-name> <workspace-dir> <commit> → bundle path
make_build() {
    local root="$TMP/dd/$1" app
    app="$root/Build/Products/Release/Shelf.app"
    mkdir -p "$app/Contents/MacOS"
    : >"$app/Contents/MacOS/"Shelf
    chmod +x "$app/Contents/MacOS/"Shelf
    /usr/libexec/PlistBuddy -c "Add :ShelfBuildCommit string $3" "$app/Contents/Info.plist" >/dev/null
    /usr/libexec/PlistBuddy -c "Add :WorkspacePath string $2/Shelf.xcodeproj" "$root/info.plist" >/dev/null
    echo "$app"
}

expect() { # expect <label> <wanted> <got>
    if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1: wanted '$2', got '$3'" >&2; FAILED=1; fi
}

mkdir -p "$TMP/other"
MINE="$(make_build Shelf-mine "$REPO" "$HEAD_SHA")"
sleep 1 # the other tree's build is the *newer* one — mtime alone would pick it
THEIRS="$(make_build Shelf-theirs "$TMP/other" "$HEAD_SHA")"
export SHELF_DERIVED_DATA="$TMP/dd"

expect "own build chosen although another tree's is newer and same commit" \
    "$MINE" "$(find_current_shelf_app 2>/dev/null)"

# And the other way round: from the other tree's point of view. The helper
# takes the repository root as an argument, so this needs no second checkout.
shelf_app_built_from_this_worktree "$THEIRS" "$TMP/other" && r=yes || r=no
expect "the other tree recognises its own build" yes "$r"
shelf_app_built_from_this_worktree "$MINE" "$TMP/other" && r=yes || r=no
expect "the other tree rejects ours" no "$r"

rm -rf "$TMP/dd/Shelf-mine"
find_current_shelf_app >/dev/null 2>"$TMP/err" && r=chosen || r=refused
expect "only a foreign build left: refused, not guessed" refused "$r"
grep -q "built from $TMP/other" "$TMP/err" && r=named || r=silent
expect "the refusal names the foreign build" named "$r"

[ "$FAILED" -eq 0 ] && echo "test-current-shelf-app: ok" || exit 1
