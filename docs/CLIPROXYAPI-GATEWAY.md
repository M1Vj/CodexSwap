# Embedded CLIProxyAPI gateway

CodexSwap bundles and supervises `codexswap-gateway`, a Go executable built against the CLIProxyAPI SDK. The preview starts disabled. Enable it in **Settings → Gateway** to start the bundled engine on `127.0.0.1:58433`. The existing CodexSwap proxy keeps its own port and routing during this preview.

The Gateway pane shows the port, process state, last error, the bundled upstream version, and the version reported by the running engine. Use **Restart** to replace the process or **Reveal in Finder** to open its data directory at `~/Library/Application Support/CodexSwap/Gateway`.

The management key is a random 32-byte value stored as hex in Keychain. CodexSwap writes its bcrypt hash to the private gateway configuration. Credentials live under the gateway's own `auth` directory. It disables request logs and usage statistics and keeps a capped, redacted `stderr.log`.

The **Providers** menu and `swapd agent gateway status|accounts --json` read the supervised instance using the management API. The status command can query upstream for the latest release. The credential view projects selected account metadata.

CLIProxyAPI provides the standard routes on the SDK listener. CodexSwap adds `GET /backend-api/codex/models` on that listener. The app copies the local Codex catalog to `models.json` when the preview starts or restarts. The route returns a JSON 404 while the file is absent.

See [UPSTREAM-SYNC.md](UPSTREAM-SYNC.md) for upgrades, verification, and rollback.
