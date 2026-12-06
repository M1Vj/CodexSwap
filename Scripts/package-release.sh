#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: Scripts/package-release.sh [--dry-run]"
  echo "Packages dist/CodexSwap.app into a versioned ZIP and SHA-256 file."
}

DRY_RUN=0
case "${1:-}" in
  --help|-h) usage; exit 0 ;;
  --dry-run) DRY_RUN=1 ;;
  "") ;;
  *) usage >&2; exit 2 ;;
esac

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="$("$ROOT/Scripts/version.sh" "$ROOT/VERSION")"
EXPECTED_TAG="v$VERSION"

if [[ -n "${RELEASE_TAG:-}" && "$RELEASE_TAG" != "$EXPECTED_TAG" ]]; then
  echo "release tag $RELEASE_TAG does not match VERSION $EXPECTED_TAG" >&2
  exit 1
fi

ARCHIVE_NAME="CodexSwap-v$VERSION-macOS-universal.zip"
DIST="${DIST_DIR:-$ROOT/dist}"
ARCHIVE="$DIST/$ARCHIVE_NAME"
CHECKSUM="$ARCHIVE.sha256"

if [[ "$DRY_RUN" == "1" ]]; then
  printf '%s\n' "$ARCHIVE"
  exit 0
fi

APP="$DIST/CodexSwap.app"
[[ -d "$APP" ]] || { echo "missing app bundle: $APP" >&2; exit 1; }
RESOURCES="$APP/Contents/Resources"
python3 "$ROOT/Scripts/check-release-privacy.py" --release-resources "$RESOURCES"
[[ -r "$APP/Contents/Resources/UPSTREAM.lock" ]] || { echo "missing bundled gateway lock" >&2; exit 1; }
lipo "$APP/Contents/MacOS/codexswap-gateway" -verify_arch arm64
lipo "$APP/Contents/MacOS/codexswap-gateway" -verify_arch x86_64

[[ ! -d "$ARCHIVE" && ! -d "$CHECKSUM" ]] || { echo "release output must not be a directory" >&2; exit 1; }
STAGE="$(mktemp -d "$DIST/.codexswap-package.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
STAGED_ARCHIVE="$STAGE/$ARCHIVE_NAME"
STAGED_CHECKSUM="$STAGED_ARCHIVE.sha256"

# Finish both artifacts before changing either public name.
ditto -c -k --sequesterRsrc --keepParent "$APP" "$STAGED_ARCHIVE"
HASH="$(shasum -a 256 "$STAGED_ARCHIVE" | cut -d ' ' -f 1)"
printf '%s  %s\n' "$HASH" "$ARCHIVE_NAME" > "$STAGED_CHECKSUM"

# Each rename is atomic, not the pair. An interrupted promotion is detectable
# by verify-release.sh and must be regenerated before publishing a release.
mv -f "$STAGED_ARCHIVE" "$ARCHIVE"
mv -f "$STAGED_CHECKSUM" "$CHECKSUM"

echo "✓ archive: $ARCHIVE"
echo "✓ checksum: $CHECKSUM"
