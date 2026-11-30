#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODULE="github.com/router-for-me/CLIProxyAPI/v8"
GO="${GO:-go}"
cd "$ROOT/Gateway"
mkdir -p "$ROOT/.build"
SCRATCH="$(mktemp -d "$ROOT/.build/gateway-sync.XXXXXX")"
for file in go.mod go.sum UPSTREAM.lock; do
  if [[ -f "$file" ]]; then cp "$file" "$SCRATCH/$file"; fi
done
completed=0
cleanup() {
  if [[ "$completed" == 0 ]]; then
    for file in go.mod go.sum UPSTREAM.lock; do
      if [[ -f "$SCRATCH/$file" ]]; then
        cp "$SCRATCH/$file" "$file"
      else
        rm -f "$file"
      fi
    done
  fi
  rm -rf "$SCRATCH"
}
trap cleanup EXIT

"$GO" get "$MODULE@main"
"$GO" mod tidy
metadata="$("$GO" list -m -f '{{.Version}} {{with .Origin}}{{.Hash}}{{end}}' "$MODULE@main")"
read -r version sha <<< "$metadata"
[[ "$sha" =~ ^[0-9a-f]{40}$ && "$version" =~ ^v8\.[0-9]+\.[0-9]+([.+-][A-Za-z0-9.-]+)?$ ]] || {
  echo "Go did not return an exact revision for CLIProxyAPI main" >&2
  exit 1
}
[[ "$("$GO" list -m -f '{{.Version}}' "$MODULE")" == "$version" ]] || {
  echo "CLIProxyAPI main moved during sync or could not be selected" >&2
  exit 1
}

# Go selects a release tag for an exact tagged commit. Otherwise its pseudo-version
# encodes the ancestor tag, when there is one.
nearest_tag="$version"
if [[ "$version" =~ ^(v8\.[0-9]+\.)([0-9]+)-0\.[0-9]{14}-[0-9a-f]{12}$ ]]; then
  nearest_tag="${BASH_REMATCH[1]}$((BASH_REMATCH[2] - 1))"
elif [[ "$version" =~ ^(v8\.[0-9]+\.[0-9]+-.+)\.0\.[0-9]{14}-[0-9a-f]{12}$ ]]; then
  nearest_tag="${BASH_REMATCH[1]}"
elif [[ "$version" =~ ^v8\.0\.0-[0-9]{14}-[0-9a-f]{12}$ ]]; then
  nearest_tag=none
fi
printf 'repository=https://github.com/router-for-me/CLIProxyAPI\ncommit=%s\nversion=%s\nsynced_at=%s\nnearest_tag=%s\n' \
  "$sha" "$version" "$(date -u +%F)" "$nearest_tag" > "$SCRATCH/new.lock"
mv "$SCRATCH/new.lock" UPSTREAM.lock

"$GO" vet ./...
"$GO" test ./...
"$ROOT/Scripts/build-gateway.sh" "$SCRATCH/codexswap-gateway"
for file in go.mod go.sum; do
  before="$SCRATCH/$file"
  [[ -f "$before" ]] || before=/dev/null
  changed=0
  git diff --no-index --stat "$before" "$file" || changed=$?
  [[ "$changed" -le 1 ]] || exit "$changed"
done
completed=1
printf 'CLIProxyAPI main pinned to %s (%s)\n' "$version" "$sha"
