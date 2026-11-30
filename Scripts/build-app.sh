#!/usr/bin/env bash
# Builds and signs the CodexSwap menu-bar application bundle in ./dist.
set -euo pipefail

if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
  echo "Usage: Scripts/build-app.sh"
  echo "Builds and signs CodexSwap.app in DIST_DIR or ./dist."
  exit 0
fi
[[ $# -eq 0 ]] || { echo "Usage: Scripts/build-app.sh" >&2; exit 2; }

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP_NAME="CodexSwap"
BUNDLE_ID="com.codexswap.app"
VERSION="$(Scripts/version.sh VERSION)"
BUILD_NUMBER="${BUILD_NUMBER:-${GITHUB_RUN_NUMBER:-1}}"
CODE_SIGN_IDENTITY="${CODE_SIGN_IDENTITY:--}"
DIST="${DIST_DIR:-dist}"
APP="$DIST/$APP_NAME.app"
CONTENTS="$APP/Contents"

[[ "$BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]] || {
  echo "BUILD_NUMBER must be a positive integer: $BUILD_NUMBER" >&2
  exit 1
}

if [[ -z "${BUILD_PRODUCTS_DIR:-}" ]]; then
  echo "› building release binaries…"
  swift build -c release --product CodexSwapApp
  swift build -c release --product swapd
  swift build -c release --product codexswap-alpha-mcp
  BUILD_PRODUCTS_DIR="$ROOT/.build/release"
  "$ROOT/Scripts/build-gateway.sh" "$BUILD_PRODUCTS_DIR/codexswap-gateway"
fi

for product in CodexSwapApp swapd codexswap-alpha-mcp codexswap-gateway; do
  [[ -x "$BUILD_PRODUCTS_DIR/$product" ]] || {
    echo "missing release product: $BUILD_PRODUCTS_DIR/$product" >&2
    exit 1
  }
done

echo "› assembling $APP_NAME $VERSION ($BUILD_NUMBER)…"
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
cp "$BUILD_PRODUCTS_DIR/CodexSwapApp" "$CONTENTS/MacOS/$APP_NAME"
HELPERS=(swapd codexswap-alpha-mcp codexswap-gateway)
for product in "${HELPERS[@]}"; do
  install -m 755 "$BUILD_PRODUCTS_DIR/$product" "$CONTENTS/MacOS/$product"
done
chmod 755 "$CONTENTS/MacOS/$APP_NAME"
cp "$ROOT/Gateway/UPSTREAM.lock" "$CONTENTS/Resources/UPSTREAM.lock"
UPSTREAM_SOURCE="$(cd "$ROOT/Gateway" && "${GO:-go}" list -mod=readonly -m -f '{{.Dir}}' github.com/router-for-me/CLIProxyAPI/v8)"
[[ -n "$UPSTREAM_SOURCE" ]] || { echo "missing gateway upstream sources for license notice" >&2; exit 1; }
cp "$UPSTREAM_SOURCE/LICENSE" "$CONTENTS/Resources/CLIProxyAPI-LICENSE"

if [[ "${CODEXSWAP_BUNDLE_OPENCODE_PROXY:-0}" == 1 ]]; then
  if [[ ! -e "$ROOT/Vendor/opencode-proxy.local.lock" && ! -L "$ROOT/Vendor/opencode-proxy.local.lock" ]]; then
    echo "› local OpenCode proxy bundle unavailable; continuing without it"
  else
    CONFIG="$ROOT/Vendor/opencode-proxy.local.json"
    [[ -f "$CONFIG" && ! -L "$CONFIG" ]] || { echo "missing local proxy configuration" >&2; exit 1; }
    python3 -m json.tool "$CONFIG" >/dev/null
    "$ROOT/Scripts/sync-opencode-proxy.sh" --check
    cp -Rp "$ROOT/Vendor/opencode-proxy" "$CONTENTS/Resources/opencode-proxy"
    "$ROOT/Scripts/sync-opencode-proxy.sh" --check "$CONTENTS/Resources/opencode-proxy"
    cp "$CONFIG" "$CONTENTS/Resources/opencode-proxy.json"
  fi
fi

[[ -f "$ROOT/Assets/AppIcon.icns" ]] || {
  echo "missing app icon: $ROOT/Assets/AppIcon.icns" >&2
  exit 1
}
cp "$ROOT/Assets/AppIcon.icns" "$CONTENTS/Resources/AppIcon.icns"

PLIST="$CONTENTS/Info.plist"
plutil -create xml1 "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleName string $APP_NAME" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string $APP_NAME" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $BUNDLE_ID" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string $APP_NAME" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundlePackageType string APPL" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleInfoDictionaryVersion string 6.0" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $VERSION" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $BUILD_NUMBER" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :LSMinimumSystemVersion string 14.0" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :LSApplicationCategoryType string public.app-category.developer-tools" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :LSUIElement bool true" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :NSHighResolutionCapable bool true" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :NSSupportsAutomaticTermination bool false" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :NSSupportsSuddenTermination bool false" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :NSHumanReadableCopyright string Copyright © 2026 VJ Mabansag" "$PLIST"
plutil -lint "$PLIST" >/dev/null

SIGN_ARGS=(--force --sign "$CODE_SIGN_IDENTITY")
if [[ "$CODE_SIGN_IDENTITY" == "-" ]]; then
  SIGN_ARGS+=(--timestamp=none)
  echo "› ad-hoc signing local build…"
else
  [[ -f "$ROOT/CodexSwap.entitlements" ]] || {
    echo "CodexSwap.entitlements is required for Developer ID signing" >&2
    exit 1
  }
  SIGN_ARGS+=(--options runtime --timestamp --entitlements "$ROOT/CodexSwap.entitlements")
  echo "› Developer ID signing with hardened runtime…"
fi

for binary in "${HELPERS[@]}"; do
  codesign "${SIGN_ARGS[@]}" "$CONTENTS/MacOS/$binary"
done
codesign "${SIGN_ARGS[@]}" "$CONTENTS/MacOS/$APP_NAME"
codesign "${SIGN_ARGS[@]}" --identifier "$BUNDLE_ID" "$APP"
for binary in "$APP_NAME" "${HELPERS[@]}"; do
  codesign --verify --strict "$CONTENTS/MacOS/$binary"
done
codesign --verify --deep --strict "$APP"

echo "✓ built $APP"
echo "  version: $VERSION ($BUILD_NUMBER)"
echo "  identity: $CODE_SIGN_IDENTITY"
echo "Install: ditto \"$APP\" /Applications/$APP_NAME.app && open /Applications/$APP_NAME.app"
