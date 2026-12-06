#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/codexswap-release-tools.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

fail() {
  echo "release-tools test failed: $*" >&2
  exit 1
}

expect_failure() {
  if "$@" >/dev/null 2>&1; then
    fail "expected failure: $*"
  fi
}

cd "$ROOT"

version="$(bash Scripts/version.sh VERSION)"

bash Scripts/test-version.sh
bash Scripts/test-render-cask.sh
bash Scripts/test-package-release.sh
python3 Scripts/check-release-privacy.py
bash Scripts/test-opencode-proxy-blob-allowlist.sh

bundle=0
if [[ ! -e Vendor/opencode-proxy.local.lock ]]; then bundle=1; fi
CODEXSWAP_BUNDLE_OPENCODE_PROXY="$bundle" DIST_DIR="$TMP/dist" BUILD_NUMBER=42 Scripts/build-app.sh >/dev/null || {
  echo "build-app.sh failed; retrying with full output:" >&2
  CODEXSWAP_BUNDLE_OPENCODE_PROXY="$bundle" DIST_DIR="$TMP/dist" BUILD_NUMBER=42 Scripts/build-app.sh
}
plist="$TMP/dist/CodexSwap.app/Contents/Info.plist"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")" == "$version" ]] || fail "bundle short version does not match VERSION"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")" == "42" ]] || fail "bundle build number does not match BUILD_NUMBER"

for binary in CodexSwap swapd codexswap-alpha-mcp codexswap-gateway; do
  [[ -x "$TMP/dist/CodexSwap.app/Contents/MacOS/$binary" ]] \
    || fail "bundle is missing executable product: $binary"
done
cmp Gateway/UPSTREAM.lock "$TMP/dist/CodexSwap.app/Contents/Resources/UPSTREAM.lock" \
  || fail "bundle has incorrect gateway upstream lock"
[[ ! -e "$TMP/dist/CodexSwap.app/Contents/Resources/opencode-proxy" &&
   ! -e "$TMP/dist/CodexSwap.app/Contents/Resources/opencode-proxy.json" ]] \
  || fail "build without local configuration included the proxy"

blocked="$TMP/blocked/CodexSwap.app/Contents/Resources"
mkdir -p "$blocked/opencode-proxy"
gate_message="Public releases cannot contain the local OpenCode proxy bundle"
if package_log="$(DIST_DIR="$TMP/blocked" bash Scripts/package-release.sh 2>&1)"; then
  fail "packaged an app with local proxy resources"
fi
[[ "$package_log" == "$gate_message" ]] || fail "app did not reach the local proxy release gate"
ditto -c -k --keepParent "$TMP/blocked/CodexSwap.app" "$TMP/blocked.zip"
shasum -a 256 "$TMP/blocked.zip" > "$TMP/blocked.zip.sha256"
if verify_log="$(bash Scripts/verify-release.sh "$TMP/blocked.zip" 2>&1)"; then
  fail "verified an archive with local proxy resources"
fi
[[ "$verify_log" == "$gate_message" ]] || fail "archive did not reach the local proxy release gate"

bash Scripts/verify-release.sh --mcp-smoke \
  "$TMP/dist/CodexSwap.app/Contents/MacOS/codexswap-alpha-mcp" >/dev/null \
  || fail "packaged Alpha MCP protocol smoke failed"

for script in build-app.sh build-universal.sh package-release.sh notarize-release.sh verify-release.sh render-cask.sh verify-cask.sh; do
  bash "Scripts/$script" --help >/dev/null || fail "$script --help failed"
done

for arch in arm64 x86_64; do
  grep -Fxq "  lipo \"\$PRODUCTS/\$product\" -verify_arch $arch" Scripts/build-universal.sh \
    || fail "build-universal.sh must verify the $arch slice"
  grep -Fxq "lipo \"\$APP/Contents/MacOS/codexswap-gateway\" -verify_arch $arch" Scripts/package-release.sh \
    || fail "package-release.sh must verify the $arch gateway slice"
  grep -Fxq "  lipo \"\$binary\" -verify_arch $arch" Scripts/verify-release.sh \
    || fail "verify-release.sh must verify the $arch slice"
done
for product in CodexSwapApp swapd codexswap-alpha-mcp codexswap-gateway; do
  grep -Fq "$product" Scripts/build-universal.sh \
    || fail "build-universal.sh must include product: $product"
done
for binary in CodexSwap swapd codexswap-alpha-mcp codexswap-gateway; do
  grep -Fq "$binary" Scripts/verify-release.sh \
    || fail "verify-release.sh must include executable: $binary"
done
grep -Fq 'run_alpha_mcp_smoke "$APP/Contents/MacOS/codexswap-alpha-mcp"' Scripts/verify-release.sh \
  || fail "verify-release.sh must smoke the packaged Alpha MCP helper"
grep -Fq 'alarm $seconds' Scripts/verify-release.sh \
  || fail "verify-release.sh Alpha MCP smoke must have a bounded timeout"

archive_name="CodexSwap-v${version}-macOS-universal.zip"
archive_path="$(RELEASE_TAG="v$version" DIST_DIR="$TMP/dist" bash Scripts/package-release.sh --dry-run)"
[[ "$archive_path" == "$TMP/dist/$archive_name" ]] || fail "archive name does not match VERSION"

# Use a guaranteed different tag even when VERSION is 9.9.9.
wrong_tag=v9.9.9
if [[ "$wrong_tag" == "v$version" ]]; then wrong_tag=v0.0.0; fi
expect_failure env RELEASE_TAG="$wrong_tag" bash Scripts/package-release.sh --dry-run
expect_failure env -u APPLE_API_KEY_ID -u APPLE_API_ISSUER_ID -u APPLE_API_KEY_PATH bash Scripts/notarize-release.sh "$TMP/missing.zip"

printf '%064d  %s\n' 0 "$archive_name" > "$TMP/release.sha256"
bash Scripts/render-cask.sh --checksum "$TMP/release.sha256" --output "$TMP/codexswap.rb"
bash Scripts/verify-cask.sh "$TMP/codexswap.rb"
grep -Fxq "  version \"$version\"" "$TMP/codexswap.rb" || fail "rendered cask version is wrong"
grep -Fq 'sha256 "0000000000000000000000000000000000000000000000000000000000000000"' "$TMP/codexswap.rb" || fail "rendered cask checksum is wrong"
grep -Fq 'app "CodexSwap.app"' "$TMP/codexswap.rb" || fail "rendered cask does not install the app"
grep -Fq 'macos: :sonoma' "$TMP/codexswap.rb" || fail "rendered cask has the wrong macOS requirement"
grep -Fq 'Library/Application Support/CodexSwap' "$TMP/codexswap.rb" || fail "rendered cask is missing safe app-data cleanup"
printf 'not-a-checksum\n' > "$TMP/bad.sha256"
expect_failure bash Scripts/render-cask.sh --checksum "$TMP/bad.sha256" --output "$TMP/bad.rb"

echo "release-tools tests passed"
