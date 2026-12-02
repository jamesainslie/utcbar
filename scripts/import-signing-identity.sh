#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# CI only: import a Developer ID Application certificate into a throwaway
# keychain so codesign can use it without prompting.
#
# Environment:
#   P12_BASE64    base64 of the .p12 holding the certificate and private key
#   P12_PASSWORD  password of the .p12
#   RUNNER_TEMP   directory for the keychain (set by GitHub Actions)
#   GITHUB_ENV    file that receives CODESIGN_IDENTITY (set by GitHub Actions)
#
# Usage: scripts/import-signing-identity.sh            import
#        scripts/import-signing-identity.sh --cleanup  delete the keychain

set -euo pipefail

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

readonly keychain="${RUNNER_TEMP:?RUNNER_TEMP must be set}/signing.keychain-db"
readonly p12="$RUNNER_TEMP/signing.p12"

cleanup() {
    rm -f -- "$p12"
    if [[ -f "$keychain" ]]; then
        security delete-keychain "$keychain"
    fi
}

import() {
    : "${P12_BASE64:?P12_BASE64 must be set}"
    : "${P12_PASSWORD:?P12_PASSWORD must be set}"
    : "${GITHUB_ENV:?GITHUB_ENV must be set}"

    local keychain_password identity
    local existing=()

    # The decoded certificate holds the private key: keep it owner-only and
    # delete it even if a step below fails.
    trap 'rm -f -- "$p12"' EXIT
    keychain_password="$(uuidgen)"
    rm -f -- "$p12" # a leftover file would keep its old mode
    (umask 077 && printf '%s' "$P12_BASE64" | base64 --decode >"$p12")

    security create-keychain -p "$keychain_password" "$keychain"
    security set-keychain-settings -lut 3600 "$keychain"
    security unlock-keychain -p "$keychain_password" "$keychain"
    security import "$p12" -k "$keychain" -P "$P12_PASSWORD" -f pkcs12 -T /usr/bin/codesign
    rm -f -- "$p12"
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$keychain" >/dev/null

    # Put the new keychain first in the search list, keeping the others.
    while IFS= read -r line; do
        line="${line#"${line%%[![:space:]]*}"}"
        existing+=("${line//\"/}")
    done < <(security list-keychains -d user)
    security list-keychains -d user -s "$keychain" "${existing[@]}"

    identity="$(security find-identity -v -p codesigning "$keychain" |
        awk '/Developer ID Application/ { print $2; exit }')"
    [[ -n "$identity" ]] || die "no Developer ID Application identity in the imported certificate"

    printf 'CODESIGN_IDENTITY=%s\n' "$identity" >>"$GITHUB_ENV"
    printf 'imported signing identity %s\n' "$identity" >&2
}

case "${1:-}" in
    "") import ;;
    --cleanup) cleanup ;;
    *) die "usage: $0 [--cleanup]" ;;
esac
