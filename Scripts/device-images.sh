#!/bin/bash
# Four e-readers made out of disk images, so Sprint 5 can be measured without
# four e-readers on the desk.
#
# `hdiutil` makes one image per device: FAT32 where a real reader is FAT32
# (Kindle, Tolino, PocketBook) and HFS+ for one of them, so the proof run sees
# both a volume with the 4 GB file limit and one without. Each image is then
# given the marker layout CONCEPT §8.1 names, and mounting it puts it under
# /Volumes where Shelf and `shelf-tool` find it exactly as they would a reader.
#
# What this does **not** prove is in docs/BACKLOG.md under "To check on real
# hardware": a real USB device, a cable pulled mid-transfer, a real
# KoboReader.sqlite, and the NSWorkspace mount notification itself.
#
# Usage:
#   Scripts/device-images.sh make [folder]     make and mount the four
#   Scripts/device-images.sh mount [folder]    mount ones already made
#   Scripts/device-images.sh unmount           detach them again
#   Scripts/device-images.sh small [folder] [free mb]
#                                              a nearly full FAT32 Kindle, for
#                                              the "no room" measurement
#
# It only ever writes to and detaches volumes that `hdiutil` says are its own
# images — a session never ends something it did not start (CLAUDE.md), and a
# real reader of the same name is refused, not written to.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CACHE="${DEVICE_IMAGE_DIR:-$HOME/Library/Caches/Shelf/measure-library-5/device-images}"
# Only the self-test (test-own-folder.sh) points this somewhere else.
VOLUMES="${SHELF_VOLUMES:-/Volumes}"
. "$HERE/own-folder.sh"

# name | file system | size | marker paths (space separated) | books folder
#
# Reference data, one row per device, and the same four the profiles in
# ShelfCore/Devices/Profiles/ describe. The volume names are the ones a real
# device mounts under, which is what makes the Tolino's name route real.
DEVICES=(
    "KOBOeReader|MS-DOS FAT32|64m|.kobo|"
    "Kindle|MS-DOS FAT32|64m|system documents|documents"
    "tolino|HFS+|64m|.tolino Books|Books"
    "PocketBook|MS-DOS FAT32|64m|system applications Books|Books"
)
# Literal, four rows: it cannot be empty unless the table above is edited
# down to nothing, a different, visible change. Every "${DEVICES[@]}" below
# carries the same reasoning, right where it is used, rather than once here
# for the whole file – a later use elsewhere would otherwise inherit a
# guarantee only this declaration earned (Sprint 16, Teil E/F).

say() { echo "device-images: $1"; }
fail() { echo "device-images: FAILED – $1" >&2; exit 1; }

volume_names() {
    local row
    # "${DEVICES[@]}" is never empty under set -u: the literal table above.
    for row in "${DEVICES[@]}"; do echo "${row%%|*}"; done
}

# Where the image at this path is mounted, or nothing. Asked of `hdiutil`,
# because a volume's *name* proves nothing: these images carry the names real
# readers mount under, so a reader on the desk answered every check by name —
# and the proof run then wrote its books and its database onto it.
mount_point_of() {
    hdiutil info -plist 2>/dev/null | python3 -c '
import os, plistlib, sys
wanted = os.path.realpath(sys.argv[1])
try:
    images = plistlib.loads(sys.stdin.buffer.read()).get("images", [])
except Exception:
    sys.exit(1)
for image in images:
    if os.path.realpath(image.get("image-path", "")) == wanted:
        for entity in image.get("system-entities", []):
            if entity.get("mount-point"):
                print(entity["mount-point"])
                sys.exit(0)
sys.exit(1)' "$1"
}

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# The volume is there, and it is the image at this path. FAT32 mounts under an
# upper-case name, so the comparison ignores case like the file system does.
is_own_volume() { # <name> <image>
    local mounted
    mounted="$(mount_point_of "$2")" || return 1
    [ "$(lower "$mounted")" = "$(lower "$VOLUMES/$1")" ]
}

# Stops before anything is written when a volume of that name is something else.
require_no_foreign_volume() { # <name> <image>
    [ -d "$VOLUMES/$1" ] || return 0
    is_own_volume "$1" "$2" && return 0
    fail "$VOLUMES/$1 is not this script's disk image – a real reader? Eject it and run this again"
}

attach_own() { # <name> <image>
    hdiutil attach "$2" -quiet || fail "could not mount $1"
    is_own_volume "$1" "$2" || fail "$1 did not mount as $VOLUMES/$1 – is a real reader attached?"
}

make_images() {
    local row name
    # Every name first: half a set made beside a real reader helps nobody.
    # "${DEVICES[@]}" is never empty under set -u: the literal table above.
    for row in "${DEVICES[@]}"; do
        name="${row%%|*}"
        require_no_foreign_volume "$name" "$CACHE/$name.dmg"
    done
    mkdir -p "$CACHE" || fail "cannot make $CACHE"
    local fs size markers books image
    # "${DEVICES[@]}" is never empty under set -u: the literal table above.
    for row in "${DEVICES[@]}"; do
        IFS='|' read -r name fs size markers books <<< "$row"
        image="$CACHE/$name.dmg"
        if [ -f "$image" ]; then
            say "$name.dmg is already there – left alone"
            continue
        fi
        say "making $name ($fs, $size)"
        hdiutil create -size "$size" -fs "$fs" -volname "$name" -ov -quiet "$image" \
            || fail "hdiutil could not make $name"
    done
    mount_images
    lay_out
}

mount_images() {
    local row name rest image
    # "${DEVICES[@]}" is never empty under set -u: the literal table above.
    for row in "${DEVICES[@]}"; do
        name="${row%%|*}"
        image="$CACHE/$name.dmg"
        [ -f "$image" ] || { say "no $name.dmg yet – run 'make' first"; continue; }
        require_no_foreign_volume "$name" "$image"
        if [ -d "$VOLUMES/$name" ]; then
            say "$name is already mounted"
            continue
        fi
        attach_own "$name" "$image"
        say "mounted $VOLUMES/$name"
    done
}

# The marker folders each profile looks for. Made after mounting, because a
# FAT32 image has nothing in it until it is.
lay_out() {
    local row name fs size markers books marker
    # "${DEVICES[@]}" is never empty under set -u: the literal table above.
    for row in "${DEVICES[@]}"; do
        IFS='|' read -r name fs size markers books <<< "$row"
        is_own_volume "$name" "$CACHE/$name.dmg" || continue
        for marker in $markers; do
            # `.kobo` is a file marker on a Kobo (`.kobo/KoboReader.sqlite`),
            # and the database itself is written by `shelf-tool kobo-synthesise`
            # once there are books to describe. The folder is what goes here.
            mkdir -p "$VOLUMES/$name/$marker" || fail "could not make $marker on $name"
        done
        # A Kobo is recognised by its database, not by the folder, so an empty
        # placeholder goes in until the synthetic one replaces it.
        if [ "$name" = "KOBOeReader" ] && [ ! -f "$VOLUMES/$name/.kobo/KoboReader.sqlite" ]; then
            : > "$VOLUMES/$name/.kobo/KoboReader.sqlite"
        fi
        [ -n "$books" ] && mkdir -p "$VOLUMES/$name/$books"
        say "laid out $name: $markers"
    done
}

# The images under ~/Library/Caches/Shelf that carry this name, wherever in
# there they lie: `unmount` is not told the folder `make` was given.
own_mount_points() { # <name>
    hdiutil info -plist 2>/dev/null | python3 -c '
import os, plistlib, sys
cache = os.path.realpath(os.path.expanduser("~/Library/Caches/Shelf")) + os.sep
try:
    images = plistlib.loads(sys.stdin.buffer.read()).get("images", [])
except Exception:
    sys.exit(0)
for image in images:
    path = os.path.realpath(image.get("image-path", ""))
    if path.startswith(cache) and os.path.basename(path) == sys.argv[1] + ".dmg":
        for entity in image.get("system-entities", []):
            if entity.get("mount-point"):
                print(entity["mount-point"])' "$1"
}

unmount_images() {
    local name mounted
    while IFS= read -r name; do
        while IFS= read -r mounted; do
            hdiutil detach "$mounted" -quiet 2>/dev/null \
                && say "detached $name" \
                || say "could not detach $name (in use?)"
        done < <(own_mount_points "$name")
    done < <(volume_names; echo KindleSmall)
    return 0
}

# A nearly full Kindle, for measuring what happens when there is no room.
#
# Ballast rather than a tiny image, and that is not a stylistic choice:
# `hdiutil` refuses to make a FAT32 volume below about 40 MB on this Mac
# ("Der Vorgang ist nicht zugelassen" at 6, 12, 16 and 32 MB; 40 MB works), and
# 40 MB is more than a small transfer needs. So the card is made at the
# smallest size FAT32 allows and then filled to leave `$2` megabytes free —
# which is also closer to the real case, a reader with a year of books on it.
make_small() {
    local free_mb="${1:-3}"
    local size_mb=40
    mkdir -p "$CACHE"
    local image="$CACHE/KindleSmall.dmg"
    require_no_foreign_volume KindleSmall "$image"
    is_own_volume KindleSmall "$image" && hdiutil detach "$VOLUMES/KINDLESMALL" -quiet 2>/dev/null
    hdiutil create -size "${size_mb}m" -fs "MS-DOS FAT32" -volname "KindleSmall" -ov -quiet "$image" \
        || fail "could not make the small Kindle (FAT32 has a minimum size – try a larger one)"
    attach_own KindleSmall "$image"
    local mount="$VOLUMES/KINDLESMALL"
    mkdir -p "$mount/system" "$mount/documents"

    # Fill it, leaving room for the ballast file's own overhead.
    local ballast=$(( size_mb - free_mb - 2 ))
    [ "$ballast" -gt 0 ] && dd if=/dev/zero of="$mount/ballast.bin" bs=1m count="$ballast" 2>/dev/null
    say "mounted $mount (${size_mb} MB FAT32, ~${free_mb} MB free after ballast)"
    df -m "$mount" | tail -1
}

case "${1:-make}" in
    make | mount | small)
        is_under_shelf_cache "${2:-$CACHE}" || fail "'${2:-$CACHE}' is not inside ~/Library/Caches/Shelf"
        ;;
esac

case "${1:-make}" in
    make) CACHE="${2:-$CACHE}"; make_images ;;
    mount) CACHE="${2:-$CACHE}"; mount_images; lay_out ;;
    unmount|detach) unmount_images ;;
    small) CACHE="${2:-$CACHE}"; make_small "${3:-3}" ;;
    *) echo "usage: $0 {make|mount|unmount|small} [folder] [mb]"; exit 2 ;;
esac
