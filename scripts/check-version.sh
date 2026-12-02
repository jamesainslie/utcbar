#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Check that a release tag matches the version in macos/Info.plist and
# build.zig.zon, and that CHANGELOG.md has a section for it.
#
# Usage: scripts/check-version.sh v0.1.0
#        scripts/check-version.sh v0.2.0-rc.1   (a prerelease of 0.2.0)
#
# Prints key=value lines for $GITHUB_OUTPUT:
#   version=0.2.0-rc.1
#   base_version=0.2.0
#   prerelease=true

set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
readonly root

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

plist_version() {
    sed -n '/<key>CFBundleShortVersionString<\/key>/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' "$root/macos/Info.plist"
}

zon_version() {
    sed -n 's/^[[:space:]]*\.version = "\(.*\)",$/\1/p' "$root/build.zig.zon"
}

main() {
    [[ $# -eq 1 ]] || die "usage: $0 <tag>"
    local tag="$1"

    [[ "$tag" =~ ^v(([0-9]+\.[0-9]+\.[0-9]+)(-[0-9A-Za-z.]+)?)$ ]] ||
        die "tag $tag is not of the form vX.Y.Z or vX.Y.Z-suffix"
    local version="${BASH_REMATCH[1]}"
    local base="${BASH_REMATCH[2]}"
    local prerelease=false
    [[ -n "${BASH_REMATCH[3]}" ]] && prerelease=true

    local plist zon
    plist="$(plist_version)"
    zon="$(zon_version)"
    [[ "$plist" == "$base" ]] || die "tag $tag does not match CFBundleShortVersionString $plist in macos/Info.plist"
    [[ "$zon" == "$base" ]] || die "tag $tag does not match .version $zon in build.zig.zon"
    grep -q "^## \[$base\]" "$root/CHANGELOG.md" || die "CHANGELOG.md has no section for $base"

    printf 'version=%s\nbase_version=%s\nprerelease=%s\n' "$version" "$base" "$prerelease"
}

main "$@"
