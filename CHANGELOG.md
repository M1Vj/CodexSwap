# Changelog

All notable changes to CodexSwap are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Overhauled macOS Settings (`SettingsView` grouped sidebar with Routing / Automation / System sections) around the embedded multi-provider `CLIProxyAPI` gateway: unified multi-provider **Accounts** management (in-app OAuth sign-in for all built-in and plugin providers, enable/disable, priority and weight editing, refresh, confirmed removal), a new **Models** pane (**Catalog** live `/v1/models` explorer with copy-ID, **Connect** loopback OpenAI/Anthropic/Gemini/Codex endpoints with concealed auto-clearing API key copy and `$CODEXSWAP_API_KEY` quick-setup snippets, **Subagents**, and **Bridged**), **Gateway** CLIProxyAPI routing policy controls (`round-robin`/`fill-first`/`weighted-round-robin`, session affinity, TTL, subagent inheritance, rebind policy, retries, cooldown), engine-aware banners across **General**, **Quota & Resets**, and **Task Board**, and WCAG 2.1 AA text-contrast fixes.
- Embedded `CLIProxyAPI` gateway (`v8.1.14`, bundled as `codexswap-gateway` on `127.0.0.1:58433`) with signed loopback management handshakes (stateless 32-byte HMAC challenges and a bounded 4,096-entry replay cache), hardened short-lived OAuth callback listeners (IPv4-required with IPv6 best-effort fallback, 30s write timeout, atomic state claim/dedup, 4 MiB response cap), `O_NOFOLLOW` FD-validated model catalog publishing, and **Providers** account management (`Add Account`, enable/disable, priority, refresh, remove).
- Journaled embedded-engine cutover (`CutoverOrchestrator`, `swapd agent cutover plan|apply|rollback`) with `launchctl disable`/`enable` paired against `bootout`/`bootstrap` (preserving pre-disabled services), 26 specific `CutoverError` codes, and **Phase-2 local-proxy adoption** (`[localProxy, finalize]`) on already-applied journals with isolated Phase-2 rollback.
- **Settings → Gateway → Cutover** workflow and engine-aware menu status presentation: plan review, live step progress, interrupted-apply recovery, applied status with in-app rollback, `rollbackFailed` recovery, startup local-proxy restore retry, WCAG 2.1 AA banner contrast, and non-default destructive confirmation dialogs.
- Optional local OpenCode proxy supervision (`OpenCodeProxySupervisor`) with `posix_spawn` process-group isolation, unreaped-leader `waitid(WNOWAIT)` + fail-closed `proc_listpids` teardown, `0600` sanitized `stderr.log` capture, and app-termination shutdown latching.
- App-wide Diagnostics timeline with component/severity filters, correlation IDs,
  safe JSON export and `swapd agent diagnostics --json`. Structured events cover
  app lifecycle, proxy/routing, auth recovery, quota/reset/warmup, tasks, Alpha,
  settings and storage. Local retention is capped at 8 MiB; logger failures,
  dropped records and truncation are visible without exporting credentials or
  raw task output.

- Usage Monitor window (menu bar → Usage Monitor…): pool overview (healthy/eligible accounts, total tokens, estimated cost, average usage), per-account cards with per-window meters, reset countdowns, burn rate, time-to-exhaustion (suppressed until a window is ≥3% consumed), pace-vs-reset status, health tiers, and a lifetime per-model token/cost breakdown.
- Per-account usage telemetry: the proxy now observes `response.completed` SSE events and attributes input/cached/output tokens and model to the serving account; totals persist in `accounts.json` and roll up into pool summaries. Cost figures are estimates from published list pricing.
- Smart Switch (opt-in, General → Account Rotation): polls the whole pool each cycle, detects shared accounts whose quota is draining without your own traffic, floats them to the front of rotation ahead of their ranking position, and badges them in the menu, Accounts settings, and Usage Monitor.
- Account ranking: account rows are ranked #1..N (top rank picked first) with up/down reordering in Settings replacing the numeric priority stepper; rank display is consistent across the menu, Settings, CLI (`swapd list`), and Usage Monitor.
- Menu bar redesign: rich account rows with per-window usage bars, health colors, reset countdowns, draining/sign-in/cooldown badges, estimated cost, a pool health line, and click-to-activate rows.
- "When an account needs sign-in" notification toggle (Quota & Resets → Notifications).

### Fixed

- `GatewayAccountImporter` skips legacy `type: "gemini"` external auth files as `unsupportedGatewayProvider` (matching CLIProxyAPI v8's `FileTokenStore`, which ignores `type: "gemini"` on load) so cutover credential verification does not fail with `credentialHealth` on mixed external directories; `GatewaySupervisor.terminate(_:)` avoids blocking cooperative threads with `Process.waitUntilExit()` during repeated config restarts.
- Embedded gateway import (`GatewayAccountImporter`) now decodes ISO-8601 `accounts.json` timestamps (`JSONDecoder.codex`), preserves CodexBar selected workspace `account_id`, matches `"codex"` case-insensitively, and rejects intra-source duplicate `codexID` values.
- `CutoverOrchestrator` stages `.finalize` and `rollbackPhase2` writes before mutating in-memory journal state, fails closed on `launchctl print-disabled` and Darwin `proc_listpids` errors, and verifies Phase-2 rollback scope under `CutoverLock`.
- `GatewaySupervisor` tracks monotonic probe generations and `lastHealthyAt` backoff uptime, confirms unreachable states on a 2-second cadence, restarts wedged children, and records structured diagnostics; `OwnerCLICredentialRefresher` resets inherited signal masks on spawn and keeps the process-group leader unreaped until teardown completes.
- `ProxyServer` restores gateway-mode `.served` activity tracking (excluding 401/429/5xx) and `RoutingDecisionLog` parity, and `GatewayRelayCancellation` checks cancellation under lock before creating upstream relay tasks.
- `DispatcherUpstream` uses a sub-millisecond non-blocking loopback probe to avoid 15-second `ECONNREFUSED` connect-retry stalls, coalesces concurrent catalog requests in `DispatcherCatalogCache`, and short-circuits Codex model discovery when the dispatcher roster is empty.
- Rescanning can clear stale authentication blocks after read-only validation against the established credential source; concurrent invalidation and routing controls remain protected.
- New standalone Terminal logins use separate private Codex homes and file credential storage. Only successful, validated login sources are imported; existing native and CodexBar sessions are not copied or migrated. Verified CodexSwap-owned homes now persist rotated OAuth tokens under a cross-process lock.
- Malformed or unreadable CodexBar rosters no longer authorize managed-account removal. Synchronization uses a single validated snapshot.
- Authentication diagnostics retain closed error categories and timestamps without credentials, aliases, or provider bodies. Notifications no longer claim a stored authentication flag proves the account was signed out.
- Imported OAuth credentials are now read-only: the proxy no longer competes with native Codex refresh or overwrites CodexBar-managed auth files. Matching owner updates are read through; unavailable renewal reports HTTP 503 instead of a false sign-out. Renewal still requires the credential owner.
- CodexBar's explicitly selected workspace now overrides the token bundle's default workspace for routing, while a separate credential identity continues to reject swapped or inconsistent managed auth files. When that selected workspace changes, CodexSwap discards quota and cooldown state from the retired workspace and requires a fresh verified usage read before routing it.
- Standalone accounts now renew expired or rejected access tokens only inside their verified CodexSwap-owned private home, atomically preserve rotated refresh tokens and unknown auth fields, and retry the failed request once without touching CodexBar or ambient Codex credentials.
- Quota reports and background usage polling now adopt newer validated CodexBar-managed credentials before checking expiry or contacting OpenAI, preventing an account that still works in CodexBar from remaining unauthorized with stale usage in CodexSwap.
- Managed CodexBar token rotations with an unchanged expiry are now adopted when the validated credential bundle actually changes, while identical or older bundles remain untouched.
- Direct quota and reset-credit checks now use isolated no-cache sessions, reject redirects, and send the current Codex OAuth request headers to address suspected false unauthorized results from the older request contract.
- Verified CodexSwap standalone OAuth homes now have their own credential-source identity and outrank duplicate CodexBar-managed or ambient imports while valid. Managed rescans cannot take ownership back, legacy standalone records migrate only after strict home validation, and standalone removal uses the credential owner rather than the selected workspace ID.
- Expired CodexBar-managed snapshots can now borrow a valid, identity-matched live native Codex credential for the current request only. The fallback never changes the canonical credential owner, selected workspace, account store, or external auth files; valid CodexSwap standalone credentials keep highest precedence.
- Menu selection distinguishes the last routed account from the default for new tasks, and served activity is updated before notifying the menu.
- Stable thread/session metadata preserves eligible same-task account affinity across changing turn metadata. This reduces unnecessary switching but does not guarantee cache savings.
- Repeated "Account needs sign-in" notifications every poll cycle: periodic CodexBar imports no longer clear the logged-out flag, sign-in reminders fire once per logged-out episode until the account recovers or is removed, and manual switching resets the reminder state.
- Usage polling no longer spends a request per cycle on needs-login accounts.

### Added

- Kanban task board (To Do / In Queue / In Progress / Done) with drag-and-drop, per-task editor, and clipboard prompt export.
- Quota-driven task automation: queued tasks run as sandboxed non-interactive `codex exec` sessions the moment quota returns on an enabled account, with plan-first documents (`.codexswap/tasks/<slug>/PLAN.md`) so unfinished work resumes on the next window.
- Proxy task mode (`X-CodexSwap-Task-Accounts`) that rotates only within a task's allowed accounts and never changes the interactive active account.
- Per-task settings: repository folder, branch, model, reasoning effort, sandbox network access, and account override.
- Automation controls in Settings and on the board: master switch, account checklist, max concurrent runs, banked-window consumption, and task notifications.
- Menu-bar running indicator and task started/completed/waiting/failed notifications.
- Evergreen tasks that loop forever: sessions extend their own checklist and a COMPLETE plan re-queues for the next quota window.
- Structured automation trace log (`automation.log`, rotated) covering scheduling decisions, per-alias ineligibility reasons, launches, exits, and lifecycle events, with Logs and per-task Show Run Log actions on the board.
- Crash and shutdown recovery: runs interrupted by quit or crash are closed as `interrupted` and resume automatically on the next quota window.
- Typed task-failure handling with bounded exponential retry for transient network errors and timeouts.
- Automatic plan repair after repeated checklist stagnation, with one recovery attempt before terminal failure.
- Independent interactive Codex and Task Board exhaustion policies: Reset Current First, Switch First, or Stop & Notify.
- Opt-in automatic reset-credit use, per-account automatic-reset protection, and a confirmed manual Use Reset… action that selects the earliest-expiring usable credit.
- Five focused Settings panes: General, Accounts, Quota & Resets, Task Board, and Advanced. Account actions now say Make Active, while the current account shows Active.
- Per-account **Disable Routing** control with persistent **Routing Disabled** status and **Enable Routing** recovery. Pausing retains credentials, the account record, and saved task account choices.

### Changed

- Task inspector: click any card for a live log tail (follow/pause), a per-run outcome timeline with durations and plan counts, the parsed plan checklist, and a Changes tab showing each run's commits, diff totals, and branch-mismatch warnings.
- Per-run records now capture the codex session ID, token usage (input/cached/output), a final-message summary, the accounts that actually served the run, and base/head commit SHAs.
- Typed failure handling with bounded retry backoff, automatic plan repair after stagnation, model fallback chains, and a real completion gate (exit 0 plus a fully checked plan) in a pure, table-tested outcome state machine.
- Run-scoped proxy routing: quota events pause only the run that hit the limit, and the scheduler-admitted account is pinned as each run's preferred start account.
- Admission headroom: run starts require configurable quota headroom and never launch on an over-threshold account; waiting cards show precise per-account reasons with countdowns.
- Session context lifetime: a bounded Handoff section replaces unbounded work logs (history moves to WORKLOG.md), evergreen tasks archive finished cycles to CYCLES.md and reseed fresh checklists, and full-suite verification runs on receipts instead of every session.
- Board power: positional queue reordering, lane drop policies with a true WIP count, search and Needs Attention filters, archive/restore, task duplication, a menu-bar task cockpit, and actionable notifications that focus the board.
- Run history is capped per task with older records archived as JSONL; run logs and codex session artifacts prune automatically.


- Priority or round-robin selection now applies only when a new interactive turn or Task Board run starts. Active turns and runs remain pinned; usage polling and idle gaps do not trigger proactive switching.
- Only a semantic upstream `usage_limit_reached` response invokes the independently configured interactive or Task Board exhaustion policy, with one decision and at most one retry.
- Reset-credit automation is opt-in and respects per-account automatic protection; manual confirmed use remains available for protected accounts. The internal reset endpoint is undocumented and may change.
- A routing pause takes effect on the next request as an administrative exception to sticky pins. Paused accounts are excluded from new and pinned proxy selection, actual-429 alternatives, Task Board scheduling, warm-up, and automatic reset; an already-forwarded request or started runner continues.
- Task sessions may batch their commits: the run contract no longer demands a commit per checklist item, only that all work and the plan document are committed before the session ends.
- Task completion now requires a successful process exit and a non-empty fully checked plan whose final non-blank line reports `STATUS: COMPLETE`.

### Fixed

- Automatic routing now preserves the built-in `openai` provider identity and changes only model `openai_base_url`; Codex identity and history continue using the signed-in account. Earlier routing through a custom `codexswap` provider hid old history rather than deleting it. Exact legacy backend-wide routing blocks and installed shims migrate safely at startup without discarding unrelated config edits.
- Enabling routing no longer turns on Launch at Login; both settings remain independent.
- Unattended task prompts now preserve user-specified commit metadata and require a final-message inspection before continuing.
- Unattended task prompts now stop repeated wait-only turns after one unanswered subagent wait, continuing useful local work or absorbing the subtask instead.
- Stall watchdog: a run whose log stops growing for 15 minutes (a half-open upstream stream) is killed by the runner and retried with the normal transient backoff instead of pinning its concurrency slot forever.
- The task editor's prompt field spans the full sheet width with a taller editing area instead of being squeezed into the form's value column.
- A failed proxy port bind no longer crashes the app on AsyncHTTPClient shutdown.
- Stale usage-limit cooldowns are cleared when fresh usage reports headroom, so automation starts as soon as quota is actually back.
- The model picker offers only live-validated model names.
- Task scheduling serializes access to each canonical repository path so concurrent runs cannot race in one working tree.

## [0.2.0] - Unreleased

### Added

- Original native four-pane Settings window, superseded by the current five-pane layout described above.
- Production release, notarization, Homebrew, and repository-governance infrastructure.
- Menu-controlled automatic Codex routing and reversible config management.
- CodexBar-first account onboarding with a standalone fallback.
- Automatic and manual account quota warm-up.
- Launch at Login and notification preferences.
- Optional terminal shim installation and safe removal.

### Changed

- Simplified the menu-bar menu around status and immediate actions.
- Stabilized the loopback proxy on port `58432`.

### Security

- Restricted targeted warm-up routing to loopback requests.
- Protected Codex configuration backups, manifests, and the optional shim from unsafe overwrites.

## [0.1.0] - 2026-07-11

### Added

- Local menu-bar prototype, multi-account store, proxy routing, usage refresh, priority rotation, and round-robin rotation.

[Unreleased]: https://github.com/M1Vj/CodexSwap/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/M1Vj/CodexSwap/releases/tag/v0.2.0
