# Verifies that a Shelf.app a script found is actually built from this
# repository's current HEAD — not merely the newest by a bundle folder's own
# mtime, which lies.
#
# Sourced, not run — the same shape Scripts/no-foreign-shelf.sh has.
#
# ## Why this exists
#
# Every script under Scripts/ that drives the window finds "the newest
# Shelf.app" the same way: list every built bundle under DerivedData, sort by
# the bundle *directory's* own modification time, take the first one whose
# executable exists. That directory's mtime does not always change when an
# incremental Xcode build only rewrites files nested inside it — a
# recompiled string catalogue, a relinked binary — so a build from five days
# earlier was once picked over one finished a minute before, and the symptom
# looked exactly like a missing German translation rather than a stale
# build (docs/BACKLOG.md, Sprint 11).
#
# ## Which of the two fixes Erik asked for, and why
#
# Hashing the bundle's own executable against "the one that would be built
# right now" needs something fresh on the other side of that comparison,
# which means building — and a check must never quietly build anything of
# its own. Stamping the commit costs nothing but a string read back:
# `SHELF_BUILD_COMMIT`, a build setting `project.yml` substitutes into the
# built `Info.plist` exactly the way `CFBundleShortVersionString` already
# gets `MARKETING_VERSION` — set from the Makefile's own `xcodebuild …
# SHELF_BUILD_COMMIT="$(git rev-parse HEAD)"` on every `make app` and `make
# app-debug`. **Not** a build phase script editing the bundle after the
# fact: the first version of this fix did exactly that, and it silently
# broke the app's own code signature (`codesign --verify` started failing
# with "invalid Info.plist (plist or signature have been modified)"),
# because Xcode had already signed the bundle by the time a custom
# `postbuildScripts` phase ran. A build setting is substituted into
# `Info.plist` before signing ever happens, the same way every other
# `$(…)`-templated key in this project's `Info.plist` already is — nothing
# is ever touched afterward. This file only ever reads the resulting string
# back out of the built bundle and compares it with a fresh `git rev-parse
# HEAD`, run now, in the caller's own repository.
#
# **What this does not catch**: an edit made *after* the last build, with
# `HEAD` itself unmoved — that is still on whoever drives a script to have
# actually run `make app` since editing, exactly as it always was. What this
# fixes is the bug that was actually found: a build from a stale commit
# being mistaken for the current one.
#
# ## Use
#
#     . "$HERE/current-shelf-app.sh"
#     APP="…"  # however the caller already found its candidate
#     verify_shelf_app_is_current "$APP" || exit 1
#
# Prints nothing on success. On a mismatch, prints what commit the bundle
# was actually built from and what this repository's HEAD is now, and
# returns 1 — it never guesses which build was meant and never rebuilds
# anything to find out.
verify_shelf_app_is_current() {
    local app="${1:?verify_shelf_app_is_current needs a Shelf.app path}"
    local repo_root
    repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    local expected
    expected="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null)" || {
        echo "current-shelf-app: could not read $repo_root's own HEAD" >&2
        return 1
    }
    local plist="$app/Contents/Info.plist"
    local stamped=""
    if [ -f "$plist" ]; then
        stamped="$(/usr/libexec/PlistBuddy -c "Print :ShelfBuildCommit" "$plist" 2>/dev/null || true)"
    fi
    if [ -z "$stamped" ]; then
        echo "current-shelf-app: FAILED – $app carries no build-commit stamp at all." >&2
        echo "  It predates this check, or was built before project.yml's stamping build" >&2
        echo "  phase existed. Expected HEAD $expected. Run 'make app' (or 'make app-debug')" >&2
        echo "  to rebuild — this never rebuilds it for you." >&2
        return 1
    fi
    if [ "$stamped" != "$expected" ]; then
        echo "current-shelf-app: FAILED – $app was built from commit $stamped," >&2
        echo "  but this repository's HEAD is now $expected. Run 'make app' (or" >&2
        echo "  'make app-debug') to rebuild before driving the window with it." >&2
        return 1
    fi
    return 0
}

# ## Whose build is it? The workspace, not only the commit
#
# The commit stamp proves *which commit* a bundle was built from, not *which
# working tree*. Two worktrees on the same commit each have their own
# DerivedData root, both stamped with the same HEAD, and a smoke run in one
# could pick — by mtime — the other's build, with the other's uncommitted
# changes in it (measured 11 November 2026: "2 built candidates are stamped
# with HEAD"). Xcode records, in the DerivedData root's own `info.plist`, the
# `WorkspacePath` of the project the root was made for; a candidate counts
# only when that is *this* repository's `Shelf.xcodeproj`. Read, never
# written: nothing is rebuilt and nothing is guessed.
#
# `shelf_app_derived_data_root` prints the root of a bundle that lives under
# `<root>/Build/Products/…`; `shelf_app_workspace` prints what that root's
# `info.plist` says it was built from (empty if it says nothing). Paths are
# compared physically (`pwd -P`) so a symlinked checkout does not look foreign.
shelf_app_derived_data_root() {
    local app="${1:?needs a Shelf.app path}"
    case "$app" in
        */Build/Products/*) echo "${app%%/Build/Products/*}" ;;
        *) return 1 ;;
    esac
}

shelf_app_workspace() {
    local root
    root="$(shelf_app_derived_data_root "${1:?needs a Shelf.app path}")" || return 0
    /usr/libexec/PlistBuddy -c "Print :WorkspacePath" "$root/info.plist" 2>/dev/null || true
}

# Succeeds when the bundle was built from this repository's own project.
# A path that cannot be resolved (the working tree was removed) never matches.
shelf_app_built_from_this_worktree() {
    local app="${1:?needs a Shelf.app path}" repo_root="${2:?needs the repository root}"
    local workspace
    workspace="$(shelf_app_workspace "$app")"
    [ -n "$workspace" ] || return 1
    local dir
    dir="$(cd "$(dirname "$workspace")" 2>/dev/null && pwd -P)" || return 1
    [ "$dir/$(basename "$workspace")" = "$(cd "$repo_root" && pwd -P)/Shelf.xcodeproj" ]
}

# ## The search itself, not only the check on what it hands back
#
# `verify_shelf_app_is_current` above can only refuse a candidate that
# discovery already picked — and every caller's own discovery picked by the
# bundle *directory's* mtime, the exact thing this file's own history
# (above) found unreliable. A stray old build could win that sort and then
# be correctly refused, where taking the one actually stamped with HEAD in
# the first place is not a guess: `SHELF_BUILD_COMMIT` exists precisely to
# say which commit a candidate was built from, so choosing the candidate
# whose stamp reads `HEAD` is exact, not a preference among equals.
#
# ## Use
#
#     . "$HERE/current-shelf-app.sh"
#     APP="${SHOT_APP:-}"
#     if [ -z "$APP" ]; then
#         APP="$(find_current_shelf_app)" || exit 1
#     fi
#
# Prints the chosen bundle's path to stdout and returns 0. If more than one
# candidate qualifies (this tree's Debug and Release builds, say), the newest
# of those wins by mtime and a single line to stderr says so — never
# silently, since two identical stamps still means two different files were
# considered.
#
# `SHELF_DERIVED_DATA` overrides where to look (default
# `~/Library/Developer/Xcode/DerivedData`); it exists so
# `Scripts/test-current-shelf-app.sh` can search a fixture, not the real one.
#
# A candidate must also have been built from *this* working tree (see "Whose
# build is it?" above): a bundle stamped with HEAD but built from another
# worktree is listed on stderr as foreign and never chosen.
#
# If no candidate under DerivedData qualifies, nothing is
# printed to stdout, every candidate that *was* found is named on stderr
# together with the commit each carries (or "no build-commit stamp at all"
# for one built before this check existed), and this returns 1. It never
# rebuilds anything and never falls back to a guess.
find_current_shelf_app() {
    local repo_root
    repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    local expected
    expected="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null)" || {
        echo "find_current_shelf_app: could not read $repo_root's own HEAD" >&2
        return 1
    }
    local best="" best_mtime=-1 matches=0
    local report=""
    while IFS= read -r line; do
        local mtime="${line%% *}"
        local candidate="${line#* }"
        [ -x "$candidate/Contents/MacOS/Shelf" ] || continue
        local plist="$candidate/Contents/Info.plist"
        local stamped=""
        if [ -f "$plist" ]; then
            stamped="$(/usr/libexec/PlistBuddy -c "Print :ShelfBuildCommit" "$plist" 2>/dev/null || true)"
        fi
        local foreign=""
        shelf_app_built_from_this_worktree "$candidate" "$repo_root" ||
            foreign="  [built from $(shelf_app_workspace "$candidate" | sed 's/^$/an unknown workspace/')]"
        report="${report}  ${stamped:-<no build-commit stamp>}  $candidate${foreign}"$'\n'
        if [ "$stamped" = "$expected" ] && [ -z "$foreign" ]; then
            matches=$((matches + 1))
            if [ "$mtime" -gt "$best_mtime" ]; then
                best="$candidate"
                best_mtime="$mtime"
            fi
        fi
    done < <(find "${SHELF_DERIVED_DATA:-$HOME/Library/Developer/Xcode/DerivedData}" -name "Shelf.app" -path "*/Build/Products/*" \
        -not -path "*Index.noindex*" -maxdepth 6 -exec stat -f '%m %N' {} \; 2>/dev/null | sort -rn)

    if [ -z "$best" ]; then
        echo "find_current_shelf_app: FAILED – no built Shelf.app under DerivedData is stamped with" >&2
        echo "  this repository's current HEAD ($expected) *and* built from this working tree's" >&2
        echo "  own $repo_root/Shelf.xcodeproj." >&2
        if [ -n "$report" ]; then
            echo "  Every candidate found, and what commit each was built from:" >&2
            printf '%s' "$report" >&2
        else
            echo "  No Shelf.app at all was found under DerivedData." >&2
        fi
        echo "  Run 'make app' (or 'make app-debug') to build one from HEAD, or pass" >&2
        echo "  SHOT_APP=<path> to name a bundle directly and skip this search." >&2
        return 1
    fi
    if [ "$matches" -gt 1 ]; then
        echo "find_current_shelf_app: $matches built candidates are stamped with HEAD ($expected) and built from this tree;" >&2
        echo "  using the newest: $best" >&2
    fi
    echo "$best"
    return 0
}
