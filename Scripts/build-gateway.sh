#!/usr/bin/env bash
set -euo pipefail

[[ $# -ge 1 && $# -le 2 ]] || { echo "Usage: $0 absolute-output-path [arm64|amd64]" >&2; exit 2; }
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="$1"
[[ "$OUTPUT" == /* ]] || { echo "Gateway output path must be absolute" >&2; exit 2; }
GO="${GO:-go}"
ARCH="${2:-$("$GO" env GOHOSTARCH)}"
[[ "$ARCH" == arm64 || "$ARCH" == amd64 ]] || { echo "Unsupported gateway architecture" >&2; exit 2; }
LOCK="$ROOT/Gateway/UPSTREAM.lock"
MODULE="github.com/router-for-me/CLIProxyAPI/v8"
VERSION="$(sed -n 's/^version=//p' "$LOCK")"
COMMIT="$(sed -n 's/^commit=//p' "$LOCK")"
[[ "$VERSION" =~ ^v8\.[0-9]+\.[0-9]+([.+-][A-Za-z0-9.-]+)?$ && "$COMMIT" =~ ^[0-9a-f]{40}$ ]] || {
  echo "Invalid gateway upstream lock" >&2
  exit 1
}
cd "$ROOT/Gateway"
[[ "$("$GO" list -mod=readonly -m -f '{{.Version}}' "$MODULE")" == "$VERSION" ]] || {
  echo "Gateway dependency and upstream lock disagree" >&2
  exit 1
}
mkdir -p "$(dirname "$OUTPUT")"
GOOS=darwin GOARCH="$ARCH" CGO_ENABLED=0 "$GO" build -mod=readonly -trimpath \
  -ldflags="-X $MODULE/internal/buildinfo.Version=$VERSION -X $MODULE/internal/buildinfo.Commit=$COMMIT" \
  -o "$OUTPUT" ./cmd/codexswap-gateway
