# Embedded CLIProxyAPI gateway

CodexSwap bundles and supervises `codexswap-gateway`, a Go executable built against the CLIProxyAPI SDK. It starts by default on `127.0.0.1:58433`. **Settings → Gateway** controls the bundled process. The Swift front door listens on `127.0.0.1:58432` by default.

The **Gateway** pane shows the port, process state, last error, bundled upstream version, and **Routing Policy (CLIProxyAPI)** controls. Use **Restart** to replace the process or **Reveal Data Folder** to open `~/Library/Application Support/CodexSwap/Gateway`. The **Accounts** pane manages Codex and multi-provider credentials. The **Models** pane shows the live `/v1/models` catalog, loopback client endpoints, subagent policies, and bridged models.

The **Providers** menu and `swapd agent gateway status|accounts --json` read the supervised instance using the management API. The credential view projects selected account metadata.

CLIProxyAPI provides the standard routes on the SDK listener. CodexSwap adds `GET /backend-api/codex/models` on that listener. The app copies the local Codex catalog to `models.json` when the gateway starts or restarts. The route returns a JSON 404 while the file is absent.

## Codex routing

`gateway-settings.json` saves `schemaVersion: 2`. Missing settings and settings from the old Swift engine enable the gateway by default. Settings written for the gateway and schema version 2 or later honor an explicit `embeddedGatewayEnabled: false`. Upgrading settings preserves the port, poll interval, routing policy, network settings, providers, and model rules.

- The existing Alpha and dispatcher branches resolve free models first. Ambiguous selections keep their existing error. Native Codex HTTP Responses, compact, search and models go to the embedded port. The supported `/v1` equivalents also go through the embedded listener. The Swift listener still returns 426 for Responses WebSocket upgrades so Codex can use HTTP fallback.
- The front door supplies the gateway client bearer and loopback Host. It removes caller credentials, the caller's ChatGPT account ID, hop-by-hop headers, and local task and warm-up headers. CLIProxyAPI selects and authenticates the inference account. The relay streams responses, cancels upstream work when the client disconnects, and logs terminal outcomes. Gateway routes return HTTP 502 when the gateway is unavailable. Quota Hub and Alpha and dispatcher routes are handled before the relay.
- The native models route reads the gateway catalog and merges routable dispatcher models.
- Codex usage windows and reset credits use the access token from the current owner-only Codex credential file under `Gateway/auth`. The Swift adapter reads those files without refreshing or writing them. Account-targeted warm-up uses the same file and sends the existing warm-up request directly to ChatGPT so it spends quota for the selected account. The process retains its existing loopback URL and sends its existing placeholder bearer. Ordinary inference always uses the gateway.

| Account control | Gateway mode |
| --- | --- |
| Set priority | Signed `PATCH /v8/management/credentials/fields`. Providers offers **Set Priority…** and `swapd priority <alias> <integer>` uses the same operation. |
| Enable or disable | Signed `PATCH /v8/management/credentials/status`. Available from Providers, account settings and `swapd agent account routing`. |
| Pin or change rank | CodexSwap updates gateway priorities. The configured strategy applies within the available priority tier. |
| Task Board | Create, edit, archive, and restore tasks and review historical runs. Manual and automatic account-scoped launches are disabled. |

`swapd agent` provides status, account, quota, warm-up, and reset envelopes for the gateway roster. Account rows use the `credentialOwner` field and stable opaque references. The menu-bar app owns both listeners.

## Security

CodexSwap keeps separate random 32-byte client and management keys in Keychain. The owner-only `config.yaml` contains the client key in `access.api-keys` and the management key's bcrypt hash. The SDK requires client authentication for inference, including Codex Responses WebSockets. Local harness setup can read the client key through `GatewaySupervisor.embeddedClientAPIKey()`. Credentials live under the gateway's own `auth` directory. Request logs and usage statistics are disabled. The supervisor discards SDK stdout and keeps a capped, redacted `stderr.log`.

All HTTP routes on the main listener require a loopback Host header for the configured port. The model catalog requires only that Host check. The wrapper's short-lived OAuth listeners forward matching callbacks to the SDK router with Host `127.0.0.1:<gateway port>`. The exact upstream OAuth callback routes retain their pending-state checks.

Before each embedded management request, CodexSwap sends a fresh random nonce to `GET /healthz` and verifies the gateway's HMAC-SHA256 proof. The response also supplies a stateless 32-byte (64-hex) HMAC-authenticated challenge so unauthenticated `/healthz?nonce=` probes never retain state or evict active challenges. CodexSwap signs the challenge, HTTP method, raw path and query, and SHA-256 digest of the request body with the management key. The gateway verifies the challenge HMAC and 60-second expiry, records consumed challenges atomically in a bounded 4,096-entry replay cache, and buffers signed request bodies up to 4 MiB.

The raw management key travels to the bundled child through its launch environment. The child clears the key and per-launch proof secret from its environment at startup. For signed requests, the gateway removes inbound credential headers and supplies the raw key to the SDK's bcrypt check inside the same process. The loopback management requests carry only the challenge and signature as credentials.

The wrapper supplies the internal SDK credential only to registered management routes. The pinned SDK passes headers from its v0 fallback dispatcher to plugins, so the wrapper returns 404 for signed fallback routes. Registered v8 OAuth entry points still serve supported plugins.

The supervisor publishes the proof secret in owner-only `instance.json` after the first verified snapshot so `swapd` can verify the same instance. The protocol assumes the bundled executable, the owner-only `0700` data directory, and Keychain can be trusted. Same-user processes that can read the data directory or Keychain or inspect either process are outside this threat model. On loopback HTTP, an intermediary can see management payloads and responses or relay the exact signed request before its first use.

## G2 account management

Open **Providers → Add Account** to begin sign-in. Codex, Claude, Antigravity, and Devin use browser sign-in. Kimi, Kimi.ai, xAI, GitHub Copilot, and Meta use device sign-in. The sign-in window shows the verification page action and the device code when supplied. Installed and enabled OAuth plugin registrations appear when the embedded SDK reports them. The preview starts with plugins disabled.

CodexSwap starts OAuth with `POST /v8/management/oauth/auth-url` and polls `GET /v8/management/oauth/status?state=…`. The window stays open until sign-in completes, fails, times out, or is cancelled. Cancel sends `DELETE /v8/management/oauth/session?state=…`. Codex, Claude, and Antigravity callbacks use short-lived loopback listeners on their registered ports (1455, 54545, and 51121): IPv4 loopback is required and IPv6 loopback is bound on a best-effort basis, with a 30-second write timeout, atomic pre-serve state claim/deduplication, and a 4 MiB buffered response cap. A busy callback port prevents sign-in. Devin receives its callback on the main embedded listener. CLIProxyAPI v8.1.14 implements Codex device sign-in in its SDK and command-line entrypoint. Its v8 management start route exposes the browser flow. [Pinned v8 API](https://github.com/router-for-me/CLIProxyAPI/blob/c5e4a6d61331dc9f5fde088a11f76b75a49db96b/docs/management-api-v8.md#oauth) · [Codex SDK device login](https://github.com/router-for-me/CLIProxyAPI/blob/c5e4a6d61331dc9f5fde088a11f76b75a49db96b/sdk/auth/codex_device.go)

Open a file-backed account submenu to enable, disable, refresh, or remove it. Removal asks for confirmation with the provider and the email when available. These actions use the signed management protocol for the running instance. Refresh acts on one credential and can contact its provider. The Providers list refreshes after an account action or a sign-in attempt.

### Import and credential ownership

```sh
swapd agent gateway import --dry-run --source codexswap --json
swapd agent gateway import --dry-run --source external --json
swapd agent gateway import --dry-run --source 'external:/absolute/path/to/auth' --json
```

The version 1 agent envelope contains a `data` object with `schemaVersion: 1`, `dryRun: true`, `source`, and `accounts`. Each account has a plan-local numeric `reference`, optional `provider` and `email`, a `disposition` (`ready`, `alreadyPresent`, `conflict`, or `skipped`), and an optional machine-readable `reason`. Duplicate provider/email pairs and destination filename collisions are reported as conflicts. An exact installed copy is `alreadyPresent`. The report omits filenames, paths, and token values.

The CodexSwap source reads the saved ISO-8601 account roster directly and maps eligible OAuth credentials into the flat Codex auth-file schema, preserving CodexBar-selected workspace `account_id` values and rejecting intra-source duplicate Codex account IDs. It reads the recorded owner’s credential file when one is required and checks the credential account ID. Archived accounts, accounts awaiting login, and missing or mismatched credentials are skipped. The external source defaults to `~/.cli-proxy-api` and reads top-level provider JSON files (matching `"codex"` case-insensitively). It retains the original bytes for eligible files. Provider validation accepts built-ins and the SDK’s `gemini-cli`, `vertex`, and `anthropic` file types; legacy `type: "gemini"` files are skipped as `unsupportedGatewayProvider` because CLIProxyAPI v8 ignores them on load. A caller can supply registered plugin provider IDs to the importer.

Refresh tokens rotate. Keep one refresh owner per credential. The import command is a read-only preview. Use **Providers → Add Account** to sign in to the embedded gateway.

### Recover an interrupted migration

Earlier versions recorded credential and launch-agent transfers in the private `~/Library/Application Support/CodexSwap/Cutover/journal.json` file. An `applied` or `rolledBack` journal permits gateway startup. An `applying`, `rollingBack`, `rollbackFailed`, or unreadable journal blocks it. Keep the journal and its private `Cutover/retired-…` credential archives in place.

To finish an interrupted migration, quit the current app and reopen the previous CodexSwap build with Cutover support. Inspect **Settings → Gateway → Cutover** or run `swapd agent cutover plan` from that build while it is open. Resume an interrupted apply with the original local configuration or use its rollback action. For a failed rollback, resolve the reported port, launch-agent, or credential problem before retrying rollback. Match any occupied port to its owner before changing a process. Once the previous build reports `applied` or `rolledBack`, quit it and reopen the current build.

Rollback can restore launch agents and retain retired credentials for recovery. A provider can invalidate a refresh token after the embedded gateway rotates it. Sign in again wherever the restored owner reports an expired or invalid login. An applied journal with a bundled local proxy is restored at app launch. [Bundled local proxy](OPENCODE-PROXY-BUNDLE.md)

### Startup network requests

CodexSwap disables the upstream management panel and its GitHub updater. The pinned SDK starts two version lookups independently of provider configuration. Each runs at startup and every three hours, with a ten-second fetch timeout and a cached or bundled fallback. The SDK exposes no config switch for these two updaters.

- Grok CLI checks `https://registry.npmjs.org/@xai-official/grok/latest`. [Grok updater](https://github.com/router-for-me/CLIProxyAPI/blob/c5e4a6d61331dc9f5fde088a11f76b75a49db96b/internal/runtime/executor/helps/xai_version.go)
- Antigravity checks `https://antigravity-hub-auto-updater-974169037036.us-central1.run.app/manifest/latest-arm64-mac.yml`. [Antigravity updater](https://github.com/router-for-me/CLIProxyAPI/blob/c5e4a6d61331dc9f5fde088a11f76b75a49db96b/internal/misc/antigravity_version.go)

The default general, Codex, and Devin catalog readers fetch `models.json`, `codex_client_models.json`, and `devin_models.json` at startup and every three hours. They try the upstream model repository on `raw.githubusercontent.com` and then `models.router-for.me`. The standalone CLI has a `--local-model` switch. The embedded SDK exposes no supported equivalent. Its YAML accepts local absolute catalog file paths or HTTP(S) URLs, and rejects the internal `embed` sentinel. [Catalog policy](https://github.com/router-for-me/CLIProxyAPI/blob/c5e4a6d61331dc9f5fde088a11f76b75a49db96b/internal/registry/catalog_sources.go) · [Config validation](https://github.com/router-for-me/CLIProxyAPI/blob/c5e4a6d61331dc9f5fde088a11f76b75a49db96b/internal/registry/catalog_config.go)

The separate `swapd agent gateway status --json` command also requests the latest CLIProxyAPI release from GitHub through the local management listener. [SDK startup](https://github.com/router-for-me/CLIProxyAPI/blob/c5e4a6d61331dc9f5fde088a11f76b75a49db96b/sdk/cliproxy/service_lifecycle.go#L458-L470) · [Release handler](https://github.com/router-for-me/CLIProxyAPI/blob/c5e4a6d61331dc9f5fde088a11f76b75a49db96b/internal/api/handlers/management/config_basic.go#L55)

See [UPSTREAM-SYNC.md](UPSTREAM-SYNC.md) for upgrades, verification, and rollback.
