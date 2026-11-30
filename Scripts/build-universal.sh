#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: Scripts/build-universal.sh"
  echo "Builds arm64 and x86_64 release products, combines them, and assembles dist/CodexSwap.app."
  echo "Set CODEXSWAP_BUNDLE_OPENCODE_PROXY=1 for local builds with a configured proxy bundle."
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  usage
  exit 0
fi
[[ $# -eq 0 ]] || { usage >&2; exit 2; }

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRATCH="${UNIVERSAL_SCRATCH_DIR:-$ROOT/.build/codexswap-universal}"
PRODUCTS="$SCRATCH/products"
RELEASE_PRODUCTS=(CodexSwapApp swapd codexswap-alpha-mcp)
ALL_PRODUCTS=("${RELEASE_PRODUCTS[@]}" codexswap-gateway)

rm -rf "$PRODUCTS"
mkdir -p "$PRODUCTS"

build_arch() {
  local arch="$1"
  local path="$SCRATCH/$arch"
  local bin_path
  local go_arch=arm64
  [[ "$arch" != x86_64 ]] || go_arch=amd64
  for product in "${RELEASE_PRODUCTS[@]}"; do
    swift build --package-path "$ROOT" --scratch-path "$path" -c release --arch "$arch" --product "$product" >&2 || return
  done
  bin_path="$(swift build --package-path "$ROOT" --scratch-path "$path" -c release --arch "$arch" --show-bin-path)" || return
  "$ROOT/Scripts/build-gateway.sh" "$bin_path/codexswap-gateway" "$go_arch" >&2 || return
  printf '%s\n' "$bin_path"
}

echo "› building arm64 release products…"
ARM_BIN="$(build_arch arm64)"
echo "› building x86_64 release products…"
INTEL_BIN="$(build_arch x86_64)"

for product in "${ALL_PRODUCTS[@]}"; do
  lipo -create "$ARM_BIN/$product" "$INTEL_BIN/$product" -output "$PRODUCTS/$product"
  chmod 755 "$PRODUCTS/$product"
  lipo "$PRODUCTS/$product" -verify_arch arm64
  lipo "$PRODUCTS/$product" -verify_arch x86_64
done

echo "› assembling universal application…"
BUILD_PRODUCTS_DIR="$PRODUCTS" "$ROOT/Scripts/build-app.sh"

echo "✓ universal app assembled"
