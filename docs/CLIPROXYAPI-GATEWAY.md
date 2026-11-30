# Embedded CLIProxyAPI gateway

CodexSwap bundles and supervises `codexswap-gateway`, a Go executable built against the CLIProxyAPI SDK. The preview starts disabled. Enable it in **Settings → Gateway** to start the bundled engine on `127.0.0.1:58433`. The existing CodexSwap proxy keeps its own port and routing during this preview.

The Gateway pane shows the port, process state, last error, the bundled upstream version, and the version reported by the running engine. Use **Restart** to replace the process or **Reveal in Finder** to open its data directory at `~/Library/Application Support/CodexSwap/Gateway`.

The **Providers** menu and `swapd agent gateway status|accounts --json` read the supervised instance using the management API. The status command can query upstream for the latest release. The credential view projects selected account metadata.

CLIProxyAPI provides the standard routes on the SDK listener. CodexSwap adds `GET /backend-api/codex/models` on that listener. The app copies the local Codex catalog to `models.json` when the preview starts or restarts. The route returns a JSON 404 while the file is absent.

## Security

CodexSwap keeps separate random 32-byte client and management keys in Keychain. The owner-only `config.yaml` contains the client key in `access.api-keys` and the management key's bcrypt hash. The SDK requires client authentication for inference, including Codex Responses WebSockets. Local harness setup can read the client key through `GatewaySupervisor.embeddedClientAPIKey()`. Credentials live under the gateway's own `auth` directory. Request logs and usage statistics are disabled, and `stderr.log` is capped and redacted.

All HTTP routes on the main listener require a loopback Host header for the configured port. The model catalog requires only that Host check. The SDK's provider-specific OAuth forwarders use separate callback ports, then redirect the browser to `127.0.0.1:<gateway port>` on the main listener. Main-listener callback routes use the same loopback Host policy.

Before each embedded management request, CodexSwap sends a fresh random nonce to `GET /healthz` and verifies the gateway's HMAC-SHA256 proof. The response also supplies a random single-use challenge. CodexSwap signs the challenge, HTTP method, raw path and query, and SHA-256 digest of the request body with the management key. The gateway consumes each challenge atomically, expires it after 60 seconds, and retains up to 256 outstanding challenges. It buffers signed request bodies up to 4 MiB.

The raw management key travels to the bundled child through its launch environment. The child clears the key and per-launch proof secret from its environment at startup. For signed requests, the gateway removes inbound credential headers and supplies the raw key to the SDK's bcrypt check inside the same process. The loopback management requests carry only the challenge and signature as credentials. The exact upstream OAuth callback routes retain their pending-state checks.

The supervisor publishes the proof secret in owner-only `instance.json` after the first verified snapshot so `swapd` can verify the same instance. The protocol assumes the bundled executable, the owner-only `0700` data directory, and Keychain can be trusted. Same-user processes that can read the data directory or Keychain or inspect either process are outside this threat model. On loopback HTTP, an intermediary can see management payloads and responses or relay the exact signed request before its first use.

See [UPSTREAM-SYNC.md](UPSTREAM-SYNC.md) for upgrades, verification, and rollback.
