#!/bin/bash
# Self-test for own-folder.sh, synthetic-clean.sh and the reader check in
# device-images.sh, against a made-up HOME, a made-up /Volumes and a stand-in
# `hdiutil`. Nothing real is mounted, and nothing outside the temporary folder
# this script makes is written or removed.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/shelf-own-folder.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"
CACHE="$HOME/Library/Caches/Shelf"
FAILED=0

expect() { # expect <label> <wanted> <got>
    if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1: wanted '$2', got '$3'" >&2; FAILED=1; fi
}
verdict() { ( . "$HERE/own-folder.sh"; require_own_folder "$@" ) >/dev/null 2>&1 && echo yes || echo no; }

mkdir -p "$CACHE/work" "$CACHE/lib/.shelf" "$CACHE/calibre" "$HOME/Books/.shelf" "$HOME/victim"
: >"$CACHE/lib/.shelf/library.json"
: >"$CACHE/calibre/metadata.db"
: >"$HOME/Books/.shelf/library.json"
ln -s "$HOME/Books" "$CACHE/link"

expect "a working folder in the cache" yes "$(verdict "$CACHE/work")"
expect "one that is not there yet" yes "$(verdict "$CACHE/new/deeper")"
expect "the cache itself" no "$(verdict "$CACHE")"
expect "the cache itself, with a slash" no "$(verdict "$CACHE/")"
expect "out of the cache by .." no "$(verdict "$CACHE/../../../victim")"
expect ".. behind a folder that does not exist" no "$(verdict "$CACHE/none/../../x")"
expect "a link that leads out" no "$(verdict "$CACHE/link")"
expect "a folder elsewhere" no "$(verdict "$HOME/Books")"
expect "an empty path" no "$(verdict "")"
expect "a library in the cache" no "$(verdict "$CACHE/lib")"
expect "a library where one is expected" yes "$(verdict "$CACHE/lib" --library)"
expect "a Calibre library in the cache" no "$(verdict "$CACHE/calibre")"

for path in "$CACHE/" "$CACHE/../../../victim" "$CACHE/lib"; do
    "$HERE/synthetic-clean.sh" "$path" >/dev/null 2>&1 && r=ran || r=refused
    expect "synthetic-clean on ${path#"$HOME"/}" refused "$r"
done
[ -d "$CACHE/work" ] && [ -d "$HOME/victim" ] && [ -d "$CACHE/lib" ] && r=kept || r=gone
expect "and everything is still there" kept "$r"
"$HERE/synthetic-clean.sh" "$CACHE/work" >/dev/null 2>&1
[ -d "$CACHE/work" ] && r=kept || r=gone
expect "synthetic-clean still removes its own folder" gone "$r"

# ── A real reader that carries the image's name ──────────────────────────────
mkdir -p "$TMP/bin" "$TMP/Volumes/KOBOeReader/.kobo"
echo "somebody's reading history" >"$TMP/Volumes/KOBOeReader/.kobo/KoboReader.sqlite"
# Knows no images at all, and notes every attempt to make, mount or detach one.
cat >"$TMP/bin/hdiutil" <<STUB
#!/bin/bash
[ "\$1" = info ] || echo "\$*" >>"$TMP/hdiutil.log"
[ "\$1" = info ] && printf '<?xml version="1.0"?><plist version="1.0"><dict><key>images</key><array/></dict></plist>'
exit 0
STUB
chmod +x "$TMP/bin/hdiutil"
images() { PATH="$TMP/bin:$PATH" SHELF_VOLUMES="$TMP/Volumes" "$HERE/device-images.sh" "$@" >/dev/null 2>&1; }

images make "$CACHE/images" && r=made || r=refused
expect "make beside a real Kobo" refused "$r"
images unmount
expect "nothing was created, mounted or detached" "" "$(cat "$TMP/hdiutil.log" 2>/dev/null)"
expect "the Kobo's database is untouched" "somebody's reading history" \
    "$(cat "$TMP/Volumes/KOBOeReader/.kobo/KoboReader.sqlite")"

[ "$FAILED" -eq 0 ] && echo "test-own-folder: ok" || exit 1
