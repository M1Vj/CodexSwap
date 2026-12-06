#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/codexswap-package-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
DIST_DIR="$TMP/dist with spaces"
export DIST_DIR
RESOURCES="$DIST_DIR/CodexSwap.app/Contents/Resources"
mkdir -p "$TMP/bin" "$RESOURCES"
printf '%s\n' fixture > "$RESOURCES/UPSTREAM.lock"

REAL_SHASUM="$(command -v shasum)"
REAL_MV="$(command -v mv)"
EXTRACTION_MARKER="$TMP/extracted"
export REAL_SHASUM REAL_MV EXTRACTION_MARKER
cat > "$TMP/bin/lipo" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$TMP/bin/ditto" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == -x ]]; then
  : > "$EXTRACTION_MARKER"
  exit 77
fi
for destination; do :; done
if [[ "$PACKAGE_TEST_FAILURE" == archive ]]; then
  printf partial > "$destination"
  exit 74
fi
printf 'new archive\n' > "$destination"
EOF
cat > "$TMP/bin/shasum" <<'EOF'
#!/usr/bin/env bash
[[ "$PACKAGE_TEST_FAILURE" != checksum ]] || exit 75
exec "$REAL_SHASUM" "$@"
EOF
cat > "$TMP/bin/mv" <<'EOF'
#!/usr/bin/env bash
for destination; do :; done
if [[ "$PACKAGE_TEST_FAILURE" == promotion && "$destination" == *.sha256 ]]; then
  exit 76
fi
exec "$REAL_MV" "$@"
EOF
chmod +x "$TMP/bin/"*
export PATH="$TMP/bin:$PATH"
export PACKAGE_TEST_FAILURE=none
archive="$(bash "$ROOT/Scripts/package-release.sh" --dry-run)"
checksum="$archive.sha256"
[[ ! -e "$archive" && ! -e "$checksum" ]]
status=0

staging_absent() {
  for stage in "$DIST_DIR"/.codexswap-package.*; do
    [[ ! -e "$stage" ]] || return 1
  done
}

for state in existing new; do
  for failure in archive checksum; do
    rm -f "$archive" "$checksum"
    if [[ "$state" == existing ]]; then
      printf 'prior archive\n' > "$archive"
      "$REAL_SHASUM" -a 256 "$archive" > "$checksum"
      cp "$archive" "$TMP/prior.zip"
      cp "$checksum" "$TMP/prior.sha256"
    fi
    if PACKAGE_TEST_FAILURE="$failure" bash "$ROOT/Scripts/package-release.sh" >"$TMP/log" 2>&1; then
      echo "expected $failure failure for $state output" >&2
      status=1
    fi
    if [[ "$state" == existing ]]; then
      if ! cmp -s "$TMP/prior.zip" "$archive" || ! cmp -s "$TMP/prior.sha256" "$checksum"; then
        echo "$failure changed existing release files" >&2
        status=1
      fi
    elif [[ -e "$archive" || -e "$checksum" ]]; then
      echo "$failure published an incomplete new release" >&2
      status=1
    fi
    if ! staging_absent; then
      echo "$failure left a staging directory" >&2
      status=1
    fi
  done
done

for state in existing new; do
  rm -f "$archive" "$checksum"
  if [[ "$state" == existing ]]; then
    printf 'prior archive\n' > "$archive"
    "$REAL_SHASUM" -a 256 "$archive" > "$checksum"
    expected='release checksum mismatch'
  else
    expected='checksum file not found'
  fi
  if PACKAGE_TEST_FAILURE=promotion bash "$ROOT/Scripts/package-release.sh" >"$TMP/log" 2>&1; then
    echo "expected checksum promotion to fail for $state output" >&2
    status=1
  fi
  [[ "$(cat "$archive")" == 'new archive' ]]
  rm -f "$EXTRACTION_MARKER"
  if bash "$ROOT/Scripts/verify-release.sh" "$archive" >"$TMP/verify.log" 2>&1 ||
     ! grep -Fq "$expected" "$TMP/verify.log" || [[ -e "$EXTRACTION_MARKER" ]]; then
    echo "verifier did not report the incomplete pair for $state output" >&2
    status=1
  fi
  if ! staging_absent; then
    echo "failed promotion left a staging directory" >&2
    status=1
  fi

  bash "$ROOT/Scripts/package-release.sh" >/dev/null
  (cd "$DIST_DIR" && "$REAL_SHASUM" -a 256 -c "$(basename "$checksum")" >/dev/null)
  if ! staging_absent; then
    echo "clean retry left a staging directory" >&2
    status=1
  fi
done
exit "$status"
