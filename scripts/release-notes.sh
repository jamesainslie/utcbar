#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Print the CHANGELOG.md section for a version, without its heading, for use
# as GitHub release notes.
#
# Usage: scripts/release-notes.sh 0.1.0

set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
readonly root

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

main() {
    [[ $# -eq 1 ]] || die "usage: $0 <version>"
    local version="$1"
    local notes

    # Lines after "## [version]" up to the next "## " heading or link
    # reference, without leading blank lines. Command substitution drops the
    # trailing ones.
    notes="$(awk -v heading="## [$version]" '
        index($0, heading) == 1 { found = 1; next }
        found && (/^## / || /^\[[^]]+\]: /) { exit }
        found { print }
    ' "$root/CHANGELOG.md" | sed -e '/./,$!d')"

    [[ -n "$notes" ]] || die "CHANGELOG.md has no notes for $version"
    printf '%s\n' "$notes"
}

main "$@"
