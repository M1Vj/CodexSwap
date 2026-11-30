# Local OpenCode proxy bundle

CodexSwap supports an optional proxy bundle for local builds. Configure the private source and its Git pin in the ignored `Vendor/opencode-proxy.local.lock` file. The lock uses one `key=value` per line with `repo`, `branch`, `commit` and `tree` fields. Keep local launch settings in the ignored `Vendor/opencode-proxy.local.json` file.

Run `Scripts/sync-opencode-proxy.sh --restore` to restore the configured pin and `Scripts/sync-opencode-proxy.sh --check` to compare the local copy against the pinned tree. Set `CODEXSWAP_BUNDLE_OPENCODE_PROXY=1` when running `Scripts/build-app.sh` or `Scripts/build-universal.sh`. Assembly verifies both the source and the copy embedded in the app. Builds without a local lock continue with the proxy unavailable.

The bundle stays dormant until the [cutover](CUTOVER.md) confirms the previous instance is stopped. The supervisor checks that the port is free. It uses an owner-only CodexSwap state directory or an explicitly configured existing state directory that passes the cutover checks. Public release packaging and verification reject apps that include the bundle.
