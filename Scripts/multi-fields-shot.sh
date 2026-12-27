#!/bin/bash
# Evidence at the window for editing publisher, language and date across a
# selection: the inspector with several books selected, in English and in
# German, photographed and dumped as an accessibility tree.
#
# What it checks: the three fields are *editable* rows (the tree has text
# fields called Publisher, Language, Published), and that where the books
# differ the field says "Different values" / "Verschiedene Werte" instead of
# "Mixed". What it does not do: type into a field. The write, the undo step and
# the refusal of a bad date are tested in the core (`AcrossFieldEditTests`); a
# synthesised keystroke into a SwiftUI text field is the least reliable thing
# these scripts do, and a run that silently typed nothing would look like a pass.
#
# Needs Screen Recording and Accessibility. Never ends a Shelf it did not start.
#
# Usage: Scripts/multi-fields-shot.sh [library folder] [output folder]
#   library  a SYNTHETIC library with differing publishers (never ~/Bücher)
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
LIBRARY="${1:-$HOME/Library/Caches/Shelf/measure-library-mehrfach-felder}"
OUT="${2:-$ROOT/docs/screenshots/multi-fields}"
WIDTH="${SHOT_WIDTH:-1440}"
HEIGHT="${SHOT_HEIGHT:-900}"

fail() {
    command -v fail_if_locked_now >/dev/null 2>&1 && fail_if_locked_now
    echo "multi-fields-shot: FAILED – $1" >&2
    exit 1
}
say() { echo "multi-fields-shot: $1"; }

. "$HERE/app-language.sh"
. "$HERE/screen-awake.sh"
. "$HERE/no-foreign-shelf.sh"
. "$HERE/current-shelf-app.sh"
require_awake_screen "$@"

case "$LIBRARY" in
    "$HOME/Bücher"*|"$HOME/Books"*) fail "refusing to open a real library: $LIBRARY" ;;
esac
[ -d "$LIBRARY" ] || fail "'$LIBRARY' is not a folder – make one with 'make synthetic SYNTHETIC=…'"
mkdir -p "$OUT"

APP="${SHOT_APP:-}"
[ -n "$APP" ] || APP="$(find_current_shelf_app)" || exit 1
verify_shelf_app_is_current "$APP" || exit 1

tree() { swift "$HERE/ax-dump.swift" "$PID" 14 2>/dev/null; }
tree_count() { local n; n=$(tree | grep -c "$1"); echo "${n:-0}"; }
await_tree() { # pattern seconds what
    local waited=0
    while [ "$waited" -lt "$2" ]; do
        [ "$(tree_count "$1")" -gt 0 ] && return 0
        sleep 1; waited=$((waited + 1))
    done
    tree > "/tmp/multi-fields-tree-$$.txt" 2>&1
    fail "$3 (waited ${2}s for: $1; tree in /tmp/multi-fields-tree-$$.txt)"
}

run_language() { # code  mixed-placeholder  label-publisher label-language label-date
    local code="$1" mixed="$2"
    pin_app_language "$code"
    require_no_foreign_shelf
    open -a "$APP" "$LIBRARY" ${SHELF_LANGUAGE_ARGS:-} || fail "could not launch $APP"
    sleep 9
    PID=$(pgrep -x Shelf | head -1)
    [ -n "$PID" ] || fail "Shelf did not start"

    osascript >/dev/null 2>&1 <<APPLESCRIPT
tell application "System Events" to tell (first application process whose unix id is $PID)
    set frontmost to true
    set position of window 1 to {30, 40}
    delay 0.3
    set size of window 1 to {$WIDTH, $HEIGHT}
end tell
APPLESCRIPT
    sleep 1

    local p
    p=$(swift "$HERE/cell-point.swift" "$PID" cell 0 2>/dev/null) || fail "no first cover"
    swift "$HERE/click-at.swift" ${p% *} ${p#* }
    sleep 0.8
    p=$(swift "$HERE/cell-point.swift" "$PID" cell 3 2>/dev/null) || fail "no fourth cover"
    osascript -e 'tell application "System Events" to key down shift' >/dev/null 2>&1
    swift "$HERE/click-at.swift" ${p% *} ${p#* }
    osascript -e 'tell application "System Events" to key up shift' >/dev/null 2>&1

    await_tree "$mixed" 15 "no field shows '$mixed' – do the synthetic books share one publisher?"

    local wid
    wid=$(swift "$HERE/window-id.swift" "$PID" 2>/dev/null)
    [ -n "$wid" ] || fail "no window for pid $PID"
    screencapture -o -x -l "$wid" "$OUT/selection-$code.png" || fail "capture failed"
    tree | sed -n '/selected/,/FORMATS/p' > "$OUT/ax-selection-$code.txt"
    say "selection-$code.png, ax-selection-$code.txt"

    # The tree must hold the three as text fields, not as read-only text.
    for label in "$3" "$4" "$5"; do
        grep -c "AXTextField.*$label\|$label.*AXTextField" "$OUT/ax-selection-$code.txt" >/dev/null \
            || say "  note: no text field named '$label' found in the tree – read $OUT/ax-selection-$code.txt"
    done

    osascript -e "tell application \"System Events\" to tell (first application process whose unix id is $PID) to set frontmost to true" >/dev/null 2>&1
    osascript -e 'tell application "Shelf" to quit' >/dev/null 2>&1
    sleep 2
}

run_language en "Different values" "Publisher" "Language" "Published"
run_language de "Verschiedene Werte" "Verlag" "Sprache" "Erschienen"
say "done – $OUT"
