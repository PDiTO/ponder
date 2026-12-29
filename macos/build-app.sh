#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/macos/build"
APP_BUNDLE="$BUILD_DIR/Ponder.app"
CONTENTS="$APP_BUNDLE/Contents"

echo "==> Building ponder-local (macOS Core ML helper)..."
(cd "$ROOT_DIR" && cargo build --release -p ponder-local)

echo "==> Building PonderApp (Swift menu bar app)..."
(cd "$ROOT_DIR/macos/PonderApp" && swift build -c release)

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Helpers" "$CONTENTS/Resources"

TARGET_DIR="${CARGO_TARGET_DIR:-$ROOT_DIR/target}"
cp "$ROOT_DIR/macos/PonderApp/.build/release/PonderApp" "$CONTENTS/MacOS/PonderApp"
cp "$TARGET_DIR/release/ponder-local" "$CONTENTS/Helpers/ponder-local"
chmod +x "$CONTENTS/MacOS/PonderApp" "$CONTENTS/Helpers/ponder-local"

ICON_SRC="$ROOT_DIR/macos/assets/AppIcon-1024.png"
if [ -f "$ICON_SRC" ] && command -v iconutil >/dev/null 2>&1; then
    echo "==> Generating AppIcon.icns..."
    ICONSET="$BUILD_DIR/AppIcon.iconset"
    rm -rf "$ICONSET"
    mkdir -p "$ICONSET"
    sips -z 16 16     "$ICON_SRC" --out "$ICONSET/icon_16x16.png" >/dev/null
    sips -z 32 32     "$ICON_SRC" --out "$ICONSET/icon_16x16@2x.png" >/dev/null
    sips -z 32 32     "$ICON_SRC" --out "$ICONSET/icon_32x32.png" >/dev/null
    sips -z 64 64     "$ICON_SRC" --out "$ICONSET/icon_32x32@2x.png" >/dev/null
    sips -z 128 128   "$ICON_SRC" --out "$ICONSET/icon_128x128.png" >/dev/null
    sips -z 256 256   "$ICON_SRC" --out "$ICONSET/icon_128x128@2x.png" >/dev/null
    sips -z 256 256   "$ICON_SRC" --out "$ICONSET/icon_256x256.png" >/dev/null
    sips -z 512 512   "$ICON_SRC" --out "$ICONSET/icon_256x256@2x.png" >/dev/null
    sips -z 512 512   "$ICON_SRC" --out "$ICONSET/icon_512x512.png" >/dev/null
    cp "$ICON_SRC"                      "$ICONSET/icon_512x512@2x.png"
    iconutil -c icns "$ICONSET" -o "$CONTENTS/Resources/AppIcon.icns"
    rm -rf "$ICONSET"
fi

cat > "$CONTENTS/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>PonderApp</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>dev.pdito.ponder</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Ponder</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.3.4</string>
    <key>CFBundleVersion</key>
    <string>10</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Ponder needs microphone access to capture your speech while dictating.</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key>
        <true/>
    </dict>
</dict>
</plist>
EOF

ENTITLEMENTS="$ROOT_DIR/macos/Ponder.entitlements"
SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
    # Prefer Developer ID Application (public releases + notarization), then Apple Development (local dev).
    SIGN_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | grep "Developer ID Application:" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)
    if [ -z "$SIGN_IDENTITY" ] && [ "${REQUIRE_DEVELOPER_ID:-0}" != "1" ]; then
        SIGN_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | grep "Apple Development:" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)
    fi
fi

if [ "${REQUIRE_DEVELOPER_ID:-0}" = "1" ] && [[ "$SIGN_IDENTITY" != "Developer ID Application:"* ]]; then
    echo "ERROR: No 'Developer ID Application' certificate found in the keychain." >&2
    echo "Create one in Xcode -> Settings -> Accounts -> Manage Certificates -> + -> Developer ID Application." >&2
    exit 1
fi

sign_bundle() {
    local identity="$1"
    if [[ "$identity" == "Developer ID Application:"* ]]; then
        # Hardened Runtime + secure timestamp required for Apple notarization (sign inside-out).
        codesign --force --options runtime --timestamp --sign "$identity" "$CONTENTS/Helpers/ponder-local"
        codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS" --sign "$identity" "$APP_BUNDLE"
    else
        codesign --force --sign "$identity" "$CONTENTS/Helpers/ponder-local"
        codesign --force --sign "$identity" "$APP_BUNDLE"
    fi
}

if [ -n "$SIGN_IDENTITY" ]; then
    echo "==> Trying codesign with: $SIGN_IDENTITY"
    if sign_bundle "$SIGN_IDENTITY" 2>/dev/null; then
        echo "==> Signed with $SIGN_IDENTITY"
    elif [ "${REQUIRE_DEVELOPER_ID:-0}" = "1" ]; then
        echo "ERROR: Failed to sign with '$SIGN_IDENTITY' (is your login keychain unlocked?)." >&2
        exit 1
    else
        echo "==> Keychain locked (e.g. over SSH), falling back to ad-hoc signature"
        codesign --force --sign - "$CONTENTS/Helpers/ponder-local"
        codesign --force --sign - "$APP_BUNDLE"
    fi
else
    echo "==> Ad-hoc signing Ponder.app (install a Developer ID or Apple Development cert to preserve Accessibility across rebuilds)"
    codesign --force --sign - "$CONTENTS/Helpers/ponder-local"
    codesign --force --sign - "$APP_BUNDLE"
fi

echo "==> Built: $APP_BUNDLE ($(du -sh "$APP_BUNDLE" | awk '{print $1}'))"
echo "To install: cp -R \"$APP_BUNDLE\" /Applications/Ponder.app && open /Applications/Ponder.app"
