# Local OpenCode proxy bundle

CodexSwap supports an optional proxy bundle for local builds. Configure the private source and its Git pin in the ignored `Vendor/opencode-proxy.local.lock` file. The lock uses one `key=value` per line with `repo`, `branch`, `commit` and `tree` fields. Keep local launch settings in the ignored `Vendor/opencode-proxy.local.json` file.

Run `Scripts/sync-opencode-proxy.sh --restore` to restore the configured pin and `Scripts/sync-opencode-proxy.sh --check` to compare the local copy against the pinned tree. Set `CODEXSWAP_BUNDLE_OPENCODE_PROXY=1` when running `Scripts/build-app.sh` or `Scripts/build-universal.sh`. Assembly verifies both the source and the copy embedded in the app. Builds without a local lock continue with the proxy unavailable.

On relaunch, CodexSwap restores an opted-in bundled proxy from an applied legacy adoption journal. The restore verifies that the prior proxy and monitor jobs are stopped, the configured port is free, and the state directory is safe. The state directory is either CodexSwap's owner-only `OpenCodeProxy` directory or the existing directory recorded in the journal. The supervisor launches the proxy in its own process group with reset signal masks, waits for readiness, and tears down the group at shutdown. It captures sanitized diagnostics in a mode-`0600` `stderr.log`. If the journal is interrupted, follow the [migration recovery steps](CLIPROXYAPI-GATEWAY.md#recover-an-interrupted-migration).

For new local setups, manage the local proxy with its own supervisor. Public release packaging and verification reject apps that include the optional bundle.
