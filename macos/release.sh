#!/usr/bin/env bash
set -euo pipefail

# Build, Developer ID sign (Hardened Runtime), Apple-notarize, staple, and zip Ponder.app.
# Requires:
#   1. A "Developer ID Application" certificate in the unlocked login keychain.
#   2. A notarytool keychain profile (default: "ponder-notary"):
#      xcrun notarytool store-credentials "ponder-notary" \
#        --apple-id "<email>" --team-id "<TEAM_ID>" --password "<app-specific-password>"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/macos/build"
APP_BUNDLE="$BUILD_DIR/Ponder.app"
NOTARY_PROFILE="${NOTARY_PROFILE:-ponder-notary}"

VERSION=$(grep -m1 '^version = "' "$ROOT_DIR/Cargo.toml" | sed -E 's/version = "([^"]+)"/\1/')
if [ -z "$VERSION" ]; then
    echo "ERROR: Could not read workspace version from Cargo.toml" >&2
    exit 1
fi

ZIP_PATH="$BUILD_DIR/Ponder-v${VERSION}-macos-arm64.zip"
SUBMIT_ZIP="$BUILD_DIR/.notary-submit-v${VERSION}.zip"
trap 'rm -f "$SUBMIT_ZIP"' EXIT

echo "==> Building signed Ponder.app v${VERSION} (Developer ID + Hardened Runtime)..."
REQUIRE_DEVELOPER_ID=1 "$ROOT_DIR/macos/build-app.sh"

echo "==> Verifying code signature..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

echo "==> Packaging zip for Apple notarization..."
rm -f "$SUBMIT_ZIP" "$ZIP_PATH"
ditto -c -k --keepParent "$APP_BUNDLE" "$SUBMIT_ZIP"

echo "==> Submitting to Apple notarytool..."
if [ -n "${APPLE_ID:-}" ] && [ -n "${APPLE_TEAM_ID:-}" ] && [ -n "${APPLE_APP_SPECIFIC_PASSWORD:-}" ]; then
    xcrun notarytool submit "$SUBMIT_ZIP" \
        --apple-id "$APPLE_ID" \
        --team-id "$APPLE_TEAM_ID" \
        --password "$APPLE_APP_SPECIFIC_PASSWORD" \
        --wait
else
    xcrun notarytool submit "$SUBMIT_ZIP" \
        --keychain-profile "$NOTARY_PROFILE" \
        --wait
fi

echo "==> Stapling notarization ticket to Ponder.app..."
xcrun stapler staple "$APP_BUNDLE"
xcrun stapler validate "$APP_BUNDLE"

echo "==> Verifying Gatekeeper acceptance..."
spctl --assess --type execute --verbose=4 "$APP_BUNDLE"

echo "==> Creating final stapled release archive: $ZIP_PATH"
ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"

echo ""
echo "==> Release archive ready: $ZIP_PATH ($(du -sh "$ZIP_PATH" | awk '{print $1}'))"
echo "To upload to GitHub Releases:"
echo "  gh release upload v${VERSION} \"$ZIP_PATH\" --clobber"
