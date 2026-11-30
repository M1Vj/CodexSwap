# Switch to the embedded engine

The running CodexSwap app owns the native listener and the bundled processes throughout the switch. Enable **Route Codex through CodexSwap** first so the cutover can verify the listener through the same route Codex uses. Use **Switch to embedded engine…** in the menu bar or use the bundled `swapd` from a terminal while the app is open.

Quit other clients and background jobs that can refresh the Codex credentials being moved. This includes independent Codex and account-manager sessions using the same credentials. Keep them stopped until you roll back or give them their own sign-ins. CodexSwap blocks its own refreshers while the journal transfers ownership. The cutover stops the external gateway jobs listed in the local configuration.

## Local configuration

You can omit `cutover.local.json` for a CodexSwap-roster-only switch. For an external service, create `~/Library/Application Support/CodexSwap/cutover.local.json` as your user with mode `0600`. Use absolute paths. The file is ignored by Git. Replace the following example values with your local endpoints and launch-agent plists.

```json
{
  "externalGatewayAuthDir": "/Users/example/Example Gateway/auth",
  "externalServices": [
    {
      "label": "example.gateway",
      "plistPath": "/Users/example/Library/LaunchAgents/example.gateway.plist",
      "role": "external-gateway",
      "port": 49154
    },
    {
      "label": "example.proxy.monitor",
      "plistPath": "/Users/example/Library/LaunchAgents/example.proxy.monitor.plist",
      "role": "local-proxy-monitor"
    },
    {
      "label": "example.proxy",
      "plistPath": "/Users/example/Library/LaunchAgents/example.proxy.plist",
      "role": "local-proxy"
    }
  ],
  "localProxyStateDirectory": "/Users/example/Example Proxy/state"
}
```

`externalServices` is an array and can be empty. `externalGatewayAuthDir` is optional and requires an `external-gateway` service with its listener port. A service's plist must be owned by you, match its `label`, and be writable only by you. The local proxy uses the production port in the bundle configuration. Omit both local roles and the state directory to skip the optional move. A build without the optional bundle skips it as well. The state override must already exist, be owned by you, grant no group or other write permission, and have no user-owned symlinks along its path. Otherwise the bundled proxy uses its own `0700` state directory. The proxy starts with `umask 077` in either case.

## Run

```sh
swapd agent cutover plan
swapd agent cutover plan --json
swapd agent cutover apply --json
swapd agent cutover rollback --json
```

`plan` checks local inputs and shows import counts without writing credentials or changing services. Resolve conflicts before applying. An exact pre-existing credential copy also blocks a fresh apply because it may have two refresh owners. Skipped accounts may need their own sign-in. When a result reports `busy`, allow the current operation or credential renewal to finish and retry.

| Step | Check and rollback |
| --- | --- |
| Preflight | Validates config, jobs, ports and the private journal. Starts the bundled gateway if needed and checks signed management health. Rollback restores its previous setting. |
| Gateway accounts | Stops the embedded gateway and boots out configured external gateway jobs before importing so both auth writers are stopped. It retries the import plan against the stopped sources, writes missing credentials, records gateway ownership, and restarts the embedded gateway. Signed management must list every imported file. Rollback stops the gateway, moves these imports out of its active auth directory, and restores the external jobs that were loaded. |
| Retire external gateway | Rechecks that the jobs are unloaded and their loopback ports are free. The account step owns their restoration because it stopped them before copying credentials. |
| Engine | Selects gateway routing and restarts the native listener in the same app process. Its Codex models endpoint must return a non-empty catalog and signed gateway health must pass. Rollback restores the previous engine and checks that its listener can bind again. |
| Local proxy | Stops the old monitor before the proxy, checks that the port is free, starts the optional bundled proxy, and verifies reported readiness and the loopback listener. Rollback stops the bundled proxy and restores the original jobs in reverse order. |
| Finalize | Rechecks the native catalog and marks the result in the journal. |

A failed health check automatically reverses the recorded actions. If the app closes or a command times out, reopen the same app and run `plan` to inspect the journal. Use `apply` to resume an interrupted apply with the same local config, or `rollback` to reverse the recorded steps. If rollback reports `rollbackFailed`, resolve the reported port, service, or credential issue and rerun `rollback` to resume it. Leave the journal in place. It is saved as `Cutover/journal.json` under the app data directory at mode `0600`. After rollback, the gateway copies are retained in a private `Cutover/retired-…` directory for recovery. An unexpected port owner blocks resume. Identify that owner before changing any process or rerunning the command.

Refresh tokens may rotate as soon as the embedded gateway starts. Rolling back restores routing and launch agents. It cannot recover the former validity of a rotated token. Sign in again where the restored process reports an expired or invalid session.

`--json` uses the version 1 agent envelope and a version 1 cutover report with the operation, status, step IDs, completed steps, and aggregate account counts. Failure responses may add `failureStep` and `failureCode`. The JSON report omits local paths, labels, account metadata, and credential values. The terminal's plain-text `plan` shows the configured paths and job labels.
