#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail
cd "$(dirname "$0")/.."

# The release includes Qlot's own dependencies and Quicklisp client.
qlot_version=1.8.4
qlot_sha256=1b97df7d7ac3b32f6350d0519a048792f2c4da497d43e6346bbe47e488b50ff4
tool_parent="$PWD/artifacts/.tools"
tool_root="$tool_parent/qlot-$qlot_version"
archive="$tool_parent/qlot-$qlot_version.tar.gz"
export XDG_CACHE_HOME="${CETO_TOOL_CACHE:-$PWD/artifacts/.tool-cache}"
action=${1:-install}
if [[ $# -gt 0 ]]; then shift; fi

if [[ ! -x "$tool_root/bin/qlot" ]]; then
    case "$action" in
        install|update) ;;
        *) echo "Qlot is not installed; run ./scripts/deps.sh install" >&2; exit 1 ;;
    esac
    mkdir -p "$tool_parent"
    if [[ ! -f "$archive" ]]; then
        curl --fail --location --proto '=https' --retry 2 \
            "https://github.com/fukamachi/qlot/releases/download/$qlot_version/qlot-$qlot_version.tar.gz" \
            --output "$archive"
    fi
    printf '%s  %s\n' "$qlot_sha256" "$archive" | sha256sum --check --status
    extraction=$(mktemp -d "$tool_parent/extract-XXXXXX")
    tar -xzf "$archive" -C "$extraction"
    mv "$extraction/qlot" "$tool_root"
    rmdir "$extraction"
fi

case "$action" in
    install|update)
        "$tool_root/bin/qlot" "$action" --no-cache "$@"
        python3 scripts/patch-deps.py
        ./scripts/native-build.sh
        ;;
    *) exec "$tool_root/bin/qlot" "$action" "$@" ;;
esac
