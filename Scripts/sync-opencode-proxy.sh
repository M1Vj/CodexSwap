#!/usr/bin/env bash
set -euo pipefail
umask 077

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOCK="$ROOT/Vendor/opencode-proxy.local.lock"
VENDOR="$ROOT/Vendor/opencode-proxy"

usage() {
  echo "Usage: $0 --check [payload-dir] | --restore | --sync <full-commit-sha>"
}

field() { sed -n "s/^$1=//p" "$LOCK"; }

tree_hash() {
  python3 - "$1" <<'PY'
import hashlib
import os
import stat
import sys

def git_hash(kind, data):
    return hashlib.sha1(kind + b" " + str(len(data)).encode() + b"\0" + data).digest()

def tree_hash(directory):
    entries = []
    with os.scandir(directory) as children:
        for child in children:
            name = os.fsencode(child.name)
            mode = child.stat(follow_symlinks=False).st_mode
            if name.lower() == b".git":
                raise ValueError("Unexpected Git metadata in payload")
            if stat.S_ISDIR(mode):
                entries.append((name + b"/", b"40000", name, tree_hash(child.path)))
            elif stat.S_ISREG(mode):
                git_mode = b"100755" if mode & stat.S_IXUSR else b"100644"
                with open(child.path, "rb") as source:
                    entries.append((name, git_mode, name, git_hash(b"blob", source.read())))
            else:
                raise ValueError("Payload contains a link or other unsupported entry")
    return git_hash(b"tree", b"".join(
        mode + b" " + name + b"\0" + digest for _, mode, name, digest in sorted(entries)
    ))

try:
    if os.path.islink(sys.argv[1]):
        raise ValueError("Payload directory is a symbolic link")
    print(tree_hash(sys.argv[1]).hex())
except (OSError, ValueError):
    sys.exit("Cannot hash the local proxy bundle")
PY
}

verify() {
  local actual
  actual="$(tree_hash "$1")" || return 1
  [[ "$actual" == "$2" ]] || { echo "Local proxy bundle tree mismatch" >&2; return 1; }
  printf '%s\n' "$actual"
}

case "${1:-}" in
  --help|-h) usage; exit 0 ;;
  --check) [[ $# -le 2 ]] || { usage >&2; exit 2; } ;;
  --restore) [[ $# -eq 1 ]] || { usage >&2; exit 2; } ;;
  --sync) [[ $# -eq 2 ]] || { usage >&2; exit 2; } ;;
  *) usage >&2; exit 2 ;;
esac

[[ -f "$LOCK" && ! -L "$LOCK" ]] ||
  { echo "Local proxy bundle lock is unavailable" >&2; exit 1; }
REPO="$(field repo)"
BRANCH="$(field branch)"
PIN="$(field commit)"
PIN_TREE="$(field tree)"
[[ "$PIN" =~ ^[0-9a-f]{40}$ && "$PIN_TREE" =~ ^[0-9a-f]{40}$ ]] ||
  { echo "Invalid local proxy bundle lock" >&2; exit 1; }

ALLOW_BLOBS="$(sed -n '/^allow_blobs=/p' "$LOCK")"
ALLOW_BLOBS="${ALLOW_BLOBS#allow_blobs=}"
if [[ -n "$ALLOW_BLOBS" ]]; then
  [[ "$ALLOW_BLOBS" =~ ^[[:xdigit:]]{40}(,[[:xdigit:]]{40})*$ ]] ||
    { echo "Invalid allow_blobs in local proxy bundle lock" >&2; exit 1; }
  ALLOW_BLOBS="$(printf '%s' "$ALLOW_BLOBS" | LC_ALL=C tr 'A-F' 'a-f')"
fi

if [[ "$1" == --check ]]; then
  verify "${2:-$VENDOR}" "$PIN_TREE"
  exit
fi

[[ "$REPO" =~ ^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\.git$ ]] &&
  [[ "$BRANCH" != -* ]] && git check-ref-format "refs/heads/$BRANCH" ||
  { echo "Invalid local proxy source" >&2; exit 1; }

if [[ "$1" == --restore ]]; then
  REQUESTED="$PIN"
else
  REQUESTED="$2"
fi
[[ "$REQUESTED" =~ ^[0-9a-f]{40}$ ]] ||
  { echo "Provide the full upstream commit SHA" >&2; exit 2; }
if [[ -e "$VENDOR" || -L "$VENDOR" ]]; then
  verify "$VENDOR" "$PIN_TREE" >/dev/null
fi

mkdir -p "$ROOT/.build"
SCRATCH="$ROOT/.build/opencode-sync.active"
mkdir "$SCRATCH" ||
  { echo "A local proxy sync already owns the worktree scratch directory" >&2; exit 1; }
cleanup() {
  if [[ -d "$SCRATCH/previous" && ! -e "$VENDOR" ]]; then
    mv "$SCRATCH/previous" "$VENDOR"
  fi
  rm -rf "$SCRATCH"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
gh repo clone "$REPO" "$SCRATCH/upstream" -- \
  --no-checkout --single-branch --branch "$BRANCH"
git_at_pin() { git -C "$SCRATCH/upstream" "$@"; }
COMMIT="$(git_at_pin rev-parse --verify "$REQUESTED^{commit}")"
git_at_pin merge-base --is-ancestor "$COMMIT" "refs/heads/$BRANCH"
TREE="$(git_at_pin rev-parse "$COMMIT^{tree}")"
if [[ "$1" == --restore && "$TREE" != "$PIN_TREE" ]]; then
  echo "Pinned commit and tree disagree" >&2
  exit 1
fi

# Block state, credential material and unsupported file modes before export.
git_at_pin ls-tree -r --name-only "$COMMIT" > "$SCRATCH/paths"
if grep -Eiq '(^|/)(\.env([./]|$)|[^/]*\.(pem|p12|key|sqlite3?|db|pid|log)(\.|$)|credentials?([./]|$)|auth\.json$|[^/]*proxy[-a-z]*\.txt$|[^/]*-(state|health|ledger)\.json$|status\.json$)' "$SCRATCH/paths"; then
  echo "Upstream tree contains a credential or state path. Review it before export." >&2
  exit 1
fi
scan_paths=(--)
if [[ -n "$ALLOW_BLOBS" ]]; then
  git_at_pin ls-tree -rz "$COMMIT" > "$SCRATCH/blobs"
  while IFS= read -r -d '' entry; do
    read -r _ kind blob <<< "${entry%%$'\t'*}"
    if [[ "$kind" == blob && ",$ALLOW_BLOBS," == *",$blob,"* ]]; then
      scan_paths+=(":(top,literal,exclude)${entry#*$'\t'}")
      printf 'Skipped blob %s\n' "$blob"
    fi
  done < "$SCRATCH/blobs"
fi
scan_status=0
# Ensure Git interprets the exclusions exactly as constructed.
GIT_LITERAL_PATHSPECS=0 GIT_GLOB_PATHSPECS=0 GIT_NOGLOB_PATHSPECS=0 GIT_ICASE_PATHSPECS=0 \
git_at_pin grep -IaqE -e '-----BEGIN ([A-Z]+ )*PRIVATE KEY-----|AKIA[0-9A-Z]{16}|gh[pousr]_[A-Za-z0-9]{25,}|github_pat_[A-Za-z0-9_]{40,}|AIza[0-9A-Za-z_-]{35}|sk-[A-Za-z0-9_-]{24,}|xox[baprs]-[A-Za-z0-9_-]{12,}|eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}' "$COMMIT" "${scan_paths[@]}" || scan_status=$?
[[ "$scan_status" == 1 ]] ||
  { echo "Upstream credential scan matched or failed. Review it before export." >&2; exit 1; }
git_at_pin ls-tree -r "$COMMIT" | awk '$1 != "100644" && $1 != "100755" { exit 1 }'
mkdir "$SCRATCH/payload"
git_at_pin archive "$COMMIT" | tar -xf - -C "$SCRATCH/payload"
verify "$SCRATCH/payload" "$TREE" >/dev/null

printf 'repo=%s\nbranch=%s\ncommit=%s\ndate=%s\ntree=%s\n' \
  "$REPO" "$BRANCH" "$COMMIT" "$(git_at_pin show -s --format=%cI "$COMMIT")" "$TREE" > "$SCRATCH/lock"
if [[ -n "$ALLOW_BLOBS" ]]; then
  printf 'allow_blobs=%s\n' "$ALLOW_BLOBS" >> "$SCRATCH/lock"
fi
if [[ -d "$VENDOR" ]]; then mv "$VENDOR" "$SCRATCH/previous"; fi
mv "$SCRATCH/payload" "$VENDOR"
if [[ "$1" == --sync ]]; then mv "$SCRATCH/lock" "$LOCK"; fi
printf 'Verified %s (tree %s)\n' "$COMMIT" "$TREE"
