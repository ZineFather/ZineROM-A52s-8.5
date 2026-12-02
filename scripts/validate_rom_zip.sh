#!/usr/bin/env bash
# Copyright (c) 2026 ZineFather
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Validate the single public ZineROM A52s flashable ZIP. This intentionally checks
# the deliverable, not the internal target-files archive.

set -euo pipefail

ZIP="${1:-}"
if [ -z "$ZIP" ]; then
    echo "Usage: validate_rom_zip.sh <ZineROM_5.0.0_A52s_S26U.zip>" >&2
    exit 1
fi
if [ ! -f "$ZIP" ]; then
    echo "ZIP not found: $ZIP" >&2
    exit 1
fi

EXPECTED_NAME="ZineROM_5.0.0_A52s_S26U.zip"
if [ "$(basename "$ZIP")" != "$EXPECTED_NAME" ]; then
    echo "Expected ZIP name $EXPECTED_NAME, got $(basename "$ZIP")" >&2
    exit 1
fi

size="$(stat -c '%s' "$ZIP")"
if [ "$size" -lt 104857600 ]; then
    echo "ZIP is unexpectedly small: $size bytes" >&2
    exit 1
fi

echo "Testing ZIP integrity..."
unzip -t "$ZIP" >/dev/null

entries="$(mktemp)"
trap 'rm -f "$entries"' EXIT
unzip -Z1 "$ZIP" > "$entries"

for required in \
    "META-INF/com/google/android/update-binary" \
    "META-INF/com/google/android/updater-script" \
    "META-INF/com/android/metadata" \
    "build_info.txt"; do
    if ! grep -Fqx "$required" "$entries"; then
        echo "Missing required ZIP entry: $required" >&2
        exit 1
    fi
done

if ! grep -Eq '\.new\.dat\.br$' "$entries"; then
    echo "Missing compressed block image (.new.dat.br)" >&2
    exit 1
fi
if ! grep -Eq '\.transfer\.list$' "$entries"; then
    echo "Missing block transfer list (.transfer.list)" >&2
    exit 1
fi

build_info="$(unzip -p "$ZIP" build_info.txt)"
grep -Fqx "device=a52sxq" <<< "$build_info" || {
    echo "build_info.txt does not identify a52sxq" >&2
    exit 1
}
grep -Eq '^version=5\.0\.0-' <<< "$build_info" || {
    echo "build_info.txt does not identify version 5.0.0" >&2
    exit 1
}

sha256="$(sha256sum "$ZIP" | cut -d ' ' -f 1)"
printf '%s  %s\n' "$sha256" "$(basename "$ZIP")" > "$ZIP.sha256"
printf 'ZIP=%s\nSIZE=%s\nSHA256=%s\n' "$(basename "$ZIP")" "$size" "$sha256"
