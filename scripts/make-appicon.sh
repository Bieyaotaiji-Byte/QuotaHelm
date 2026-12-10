#!/bin/bash
#
# Regenerates Resources/AppIcon.icns from Sources/AICopilot/BrandIcon.swift.
#
# The icon is drawn locally with AppKit — no download, no asset pipeline, no
# network dependency. `BrandIcon.swift` is also compiled into the app, so the
# bundle icon and the runtime fallback can never drift apart.
#
# Usage:
#   ./scripts/make-appicon.sh              # write Resources/AppIcon.icns
#   ./scripts/make-appicon.sh /tmp/x.icns  # write somewhere else
#
# Requires only Command Line Tools (swiftc + iconutil).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:-$ROOT/Resources/AppIcon.icns}"
SWIFT_SOURCE="$ROOT/Sources/AICopilot/BrandIcon.swift"
DRIVER="$ROOT/scripts/make-appicon-main.swift"

note() {
    printf '%s\n' "$*" >&2
}

fail() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

[[ -f "$SWIFT_SOURCE" ]] || fail "missing $SWIFT_SOURCE"
[[ -f "$DRIVER" ]] || fail "missing $DRIVER"
command -v xcrun >/dev/null 2>&1 || fail "xcrun is required (Command Line Tools)."
command -v iconutil >/dev/null 2>&1 || fail "iconutil is required (macOS)."

SDK="$(xcrun --show-sdk-path)"
[[ -d "$SDK" ]] || fail "macOS SDK not found."

TMP="$(mktemp -d "${TMPDIR:-/tmp}/aicopilot-icon.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# swiftc only treats top-level code as the program entry when the file is
# literally named main.swift.
cp "$SWIFT_SOURCE" "$TMP/BrandIcon.swift"
cp "$DRIVER" "$TMP/main.swift"

TARGET="$(uname -m)-apple-macos13.0"
mkdir -p "$TMP/module-cache"
note "Compiling icon generator…"
xcrun swiftc -O -swift-version 5 -target "$TARGET" -sdk "$SDK" \
    -module-cache-path "$TMP/module-cache" \
    "$TMP/BrandIcon.swift" "$TMP/main.swift" \
    -o "$TMP/iconmaker" -framework AppKit

note "Rendering iconset…"
"$TMP/iconmaker" "$TMP/AppIcon.iconset" >/dev/null

mkdir -p "$(dirname "$OUT")"
iconutil -c icns "$TMP/AppIcon.iconset" -o "$OUT"
[[ -s "$OUT" ]] || fail "iconutil produced no output at $OUT"

note "Wrote: $OUT"
