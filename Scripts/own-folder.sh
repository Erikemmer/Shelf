# The one check in front of every `rm -rf` a script here does. Sourced, not run.
#
# Three scripts took a folder as their first argument and deleted it, and a
# fourth asked "does the path start with ~/Library/Caches/Shelf/", which `..`
# answers with yes. A library handed to the wrong script was gone, and `rm`
# has no Trash. So the question is asked in one place, about the *resolved*
# path, and `make lint` (check-own-folder-guard.sh) fails on a script that
# deletes without asking it.
#
#     . "$HERE/own-folder.sh"
#     require_own_folder "$ROOT"            # refuses and exits
#     rm -rf "$ROOT"
#     require_own_folder "$LIB" --library   # a synthetic library is expected here

# The physical path, symlinks followed, also for a folder that is not there
# yet. Prints nothing and fails when the part that does not exist holds `..`.
resolved_path() {
    local path="$1" rest="" name base
    [ -n "$path" ] || return 1
    case "$path" in /*) ;; *) path="$PWD/$path" ;; esac
    while [ ! -d "$path" ]; do
        # A dangling link points somewhere this cannot see; it is not a folder.
        [ -L "$path" ] && return 1
        name="$(basename "$path")"
        case "$name" in . | ..) return 1 ;; esac
        rest="/$name$rest"
        path="$(dirname "$path")"
    done
    base="$(cd "$path" 2>/dev/null && pwd -P)" || return 1
    [ "$base" = "/" ] && base=""
    printf '%s\n' "$base$rest"
}

# Under ~/Library/Caches/Shelf, and not that folder itself.
is_under_shelf_cache() {
    local cache path
    cache="$(resolved_path "$HOME/Library/Caches/Shelf")" || return 1
    path="$(resolved_path "$1")" || return 1
    case "$path" in "$cache"/?*) return 0 ;; *) return 1 ;; esac
}

require_own_folder() {
    local path="$1" kind="${2:-}"
    if ! is_under_shelf_cache "$path"; then
        echo "refusing: '$path' is not a folder inside ~/Library/Caches/Shelf." >&2
        echo "          This script deletes that folder; it only does so there." >&2
        exit 2
    fi
    [ "$kind" = "--library" ] && return 0
    if [ -e "$path/.shelf/library.json" ] || [ -e "$path/metadata.db" ]; then
        echo "refusing: '$path' is a library, not this script's working folder." >&2
        exit 2
    fi
}
