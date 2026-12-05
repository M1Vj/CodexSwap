#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/codexswap-render-cask.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/Scripts" "$TMP/Casks" "$TMP/fake"
cp "$ROOT/Scripts/render-cask.sh" "$ROOT/Scripts/version.sh" "$TMP/Scripts/"
sha=0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF
printf '1.2.3\n' > "$TMP/VERSION"
printf '%s  fixture.zip\n' "$sha" > "$TMP/checksum"
template="$TMP/Casks/codexswap.rb.template"
output="$TMP/output dir/codexswap.rb"
printf 'version "@@VERSION@@"\nsha256 "@@SHA256@@"\n\n' > "$template"
printf 'version "1.2.3"\nsha256 "%s"\n\n' "$(printf '%s' "$sha" | tr '[:upper:]' '[:lower:]')" > "$TMP/expected"
render() {
  bash "$TMP/Scripts/render-cask.sh" --checksum "$TMP/checksum" --output "$1"
}
render "$output"
cmp "$TMP/expected" "$output"

mv "$template" "$TMP/saved-template"
if render "$output" > "$TMP/stdout" 2> "$TMP/stderr"; then
  echo "Missing template unexpectedly rendered." >&2
  exit 1
fi
test ! -s "$TMP/stdout"
test -s "$TMP/stderr"
cmp "$TMP/expected" "$output"
mv "$TMP/saved-template" "$template"

cat > "$TMP/fake/sed" <<'EOF'
#!/usr/bin/env bash
printf 'partial replacement text'
printf 'synthetic render failure\n' >&2
exit 7
EOF
chmod +x "$TMP/fake/sed"
if PATH="$TMP/fake:$PATH" render "$TMP/no-new-dir/codexswap.rb" > "$TMP/stdout" 2> "$TMP/stderr"; then
  echo "Partial render unexpectedly succeeded." >&2
  exit 1
fi
test ! -e "$TMP/no-new-dir"
test ! -s "$TMP/stdout"
grep -Fq 'synthetic render failure' "$TMP/stderr"
render "$output"
cmp "$TMP/expected" "$output"
echo "Cask render preservation checks passed."
