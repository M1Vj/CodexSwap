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
export REAL_SHASUM
cat > "$TMP/bin/lipo" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$TMP/bin/ditto" <<'EOF'
#!/usr/bin/env bash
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

printf 'prior archive\n' > "$archive"
"$REAL_SHASUM" -a 256 "$archive" > "$checksum"
bash "$ROOT/Scripts/package-release.sh" >/dev/null
[[ "$(cat "$archive")" == 'new archive' ]]
(cd "$DIST_DIR" && "$REAL_SHASUM" -a 256 -c "$(basename "$checksum")" >/dev/null)
if ! staging_absent; then
  echo 'successful packaging left a staging directory' >&2
  status=1
fi
exit "$status"
