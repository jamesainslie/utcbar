#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Build a universal UTCBar.app and wrap it in a drag-to-install disk image.
# Runs on macOS and needs zig, lipo, codesign and hdiutil.
#
# Environment:
#   CODESIGN_IDENTITY  Signing identity, such as "Developer ID Application:
#                      Jane Doe (TEAMID)". Defaults to "-" (ad-hoc), which
#                      runs locally but not on other Macs without a prompt.
#   NOTARY_PROFILE     notarytool keychain profile. Or set all three of
#   ASC_KEY_ID, ASC_ISSUER_ID, ASC_P8_PATH
#                      to notarize with an App Store Connect API key.
#                      Notarization runs only with a Developer ID identity.
#   REQUIRE_NOTARIZATION  Set to 1 to fail instead of skipping notarization
#                      when the identity or notary credentials are missing.
#                      The release workflow sets it.
#   ZIG                Zig binary to use. Defaults to "zig".
#   RELEASE_VERSION    Version in the disk image name, such as 0.2.0-rc.1.
#                      Defaults to CFBundleShortVersionString.
#
# Output: dist/UTCBar-<version>.dmg and its .sha256 file.

set -euo pipefail

readonly app_name="UTCBar"
readonly exe_name="utcbar"
readonly archs=(aarch64 x86_64)

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
readonly root
readonly dist="$root/dist"
readonly work="$dist/work"
readonly zig="${ZIG:-zig}"
readonly identity="${CODESIGN_IDENTITY:--}"
readonly require_notarization="${REQUIRE_NOTARIZATION:-0}"
case "$require_notarization" in
    0 | 1) ;;
    *)
        printf 'error: REQUIRE_NOTARIZATION must be 0 or 1, got %s\n' "$require_notarization" >&2
        exit 1
        ;;
esac

log() {
    printf '==> %s\n' "$*" >&2
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

require() {
    local tool
    for tool in "$@"; do
        command -v "$tool" >/dev/null || die "$tool not found in PATH"
    done
}

version() {
    /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$root/macos/Info.plist"
}

build_universal_app() {
    local app="$1"
    local arch
    local slices=()

    for arch in "${archs[@]}"; do
        log "building $arch"
        (cd -- "$root" && "$zig" build -Drelease "-Dtarget=$arch-macos" --prefix "$work/$arch")
        slices+=("$work/$arch/$app_name.app/Contents/MacOS/$exe_name")
    done

    log "merging slices into a universal binary"
    cp -R -- "$work/${archs[0]}/$app_name.app" "$app"
    lipo -create -output "$app/Contents/MacOS/$exe_name" "${slices[@]}"
    lipo -info "$app/Contents/MacOS/$exe_name" >&2
}

sign() {
    local target="$1"
    if [[ "$identity" == "-" ]]; then
        log "ad-hoc signing $(basename -- "$target")"
        codesign --force --sign - "$target"
    else
        log "signing $(basename -- "$target") as $identity"
        codesign --force --options runtime --timestamp --sign "$identity" "$target"
    fi
    codesign --verify --strict --verbose=2 "$target"
}

build_dmg() {
    local app="$1" dmg="$2"
    local staging="$work/dmg"

    log "creating $(basename -- "$dmg")"
    mkdir -p -- "$staging"
    cp -R -- "$app" "$staging/"
    ln -s /Applications "$staging/Applications"
    hdiutil create -quiet -volname "$app_name" -srcfolder "$staging" -fs HFS+ -format UDZO -ov "$dmg"
}

has_api_key() {
    [[ -n "${ASC_KEY_ID:-}" && -n "${ASC_ISSUER_ID:-}" && -n "${ASC_P8_PATH:-}" ]]
}

notarize() {
    local dmg="$1"
    local auth=()

    if [[ -n "${NOTARY_PROFILE:-}" ]]; then
        auth=(--keychain-profile "$NOTARY_PROFILE")
    elif has_api_key; then
        auth=(--key "$ASC_P8_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")
    else
        log "no notary credentials set, skipping notarization"
        return
    fi

    log "submitting for notarization (this can take a few minutes)"
    xcrun notarytool submit "$dmg" "${auth[@]}" --wait --timeout 30m
    log "stapling the ticket"
    xcrun stapler staple "$dmg"
    xcrun stapler validate "$dmg"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
}

main() {
    [[ "$(uname -s)" == "Darwin" ]] || die "packaging needs macOS (codesign, hdiutil)"
    require "$zig" lipo codesign hdiutil xcrun shasum
    if [[ "$require_notarization" == 1 ]]; then
        [[ "$identity" != "-" ]] || die "REQUIRE_NOTARIZATION needs a Developer ID in CODESIGN_IDENTITY"
        [[ -n "${NOTARY_PROFILE:-}" ]] || has_api_key ||
            die "REQUIRE_NOTARIZATION needs NOTARY_PROFILE or all of ASC_KEY_ID, ASC_ISSUER_ID and ASC_P8_PATH"
    fi

    local ver app dmg
    ver="${RELEASE_VERSION:-$(version)}"
    app="$work/$app_name.app"
    dmg="$dist/$app_name-$ver.dmg"

    rm -rf -- "$work" "$dmg" "$dmg.sha256"
    mkdir -p -- "$work"

    build_universal_app "$app"
    sign "$app"
    build_dmg "$app" "$dmg"

    if [[ "$identity" != "-" ]]; then
        sign "$dmg"
        notarize "$dmg"
    fi

    (cd -- "$dist" && shasum -a 256 "$(basename -- "$dmg")" >"$(basename -- "$dmg").sha256")
    rm -rf -- "$work"
    log "done: $dmg"
}

main "$@"
