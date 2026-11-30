# Sync the CLIProxyAPI SDK

Use a CodexSwap worktree with clean `Gateway/go.mod`, `Gateway/go.sum`, and `Gateway/UPSTREAM.lock`. Use a Go toolchain compatible with `Gateway/go.mod`, Swift 6, and the macOS build tools. The script resolves upstream's `main` through Go. When `main` is exactly tagged, Go records the release version. Otherwise it records a pseudo-version. The lock always carries the full commit SHA.

1. Record the old lock SHA and read the [upstream release notes](https://github.com/router-for-me/CLIProxyAPI/releases). Review the commits since the old SHA against [upstream main](https://github.com/router-for-me/CLIProxyAPI/commits/main/). Check SDK startup and route hooks, nested schema and bcrypt behavior, and changes to `/v8/management/credentials`, `/v8/management/server/latest-version`, `X-CPA-VERSION`, and the `/backend-api/codex` route group. A new upstream handler on `/backend-api/codex/models` requires reconciling route ownership before shipping.
2. Run `Scripts/sync-cliproxyapi.sh`. It runs `go get …@main`, `go mod tidy`, `go vet`, `go test`, and a native build. A failed gate restores the previous module files and lock. Check the dependency diff and verify the locked SHA is the intended upstream commit.
3. Build and test from the worktree root. The Swift integration test uses an isolated directory, an injected key store, and an ephemeral loopback port. It requires a successful authenticated credential read with the running version. It also curls the catalog and checks child shutdown.

   ```sh
   mkdir -p "$PWD/.build/gateway-sync-test/tmp"
   export TMPDIR="$PWD/.build/gateway-sync-test/tmp"
   Scripts/build-gateway.sh "$PWD/.build/gateway-sync-test/codexswap-gateway"
   CODEXSWAP_GATEWAY_TEST_BINARY="$PWD/.build/gateway-sync-test/codexswap-gateway" swift test
   swift build -c release
   DIST_DIR="$PWD/.build/gateway-sync-test/dist" Scripts/build-app.sh
   ```

4. For a release candidate, run `Scripts/build-universal.sh` and verify the bundle contains a signed universal `Contents/MacOS/codexswap-gateway` and `Contents/Resources/UPSTREAM.lock`. The build scripts produce bundles in the workspace and leave installation to the release process.

Roll back a dependency update by restoring the previous `Gateway/UPSTREAM.lock`, `Gateway/go.mod`, and `Gateway/go.sum` together. Run the same gates and rebuild the bundle from the restored pin.
