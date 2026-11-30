#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$ROOT/.build"
FIXTURE="$(mktemp -d "$ROOT/.build/blob-allow-fixtures.XXXXXX")"
trap 'rm -rf "$FIXTURE"' EXIT

fail() {
  echo "blob allowlist test failed: $*" >&2
  exit 1
}

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.invalid
export GIT_COMMITTER_NAME=Fixture GIT_COMMITTER_EMAIL=fixture@example.invalid
export FIXTURE_UPSTREAM="$FIXTURE/upstream"
git init -q --template= --object-format=sha1 --initial-branch=fixture "$FIXTURE_UPSTREAM"
fixture_git() { git -C "$FIXTURE_UPSTREAM" "$@"; }

fixture_commit() {
  fixture_git add -- .
  fixture_git commit-tree "$(fixture_git write-tree)" -m fixture "$@"
}

sample=$'example[1]\npart.txt'
printf '%s%s\n' AKIA IOSFODNN7EXAMPLE > "$FIXTURE_UPSTREAM/$sample"
printf '%s %s %s\n' '-----BEGIN' RSA 'PRIVATE KEY-----' > "$FIXTURE_UPSTREAM/header.txt"
printf 'clean\n' > "$FIXTURE_UPSTREAM/readme.txt"
pin="$(fixture_commit)"
blob="$(fixture_git rev-parse "$pin:$sample")"
header_blob="$(fixture_git rev-parse "$pin:header.txt")"
approved="$blob,$header_blob"

printf 'modified\n' >> "$FIXTURE_UPSTREAM/$sample"
changed="$(fixture_commit -p "$pin")"
fixture_git cat-file blob "$blob" > "$FIXTURE_UPSTREAM/$sample"
printf '%s%s\n' AKIA 0123456789ABCDEF > "$FIXTURE_UPSTREAM/extra.txt"
added="$(fixture_commit -p "$changed")"
rm "$FIXTURE_UPSTREAM/extra.txt"
fixture_git cat-file blob "$header_blob" > "$FIXTURE_UPSTREAM/disallowed.pem"
path_blocked="$(fixture_commit -p "$added")"
fixture_git update-ref refs/heads/fixture "$path_blocked"

app="$FIXTURE/app"
lock="$app/Vendor/opencode-proxy.local.lock"
mkdir -p "$app/Scripts" "$app/Vendor" "$FIXTURE/bin"
cp "$ROOT/Scripts/sync-opencode-proxy.sh" "$app/Scripts/"
cat > "$FIXTURE/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "$#" == 9 && "$1 $2 $3" == 'repo clone https://github.com/example/fixture.git' &&
   "$5 $6 $7 $8 $9" == '-- --no-checkout --single-branch --branch fixture' ]] || exit 2
exec git -c protocol.allow=never -c protocol.file.allow=always clone -q \
  --no-checkout --single-branch --branch fixture "$FIXTURE_UPSTREAM" "$4"
SH
chmod 755 "$FIXTURE/bin/gh"

write_lock() {
  printf 'repo=https://github.com/example/fixture.git\nbranch=fixture\ncommit=%s\ntree=%s\n' \
    "$pin" "$(fixture_git rev-parse "$pin^{tree}")" > "$lock"
  if [[ $# -gt 0 ]]; then printf 'allow_blobs=%s\n' "$1" >> "$lock"; fi
}

sync() {
  PATH="$FIXTURE/bin:$PATH" bash "$app/Scripts/sync-opencode-proxy.sh" --sync "$1"
}

expect_failure() {
  local scenario="$1" commit="$2" message="$3" output
  if output="$(sync "$commit" 2>&1)"; then
    fail "$scenario unexpectedly synced"
  fi
  [[ "$output" == *"$message"* ]] || fail "$scenario reported an unexpected error: $output"
}

content_error='Upstream credential scan matched or failed'
write_lock
expect_failure 'missing allowlist' "$pin" "$content_error"
write_lock ''
expect_failure 'empty allowlist' "$pin" "$content_error"
write_lock "$approved"
output="$(sync "$pin" 2>&1)" || fail "approved blobs did not sync: $output"
for sha in "$blob" "$header_blob"; do
  grep -Fxq "Skipped blob $sha" <<< "$output" || fail 'missing skipped blob SHA'
done
[[ "$output" != *'example[1]'* && "$output" != *'header.txt'* ]] || fail 'skip output included a path'
grep -Fxq "allow_blobs=$approved" "$lock" || fail 'sync dropped the allowlist'
cmp "$app/Vendor/opencode-proxy/$sample" "$FIXTURE_UPSTREAM/$sample"
expect_failure 'same path, changed blob' "$changed" "$content_error"
expect_failure 'new file, unapproved blob' "$added" "$content_error"
GIT_LITERAL_PATHSPECS=1 expect_failure 'literal pathspec environment' "$added" "$content_error"
expect_failure 'approved blob at blocked path' "$path_blocked" 'Upstream tree contains a credential or state path'

short_blob="$(cut -c 2- <<< "$header_blob")"
for entry in 'not-a-sha' " $blob" "$blob," "$blob,,$header_blob" "$blob,$short_blob"; do
  write_lock "$entry"
  expect_failure 'malformed allowlist' "$pin" 'Invalid allow_blobs in local proxy bundle lock'
done

write_lock "$approved"
printf 'allow_blobs=\n' >> "$lock"
expect_failure 'duplicate allowlist key' "$pin" 'Invalid allow_blobs in local proxy bundle lock'

echo 'OpenCode proxy blob allowlist tests passed'
