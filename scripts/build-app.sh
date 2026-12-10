#!/bin/bash
#
# Builds "dist/QuotaHelm.app" with an ad-hoc signature, or with the
# installed Developer ID in AICOPILOT_SIGNING_IDENTITY when supplied.
#
# The script prefers `swift build -c release`. Some Command Line Tools
# installations (including this machine at the time of writing) ship a broken
# SwiftPM manifest library, so the script falls back to an equivalent direct
# `swiftc` release build of the same sources. Set AICOPILOT_BUILD_DIRECT=1 to
# force the direct path.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="QuotaHelm"
EXECUTABLE_NAME="AICopilot"
BUNDLE_ID="com.aicopilot.menubar"
VERSION="0.2.9"
BUILD_NUMBER="12"
DIST="$ROOT/dist"
STAGE="$DIST/.staging"
APP="$DIST/$APP_NAME.app"
DIRECT_DIR=""
LOG="$(mktemp -t aicopilot-build)"

cleanup() {
    [[ -n "$DIRECT_DIR" ]] && rm -rf "$DIRECT_DIR"
    rm -f "$LOG"
}
trap cleanup EXIT

note() {
    printf '%s\n' "$*" >&2
}

fail() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

command -v xcrun >/dev/null 2>&1 || fail "xcrun is required (Command Line Tools)."

# Recursive so subfolders under Sources/<Target>/ are picked up the same way
# SwiftPM picks them up. Fills SOURCES as an array so paths with spaces survive.
SOURCES=()
collect_sources() {
    SOURCES=()
    local file
    while IFS= read -r file; do
        SOURCES+=("$file")
    done < <(find "$1" -type f -name '*.swift' -print | LC_ALL=C sort)
}

build_direct() {
    local sdk arch target
    sdk="$(xcrun --show-sdk-path)"
    [[ -d "$sdk" ]] || fail "macOS SDK not found."
    arch="$(uname -m)"
    target="${arch}-apple-macos13.0"

    DIRECT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/aicopilot-direct.XXXXXX")" || fail "could not create a build directory."
    mkdir -p "$DIRECT_DIR"
    rm -f "$DIRECT_DIR"/*.a "$DIRECT_DIR"/*.swiftmodule "$DIRECT_DIR/$EXECUTABLE_NAME"

    note "Compiling QuotaCore (release)…"
    collect_sources "$ROOT/Sources/QuotaCore"
    xcrun swiftc -O -swift-version 5 -target "$target" -sdk "$sdk" \
        -module-cache-path "$DIRECT_DIR" \
        -module-name QuotaCore \
        -emit-module -emit-module-path "$DIRECT_DIR/QuotaCore.swiftmodule" \
        -emit-library -static -o "$DIRECT_DIR/libQuotaCore.a" \
        "${SOURCES[@]}"

    note "Compiling UsageCore (release)…"
    collect_sources "$ROOT/Sources/UsageCore"
    xcrun swiftc -O -swift-version 5 -target "$target" -sdk "$sdk" \
        -module-cache-path "$DIRECT_DIR" \
        -module-name UsageCore -I "$DIRECT_DIR" -lsqlite3 \
        -emit-module -emit-module-path "$DIRECT_DIR/UsageCore.swiftmodule" \
        -emit-library -static -o "$DIRECT_DIR/libUsageCore.a" \
        "${SOURCES[@]}"

    note "Compiling AICopilot (release)…"
    collect_sources "$ROOT/Sources/AICopilot"
    xcrun swiftc -O -swift-version 5 -target "$target" -sdk "$sdk" \
        -module-cache-path "$DIRECT_DIR" \
        -module-name AICopilot -I "$DIRECT_DIR" \
        -emit-executable -o "$DIRECT_DIR/$EXECUTABLE_NAME" \
        "${SOURCES[@]}" \
        "$DIRECT_DIR/libQuotaCore.a" "$DIRECT_DIR/libUsageCore.a" \
        -lsqlite3 -framework AppKit -framework SwiftUI -framework Security

    BINARY="$DIRECT_DIR/$EXECUTABLE_NAME"
    [[ -x "$BINARY" ]] || fail "Direct build did not produce an executable."
}

BINARY=""
if [[ "${AICOPILOT_BUILD_DIRECT:-0}" == "1" ]]; then
    note "AICOPILOT_BUILD_DIRECT=1: using direct swiftc release build."
    build_direct
else
    note "Building with SwiftPM…"
    if xcrun swift build -c release --product "$EXECUTABLE_NAME" >"$LOG" 2>&1; then
        BIN_DIR="$(xcrun swift build -c release --show-bin-path)"
        BINARY="$BIN_DIR/$EXECUTABLE_NAME"
        [[ -x "$BINARY" ]] || fail "SwiftPM build succeeded but $BINARY is missing."
    else
        if grep -Eq "Invalid manifest|libPackageDescription|PackageDescription" "$LOG"; then
            note "SwiftPM's manifest library is broken in this toolchain."
            note "Falling back to a direct swiftc release build."
            build_direct
        else
            cat "$LOG" >&2
            fail "swift build failed."
        fi
    fi
fi

note "Assembling $APP_NAME.app…"
rm -rf "$STAGE"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"
install -m 755 "$BINARY" "$STAGE/Contents/MacOS/$EXECUTABLE_NAME"
printf 'APPL????' > "$STAGE/Contents/PkgInfo"

# App icon: checked in as Resources/AppIcon.icns so a build never needs the
# network. If it is missing, regenerate it from the same Swift source the app
# draws its runtime fallback with.
ICON_SOURCE="$ROOT/Resources/AppIcon.icns"
if [[ ! -s "$ICON_SOURCE" ]]; then
    note "Resources/AppIcon.icns missing; regenerating from Sources/AICopilot/BrandIcon.swift…"
    if ! "$ROOT/scripts/make-appicon.sh" >&2; then
        note "warning: could not generate the app icon; the bundle will use the runtime-drawn icon."
    fi
fi
if [[ -s "$ICON_SOURCE" ]]; then
    install -m 644 "$ICON_SOURCE" "$STAGE/Contents/Resources/AppIcon.icns"
    note "Icon: AppIcon.icns"
else
    note "warning: building without an .icns; Finder will show the generic application icon."
fi

cat > "$STAGE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleExecutable</key>
    <string>$EXECUTABLE_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleSignature</key>
    <string>????</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_NUMBER</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.developer-tools</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>本机只读工具</string>
</dict>
</plist>
PLIST

plutil -lint "$STAGE/Contents/Info.plist" >/dev/null
/usr/bin/xattr -cr "$STAGE"
# The project may live under an iCloud/File Provider folder. That provider
# stamps FinderInfo onto bundle directories, which `codesign --verify --strict`
# rejects. Marking the build artifacts as ignored by the provider stops the
# re-stamping; the app keeps only provenance/ignore attributes.
/usr/bin/xattr -w "com.apple.fileprovider.ignore#P" "1" "$STAGE" 2>/dev/null || true
if [[ -n "${AICOPILOT_SIGNING_IDENTITY:-}" ]]; then
    /usr/bin/codesign --force --sign "$AICOPILOT_SIGNING_IDENTITY" \
        --identifier "$BUNDLE_ID" --options runtime --timestamp "$STAGE"
else
    /usr/bin/codesign --force --sign - --identifier "$BUNDLE_ID" --timestamp=none "$STAGE"
fi
/usr/bin/codesign --verify --strict --deep "$STAGE"

rm -rf "$APP"
mv "$STAGE" "$APP"
/usr/bin/xattr -w "com.apple.fileprovider.ignore#P" "1" "$APP" 2>/dev/null || true

plutil -lint "$APP/Contents/Info.plist" >/dev/null

verify_strict() {
    local target="$1"
    local attempt
    for attempt in 1 2 3; do
        /usr/bin/xattr -d com.apple.FinderInfo "$target" 2>/dev/null || true
        /usr/bin/xattr -d "com.apple.fileprovider.fpfs#P" "$target" 2>/dev/null || true
        if /usr/bin/codesign --verify --strict --deep --verbose=2 "$target" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    /usr/bin/codesign --verify --strict --deep --verbose=2 "$target" >&2
}

verify_strict "$APP"

note "Built: $APP"
note "Executable: $APP/Contents/MacOS/$EXECUTABLE_NAME"
