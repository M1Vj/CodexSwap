#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

fail() { echo "repository-config test failed: $*" >&2; exit 1; }

for file in .github/workflows/ci.yml .github/workflows/release.yml .github/CODEOWNERS \
  .github/dependabot.yml .github/pull_request_template.md \
  .github/ISSUE_TEMPLATE/bug_report.yml .github/ISSUE_TEMPLATE/feature_request.yml \
  LICENSE SECURITY.md PRIVACY.md CONTRIBUTING.md CODE_OF_CONDUCT.md CHANGELOG.md \
  docs/RELEASING.md docs/TROUBLESHOOTING.md; do
  [[ -f "$file" ]] || fail "missing $file"
done

ruby - .github/workflows/ci.yml .github/workflows/release.yml .github/dependabot.yml \
  .github/ISSUE_TEMPLATE/bug_report.yml .github/ISSUE_TEMPLATE/feature_request.yml <<'RUBY'
require "yaml"

def check(condition, message)
  abort "repository-config test failed: #{message}" unless condition
end

ci_path, release_path, *other_yaml = ARGV
other_yaml.each { |path| YAML.parse_file(path) }
ci = YAML.safe_load(File.read(ci_path))
release = YAML.safe_load(File.read(release_path))
jobs = ci.fetch("jobs")
events = ci.fetch("on")

check(ci["permissions"] == { "contents" => "read" }, "CI must only read repository contents")
check(events.key?("workflow_dispatch"), "CI must support explicit cask validation")
check(events["push"] == { "branches" => ["main"] }, "CI must run on every push to main")
check(events.key?("pull_request"), "CI must run on pull requests")
check((%w[paths paths-ignore] & (events["pull_request"] || {}).keys).empty?,
      "the required PR workflow must not filter paths")
check(ci.dig("concurrency", "cancel-in-progress") == true, "CI must cancel superseded runs")

lanes = %w[unit-tests release-validation]
classifier = jobs.fetch("classify")
check(classifier["runs-on"] == "ubuntu-latest", "change classification must use Ubuntu")
runner = %q(${{ needs.classify.outputs.docs-only == 'true' && 'ubuntu-latest' || 'macos-15' }})
lanes.each do |name|
  job = jobs.fetch(name)
  check(job["needs"] == "classify" && job["runs-on"] == runner,
        "#{name} must use macOS 15 with an Ubuntu path for docs-only PRs")
end
gate = jobs.fetch("test")
check(gate["name"] == "Test and build" && gate["runs-on"] == "ubuntu-latest" &&
      gate["needs"].sort == lanes.sort && gate["if"] == "always()",
      "Test and build must always report both CI lane results")

release_job = release.dig("jobs", "release")
check(release_job["runs-on"] == "macos-15", "the release workflow must use macOS 15")
checkout_pin = "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1"
[classifier, jobs.fetch("unit-tests"), jobs.fetch("release-validation"), release_job].each do |job|
  checkout = job.fetch("steps").find { |step| step.fetch("uses", "").start_with?("actions/checkout@") }
  check(checkout && checkout["uses"] == checkout_pin, "workflows must pin checkout v7.0.1 to its immutable SHA")
  check(checkout.dig("with", "persist-credentials") == false, "checkouts must not persist credentials")
end
RUBY

grep -Fq 'gh auth setup-git' .github/workflows/release.yml || fail "cask publication does not explicitly configure git authentication"
grep -Fq 'contents: write' .github/workflows/release.yml || fail "release workflow must declare release permission"
grep -Fq 'actions: write' .github/workflows/release.yml || fail "release workflow cannot dispatch cask CI"
grep -Fq 'DEVELOPER_ID_CERTIFICATE_BASE64' .github/workflows/release.yml || fail "release workflow has no Developer ID certificate input"
grep -Fq 'APPLE_API_KEY_P8_BASE64' .github/workflows/release.yml || fail "release workflow has no notarization API key input"
grep -A2 -F 'REQUIRE_NOTARIZATION:' .github/workflows/release.yml | grep -Fq '"1"' || fail "release verification is not fail-closed"
grep -A2 -F 'REQUIRE_GATEKEEPER:' .github/workflows/release.yml | grep -Fq '"1"' || fail "Gatekeeper verification is not fail-closed"
grep -Fq 'gh workflow run ci.yml' .github/workflows/release.yml || fail "generated cask does not receive an explicit CI run"
grep -Fq 'gh run watch "$RUN_ID" --exit-status' .github/workflows/release.yml || fail "cask publication does not wait for CI"
grep -Fq 'git merge-base --is-ancestor "$GITHUB_SHA" origin/main' .github/workflows/release.yml || fail "release tags are not restricted to main"
grep -Fq 'git cat-file -t "refs/tags/$RELEASE_TAG"' .github/workflows/release.yml || fail "release workflow does not require annotated tags"
grep -Fq 'brew tap-new' .github/workflows/release.yml || fail "release workflow does not style-check the cask inside a tap"
grep -Fq 'mkdir -p "$TAP_PATH/Casks"' .github/workflows/release.yml || fail "temporary tap does not create its Casks directory"
if grep -Fq 'APPLE_APP_PASSWORD' .github/workflows/release.yml; then
  fail "release workflow must use a key file, not an Apple password in process arguments"
fi

grep -Fq 'brew install --cask codexswap' README.md || fail "README has no Homebrew install command"
grep -Eq '^[[:space:]]*brew uninstall --cask codexswap[[:space:]]*$' README.md \
  || fail "README must provide a state-preserving Homebrew uninstall command"
# Check plain README command examples, including prompts and continued lines.
unsafe_uninstall=$(awk '
  {
    line = $0
    if (sub(/\\[[:space:]]*$/, "", line)) {
      command = command line
      next
    }
    command = command line
    if (command ~ /^[[:space:]]*(\$[[:space:]]+)?brew[[:space:]]+(uninstall|remove|rm)[[:space:]]/) {
      sub(/[[:space:]]+#.*$/, "", command)
      if (command ~ /[[:space:]]--zap([[:space:]]|$)/) {
        print command
      }
    }
    command = ""
  }
' README.md)
if [ -n "$unsafe_uninstall" ]; then
  fail "README Homebrew uninstall examples must not include --zap; describe it as optional cleanup in prose"
fi
grep -Fq 'Route Codex through CodexSwap' README.md || fail "README has no terminal-free setup path"
grep -Fq 'REQUIRE_NOTARIZATION' docs/RELEASING.md || fail "release guide does not document fail-closed verification"

for script in Scripts/*.sh; do
  [[ "$(head -n 1 "$script")" == '#!/usr/bin/env bash' ]] || fail "$script has no Bash shebang"
done

echo "repository-config tests passed"
