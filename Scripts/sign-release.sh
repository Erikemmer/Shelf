# Signs the app a release ships, every program in it, and reads that back.
# Sourced by release.sh, not run.
#
# `xcodebuild archive` signs the app and, as an embedded framework,
# Sparkle.framework — but not the programs *inside* the framework: Autoupdate,
# Updater.app and the two XPC services keep the ad-hoc signature Sparkle ships
# them with. `codesign --verify --deep` accepts that, because each part is
# valid by itself. Notarisation asks for one Developer ID on all of them.
#
# So they are signed here from the inside out (each signature seals what is
# below it), the way Sparkle's own documentation gives for a build that does
# not go through Xcode's Organizer, and then every program is asked for its
# team, not only the outermost one.

# Every Mach-O file in the bundle, one per line.
programs_in() {
    find "$1" -type f -print0 | while IFS= read -r -d '' file; do
        case "$(file -b "$file")" in Mach-O*) printf '%s\n' "$file" ;; esac
    done
}

# sign_one <identity> <path> [codesign options…]
sign_one() {
    local identity="$1" path="$2" stamp="--timestamp"
    shift 2
    # An ad-hoc signature has nothing Apple could time-stamp.
    [ "$identity" = "-" ] && stamp="--timestamp=none"
    codesign --force --sign "$identity" --options runtime "$stamp" "$@" "$path" 2>&1
}

# sign_inside_out <app> <identity> <entitlements file to write>
sign_inside_out() {
    local app="$1" identity="$2" entitlements="$3" part
    local sparkle="$app/Contents/Frameworks/Sparkle.framework"
    # Read before anything is re-signed: the archive's own signature is the
    # only place that knows what Xcode expanded them to.
    codesign -d --entitlements - --xml "$app" >"$entitlements" 2>/dev/null || return 1
    [ -s "$entitlements" ] || { echo "the app carries no entitlements"; return 1; }
    # Xcode adds this one to builds meant for its debugger, never to an archive.
    if grep -q "get-task-allow" "$entitlements"; then
        echo "the app may be debugged (get-task-allow) – this is not an archived Release build"
        return 1
    fi

    for part in "$sparkle"/Versions/Current/XPCServices/*.xpc \
        "$sparkle/Versions/Current/Autoupdate" "$sparkle/Versions/Current/Updater.app"; do
        [ -e "$part" ] || { echo "Sparkle has no $(basename "$part") any more – read its signing notes"; return 1; }
        # Downloader.xpc is sandboxed by its own entitlements; keep them.
        sign_one "$identity" "$part" --preserve-metadata=entitlements || return 1
    done
    sign_one "$identity" "$sparkle" || return 1
    sign_one "$identity" "$app" --entitlements "$entitlements"
}

# verify_every_program <app> <team>: names each program that is not signed by
# that team with Hardened Runtime and a time stamp, and fails if there is one.
verify_every_program() {
    local app="$1" team="$2" program info bad=0 count=0
    while IFS= read -r program; do
        count=$((count + 1))
        info="$(codesign -d --verbose=2 "$program" 2>&1)"
        case "$info" in *"TeamIdentifier=$team"*) ;; *) echo "not signed by team $team: ${program#"$app"/}"; bad=1; continue ;; esac
        case "$info" in *flags=*runtime*) ;; *) echo "no hardened runtime: ${program#"$app"/}"; bad=1 ;; esac
        case "$info" in *"Timestamp="*) ;; *) echo "no secure time stamp: ${program#"$app"/}"; bad=1 ;; esac
    done < <(programs_in "$app")
    [ "$count" -gt 0 ] || { echo "no programs found in $app"; return 1; }
    [ "$bad" -eq 0 ] && echo "$count programs, all signed by the same team"
}
