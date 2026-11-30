# CLIProxyAPI gateway

CodexSwap can attach to an external CLIProxyAPI instance to show provider accounts in the menu bar. The existing CodexSwap proxy on port 58432 continues to handle Codex routing, quota windows, reset credits, Task Board, AlphaBridge, and the existing agent and MCP commands.

## Connect a gateway

1. Open **Settings → Gateway**. The default endpoint is `http://127.0.0.1:8317`.
2. Enter the management key from the gateway operator and choose **Test connection**.
3. Choose a polling interval and click **Save**. The **Providers** section of the menu shows the running version, account states, and observed request counts.

The app polls every 30 seconds by default. On failures it backs off to five minutes and returns to the configured interval on recovery. Quota meters use recognized utilization signals observed within the last 15 minutes. Each bar shows the highest utilization in the selected observation. A missing or older observation displays **No recent quota data**.

## Management API

| GET under `/v8/management` | v8.0.4 | v8.1.8 | CodexSwap |
| --- | --- | --- | --- |
| `/credentials` | [Registered](https://github.com/router-for-me/CLIProxyAPI/blob/v8.0.4/internal/api/server_management_v8.go#L47) | [Registered](https://github.com/router-for-me/CLIProxyAPI/blob/v8.1.8/internal/api/server_management_v8.go#L47) | Account metadata, passive observations, and running build header `X-CPA-VERSION` |
| `/server/latest-version` | [Registered](https://github.com/router-for-me/CLIProxyAPI/blob/v8.0.4/internal/api/server_management_v8.go#L30) | [Registered](https://github.com/router-for-me/CLIProxyAPI/blob/v8.1.8/internal/api/server_management_v8.go#L31) | Optional release lookup for `swapd agent gateway status`. This asks CLIProxyAPI to check GitHub for the latest release. |
| `/observability/usage/api-keys` | [Registered](https://github.com/router-for-me/CLIProxyAPI/blob/v8.0.4/internal/api/server_management_v8.go#L40) | [Registered](https://github.com/router-for-me/CLIProxyAPI/blob/v8.1.8/internal/api/server_management_v8.go#L43) | Omitted because the response contains raw upstream API keys in object keys. |

`swapd agent gateway status --json` returns `state`, `version`, `latestVersion`, and `accountCount` in the existing agent schema version 1 envelope. `swapd agent gateway accounts --json` returns `state`, `version`, and `accounts`. Each account includes an opaque ID, provider, disabled state, counts, recent request buckets, and quota observations. Account emails are visible in the local menu. Command output omits them.

A successful CLI command reports the evaluated state in `data.state`, including `notConfigured`, `managementKeyMissing`, `managementKeyRejected`, `managementAccessDenied`, `unreachable`, `unsupported`, `invalidResponse`, `invalidConfiguration`, `keychainUnavailable`, or `reachable`. Unknown top-level account fields are `null`. Observations may omit timestamps. A reachable empty roster has count `0` and `accounts: []`. A missing or failed optional release lookup yields `latestVersion: null`.

## Security

- The management key is stored in the macOS Keychain, scoped to the normalized origin. Settings persist the origin, remote opt-in, and polling interval. macOS may ask for permission when a differently signed app or CLI requests access to the Keychain item.
- Remote origins require explicit opt-in and HTTPS with normal system certificate validation. The management client sends the key in the bearer header and disables redirects, shared credentials, disk caching, and cookies.
- CodexSwap projects allowlisted fields from the credential list. The upstream API can include raw provider secrets in fields such as `account`. These fields and response bodies stay out of logs, settings, and CLI output. Client-facing access keys are configured in CLIProxyAPI.
- Phase 1 uses read-only GET requests to the credentials and latest-release routes. The usage queue consumes records when read. Credential download, upstream API calls, quota fetches, config changes, provider actions, and plugin installation are outside this integration.

## Phases

| Phase | Scope |
| --- | --- |
| P1 | Attach to an externally managed gateway. Add the read-only client, Providers menu, Gateway settings, and agent reports. |
| P2 | Add account OAuth, credential enable and disable actions, and harness setup snippets. |
| P3 | Offer an opt-in route for existing Codex traffic through the gateway after parity tests for the port 58432 path. |
| P4 | Bundle and manage the gateway binary, including process lifecycle, upgrades, and rollback. |
