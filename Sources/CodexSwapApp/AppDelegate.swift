import AppKit
import UserNotifications
import ServiceManagement
import SwapKit

enum AccountArchiveMenuPresentation {
    static func activeAccounts(from accounts: [Account]) -> [Account] {
        accounts.filter { !$0.isArchived }
    }

    static func archivedTitle(count: Int) -> String? {
        count > 0 ? "Archived Accounts (\(count))" : nil
    }
}

struct AccountMenuSelectionPresentation: Equatable {
    let displayedAlias: String?
    let lastRoutedTitle: String
    let defaultTitle: String

    static func resolve(
        defaultAlias: String?,
        lastRoutedAlias: String?,
        accounts: [Account]
    ) -> AccountMenuSelectionPresentation {
        let visibleAliases = Set(accounts.filter { !$0.isArchived && $0.routingEnabled }.map(\.alias))
        let defaultVisibleAlias = defaultAlias.flatMap { visibleAliases.contains($0) ? $0 : nil }
        let routedAccount = lastRoutedAlias.flatMap { alias in accounts.first { $0.alias == alias } }
        let displayedAlias = routedAccount.flatMap { visibleAliases.contains($0.alias) ? $0.alias : nil }
            ?? defaultVisibleAlias
        let lastRoutedTitle: String
        if let routedAccount {
            lastRoutedTitle = routedAccount.isArchived
                ? "Last routed: \(routedAccount.alias) (archived)"
                : "Last routed: \(routedAccount.alias)"
        } else {
            lastRoutedTitle = "Last routed: none"
        }
        return AccountMenuSelectionPresentation(
            displayedAlias: displayedAlias,
            lastRoutedTitle: lastRoutedTitle,
            defaultTitle: "Default for new tasks: \(defaultVisibleAlias ?? "none")"
        )
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum TaskNotification {
        static let taskIDKey = "taskID"
        static let failureCategory = "TASK_FAILURE"
        static let quotaCategory = "TASK_QUOTA_PAUSE"
        static let completionCategory = "TASK_COMPLETION"
        static let openLogAction = "OPEN_TASK_LOG"
        static let retryAction = "RETRY_TASK"
        static let openBoardAction = "OPEN_TASK_BOARD"
    }

    private enum GatewayNotification {
        static let restoreFailureCategory = "LOCAL_PROXY_RESTORE_FAILURE"
        static let openGatewaySettingsAction = "OPEN_GATEWAY_SETTINGS"
    }

    private lazy var engine = AppEngine(settingsStore: SettingsStoreBridge.shared, gatewaySupervisor: gateway.supervisor)
    private lazy var cutover = CutoverOrchestrator.production(engine: engine, gateway: gateway.supervisor)
    private var startupTask: Task<Void, Never>?
    private var cutoverCommands: Task<Void, Never>?
    private var cutoverActive = false
    private var pinToggleTask: Task<Void, Never>?
    private var rankingTask: Task<Void, Never>?
    private let mutationLifecycle = EngineMutationLifecycleTracker()
    private var rankingCoalescer = RankingRequestCoalescer()
    private var preparingToTerminate: Bool { mutationLifecycle.preparingToTerminate }
    private weak var activeRosterView: MenuAccountRosterView?
    private var pendingMenuRebuild = false
    private var snapshotRefreshTask: Task<Void, Never>?
    private var snapshotRefreshCoalescer = SnapshotRefreshCoalescer()
    private var gatewayUsageAutoRefreshTracker = GatewayUsageAutoRefreshTracker()
    private var gatewayUsageAutoRefreshTask: Task<Void, Never>?
    private var manualUsageRefreshCount = 0
    private var cutoverPromptActive = false
    private var cutoverProgress: Task<Void, Never>?
    private var quitBlockedAlertVisible = false
    /// The engine owns the live store internally. This app-side handle uses the
    /// same default persistence path for settings-only writes until the engine
    /// exposes a dedicated usage-limit action. AccountStore serializes the
    /// write and the next engine snapshot picks it up through its external-state
    /// refresh.
    private let accountStore = AccountStore()
    private let alphaDelegationMCPManager = AlphaDelegationMCPManager()
    private var hasBundle: Bool { Bundle.main.bundleIdentifier != nil }
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let gateway = GatewayViewModel()
    private var latest = EngineSnapshot(accounts: [], activeAlias: nil, proxyURL: nil, strategy: .priority)
    private var settings = Settings.default
    private var gatewayActiveTracker = GatewayActiveAccountTracker()
    private var lastObservedGatewayServedCount = 0
    private var lastGatewayActivityRefreshAt: Date = .distantPast
    private var settingsViewModel: SettingsViewModel!
    private var settingsWindowController: SettingsWindowController?
    private var taskBoardViewModel: TaskBoardViewModel!
    private var taskBoardWindowController: TaskBoardWindowController?
    private var usageMonitorWindowController: UsageMonitorWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        DiagnosticsLog.shared.record(component: .app, operation: .lifecycle, outcome: .started)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath.circle", accessibilityDescription: "CodexSwap")
            button.image?.isTemplate = true
        }
        menu.delegate = self
        statusItem.menu = menu
        settingsViewModel = SettingsViewModel(
            snapshot: latest,
            settings: settings,
            actions: makeSettingsActions()
        )
        taskBoardViewModel = TaskBoardViewModel(
            snapshot: latest,
            settings: settings,
            actions: makeTaskBoardActions()
        )
        gateway.onRuntimeChange = { [weak self] in
            guard let self else { return }
            self.gatewayActiveTracker.observeGatewaySnapshot(self.gateway.snapshot)
            self.gatewayActiveTracker.notePinnedAlias(self.latest.stickyAlias)
            self.settingsViewModel?.update(snapshot: self.projectedSnapshotForSettings(), settings: self.settings)
            self.rebuildMenu()
            if self.latest.routingEngine == .gateway && !self.cutoverActive {
                self.scheduleGatewaySnapshotRefresh()
            }
        }
        gateway.onSignInChange = { [weak self] in
            guard let self, !self.preparingToTerminate else { return }
            self.rebuildMenu()
        }
        gateway.onCodexSignInWillStart = { [weak self] in
            guard let self else { return [] }
            return await self.engine.gatewayCodexCredentialNames()
        }
        gateway.onCodexSignInCompleted = { [weak self] previousNames in
            guard let self, !Task.isCancelled, !self.cutoverActive, !self.preparingToTerminate else { return }
            await self.engine.reconcileGatewayCodexSignIn(previousCredentialNames: previousNames)
            guard !Task.isCancelled, !self.cutoverActive, !self.preparingToTerminate else { return }
            await self.refreshSnapshot()
        }
        gateway.cutoverControls = GatewayViewModel.CutoverControls(
            refresh: { [weak self] in self?.refreshCutoverPlan() },
            apply: { [weak self] in self?.confirmCutoverApply() },
            rollback: { [weak self] confirm in self?.requestCutoverRollback(confirm: confirm) },
            retryLocalProxyRestore: { [weak self] in self?.retryLocalProxyRestore() },
            openDiagnostics: { [weak self] in self?.presentSettings(pane: .diagnostics) }
        )
        gateway.start(allowsGatewayStartup: cutover.allowsGatewayStartup())
        rebuildMenu()

        if hasBundle {
            do {
                _ = try ShimManager().migrateLegacyShimIfNeeded()
            } catch {
                DiagnosticsLog.shared.record(component: .app, operation: .configuration, outcome: .failed, level: .error, code: .io)
                notify(title: "CodexSwap", body: "The optional terminal shim could not be upgraded: \(error.localizedDescription)")
            }
            let notificationCenter = UNUserNotificationCenter.current()
            notificationCenter.delegate = self
            registerTaskNotificationCategories(on: notificationCenter)
            notificationCenter.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                if !granted {
                    DiagnosticsLog.shared.record(component: .notifications, operation: .configuration, outcome: .failed, level: .warning, code: .unauthorized)
                    FileHandle.standardError.write("[notify] notifications denied; menu-bar alerts will not be shown\n".data(using: .utf8)!)
                }
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        startupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.startupTask = nil }
            await self.engine.setEventHandler { [weak self] event in
                Task { @MainActor in self?.handle(event: event) }
            }
            do { try await self.engine.start() } catch {
                self.notify(title: "CodexSwap", body: "Failed to start proxy: \(error.localizedDescription)")
            }
            // Accept `swapd agent cutover` requests before the slower account
            // import and local-proxy restore so the CLI never waits out startup.
            self.startCutoverCommands()
            // `latest` is still the empty launch placeholder here; read the real
            // engine state first so gateway mode (no legacy store) is not mistaken
            // for an empty legacy roster and Settings still gets its snapshot.
            await self.refreshSnapshot()
            if !Task.isCancelled, !self.preparingToTerminate,
               self.latest.routingEngine == .legacy, self.latest.accounts.isEmpty {
                await self.engine.importAccounts()
            }
            if !Task.isCancelled, !self.preparingToTerminate {
                await self.refreshSettingsSnapshot()
            }
            if !Task.isCancelled, !self.preparingToTerminate, !self.cutoverActive {
                do {
                    try await self.cutover.restoreAppliedLocalProxy()
                    self.gateway.setLocalProxyRestoreError(nil)
                    self.rebuildMenu()
                } catch {
                    if !Task.isCancelled, !self.preparingToTerminate {
                        if let copy = CutoverPresentation.localProxyRestoreFailureCopy(for: error) {
                            self.gateway.setLocalProxyRestoreError(copy)
                            self.rebuildMenu()
                            self.notify(
                                title: "Embedded engine",
                                body: "The bundled local proxy could not be restored. Open Gateway settings to review the engine switch before retrying.",
                                category: GatewayNotification.restoreFailureCategory
                            )
                        } else {
                            self.gateway.setLocalProxyRestoreError(nil)
                            self.rebuildMenu()
                        }
                    }
                }
            }
            if !Task.isCancelled, !self.preparingToTerminate, !self.cutoverActive, !self.cutover.allowsGatewayStartup() {
                self.refreshCutoverPlan()
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !cutoverActive else {
            Task { @MainActor [weak self] in self?.presentQuitBlockedAlert() }
            return .terminateCancel
        }
        if preparingToTerminate { return .terminateLater }
        let pendingEngineOps = mutationLifecycle.beginTermination()
        startupTask?.cancel()
        pinToggleTask?.cancel()
        pinToggleTask = nil
        rankingTask?.cancel()
        rankingTask = nil
        rankingCoalescer.reset()
        gateway.cancelSignInForLifecycle()
        snapshotRefreshTask?.cancel()
        snapshotRefreshTask = nil
        snapshotRefreshCoalescer.reset()
        cancelGatewayUsageAutoRefresh(clearAttempts: false)
        Task { @MainActor [weak self] in
            guard let self else {
                sender.reply(toApplicationShouldTerminate: true)
                return
            }
            _ = await self.mutationLifecycle.settleQuit(
                pendingOps: pendingEngineOps,
                replyToTerminate: { shouldTerminate in
                    sender.reply(toApplicationShouldTerminate: shouldTerminate)
                },
                onCleanBeforeReply: {
                    self.cutoverCommands?.cancel()
                    await self.cutover.shutdownLocalProxyForTermination()
                },
                onTimedOutAfterRefusal: {
                    DiagnosticsLog.shared.record(
                        component: .app,
                        operation: .lifecycle,
                        outcome: .failed,
                        level: .error,
                        code: .timeout
                    )
                    self.showMenuActionError(
                        title: "Account update still finishing",
                        message: "An in-flight account update did not finish before the quit deadline. Wait a moment or refresh accounts, then try quitting again."
                    )
                },
                onFailedAfterRefusal: { errors in
                    DiagnosticsLog.shared.record(
                        component: .app,
                        operation: .lifecycle,
                        outcome: .failed,
                        level: .error
                    )
                    self.showMenuActionError(
                        title: "Account update needs attention before quitting",
                        message: errors.joined(separator: "\n")
                    )
                    Task { @MainActor [weak self] in
                        await self?.reconcileAuthoritativeStateAfterRecoveryFailure()
                    }
                }
            )
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        let gatewaySupervisor = gateway.prepareForQuit()
        let pendingEngineOps = mutationLifecycle.beginTermination()
        startupTask?.cancel()
        cutoverCommands?.cancel()
        cutoverProgress?.cancel()
        pinToggleTask?.cancel()
        pinToggleTask = nil
        rankingTask?.cancel()
        rankingTask = nil
        rankingCoalescer.reset()
        snapshotRefreshTask?.cancel()
        snapshotRefreshTask = nil
        snapshotRefreshCoalescer.reset()
        cancelGatewayUsageAutoRefresh(clearAttempts: false)
        DiagnosticsLog.shared.record(component: .app, operation: .lifecycle, outcome: .cancelled)
        // Detached: a main-actor Task could never run while the semaphore blocks the main thread.
        // Wait for any in-flight non-@MainActor engine rollback before stopping the gateway and local proxy.
        let sem = DispatchSemaphore(value: 0)
        Task.detached { [engine, gatewaySupervisor, cutover, pendingEngineOps] in
            let drainOutcome = await TerminationDrainCoordinator.awaitPendingOperations(
                pendingEngineOps,
                timeoutNanoseconds: 2_500_000_000
            )
            switch drainOutcome {
            case .clean:
                break
            case .timedOut:
                DiagnosticsLog.shared.record(
                    component: .app,
                    operation: .lifecycle,
                    outcome: .failed,
                    level: .error,
                    code: .timeout
                )
            case .failed:
                DiagnosticsLog.shared.record(
                    component: .app,
                    operation: .lifecycle,
                    outcome: .failed,
                    level: .error
                )
            }
            async let gatewayShutdown: Void = gatewaySupervisor.stop()
            async let localProxyShutdown: Void = cutover.shutdownLocalProxyForTermination()
            await engine.stop()
            await gatewayShutdown
            await localProxyShutdown
            sem.signal()
        }
        let shutdown = sem.wait(timeout: .now() + 5)
        DiagnosticsLog.shared.record(component: .app, operation: .lifecycle, outcome: shutdown == .success ? .succeeded : .failed, level: shutdown == .success ? .info : .error, code: shutdown == .success ? .none : .timeout)
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        if TaskBoardReopenPolicy.shouldShowBoard(hasVisibleWindows: flag) {
            showTaskBoard()
        }
        return true
    }

    // MARK: - Snapshot / events

    private func scheduleSnapshotRefresh() {
        guard !preparingToTerminate else { return }
        guard let generation = snapshotRefreshCoalescer.requestRefresh() else { return }
        snapshotRefreshTask = Task { @MainActor [weak self] in
            await self?.drainSnapshotRefreshes(generation: generation)
        }
    }

    private func refreshSnapshot() async {
        guard !preparingToTerminate else { return }
        scheduleSnapshotRefresh()
        while let task = snapshotRefreshTask {
            await task.value
            if !snapshotRefreshCoalescer.pending || preparingToTerminate || Task.isCancelled {
                break
            }
        }
    }

    private func drainSnapshotRefreshes(generation: UInt64) async {
        defer {
            if snapshotRefreshCoalescer.generation == generation {
                snapshotRefreshTask = nil
                snapshotRefreshCoalescer.finishDrain(generation: generation)
            }
        }
        while !Task.isCancelled, !preparingToTerminate, snapshotRefreshCoalescer.beginPass(generation: generation) {
            let currentSettings = await SettingsStoreBridge.current()
            guard !Task.isCancelled, !preparingToTerminate, snapshotRefreshCoalescer.generation == generation else { return }
            let currentSnapshot = await engine.snapshot()
            guard !Task.isCancelled, !preparingToTerminate, snapshotRefreshCoalescer.generation == generation else { return }
            settings = currentSettings
            latest = currentSnapshot
            publishSnapshot()
            if !snapshotRefreshCoalescer.finishPass(generation: generation) {
                break
            }
        }
    }

    private func refreshSnapshotAuthoritatively() async -> Bool {
        guard !preparingToTerminate, !cutoverActive, !Task.isCancelled else { return false }
        let currentSettings = await SettingsStoreBridge.current()
        guard !preparingToTerminate, !cutoverActive, !Task.isCancelled else { return false }
        let currentSnapshot = await engine.snapshot()
        guard !preparingToTerminate, !cutoverActive, !Task.isCancelled else { return false }
        settings = currentSettings
        latest = currentSnapshot
        publishSnapshot()
        return true
    }

    private func refreshSettingsSnapshot() async {
        settings = await SettingsStoreBridge.current()
        latest = await engine.settingsSnapshot()
        publishSnapshot()
    }

    private func scheduleGatewaySnapshotRefresh() {
        guard latest.routingEngine == .gateway, !cutoverActive, !preparingToTerminate else { return }
        scheduleSnapshotRefresh()
    }

    private func startCutoverCommands() {
        guard !preparingToTerminate else { return }
        let command = CutoverCommand()
        cutoverCommands = Task { [weak self] in
            while !Task.isCancelled, let self {
                await command.receive { await self.runCutover($0) }
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch { return }
            }
        }
    }

    private func runCutover(
        _ operation: CutoverOperation,
        expectingLocalProxyAdoptionOnly: Bool = false,
        expectedApplyLocalProxyAdoption: Bool? = nil,
        expectedApplyConfirmation: CutoverOrchestrator.ApplyConfirmation? = nil
    ) async -> CutoverPlan {
        if operation == .plan {
            if cutoverActive, let progress = cutover.activeProgress() { return progress }
            let plan = await cutover.run(operation)
            if !cutoverActive {
                gateway.updateCutover(plan: plan)
                rebuildMenu()
            }
            return plan
        }
        if cutoverActive || preparingToTerminate { return .busy(operation) }
        cutoverActive = true
        gateway.setCutoverOperation(operation)
        rebuildMenu()
        if let pendingStartup = startupTask {
            await pendingStartup.value
        }
        if preparingToTerminate {
            cutoverActive = false
            gateway.setCutoverOperation(nil)
            rebuildMenu()
            return .busy(operation)
        }
        let pendingSnapshot = snapshotRefreshTask
        pendingSnapshot?.cancel()
        snapshotRefreshTask = nil
        snapshotRefreshCoalescer.reset()
        let pendingAutoRefresh = gatewayUsageAutoRefreshTask
        cancelGatewayUsageAutoRefresh(clearAttempts: true)
        let pendingPin = pinToggleTask
        pendingPin?.cancel()
        let pendingRanking = rankingTask
        pendingRanking?.cancel()
        rankingTask = nil
        rankingCoalescer.reset()
        let pendingEngineOps = mutationLifecycle.cancelAndSnapshotForCutover()
        await gateway.pauseForCutover()
        await pendingSnapshot?.value
        await pendingAutoRefresh?.value
        await pendingPin?.value
        await pendingRanking?.value
        let blockingErrors = await mutationLifecycle.drainAndCheckCutoverPrecondition(pendingOps: pendingEngineOps)
        if !blockingErrors.isEmpty {
            cutoverActive = false
            gateway.setCutoverOperation(nil)
            gateway.reloadAfterCutover(allowsGatewayStartup: cutover.allowsGatewayStartup())
            await reconcileAuthoritativeStateAfterRecoveryFailure()
            rebuildMenu()
            showMenuActionError(
                title: "Resolve account update before switching engines",
                message: blockingErrors.joined(separator: "\n")
            )
            return .busy(operation)
        }
        cutoverProgress = startCutoverProgressUpdates()
        let result = await cutover.run(
            operation,
            expectingLocalProxyAdoptionOnly: expectingLocalProxyAdoptionOnly,
            expectedApplyLocalProxyAdoption: expectedApplyLocalProxyAdoption,
            expectedApplyConfirmation: expectedApplyConfirmation
        )
        cutoverProgress?.cancel()
        cutoverProgress = nil
        cutoverActive = false
        gateway.setCutoverOperation(nil)
        gateway.updateCutover(plan: result)
        gateway.reloadAfterCutover(
            allowsGatewayStartup: cutover.allowsGatewayStartup(),
            clearLocalProxyRestoreError: CutoverPresentation.shouldClearLocalProxyRestoreError(after: result)
        )
        await refreshSnapshot()
        return result
    }

    /// The orchestrator journals each step; reading active progress directly from the
    /// journal gives live step updates without running `prepare()` or writing logs.
    private func startCutoverProgressUpdates() -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
                guard let self, self.cutoverActive else { return }
                guard let plan = self.cutover.activeProgress() else { continue }
                guard !Task.isCancelled, self.cutoverActive else { return }
                self.gateway.updateCutover(plan: plan)
            }
        }
    }

    private func retryLocalProxyRestore() {
        guard !cutoverActive, !preparingToTerminate, !gateway.retryingLocalProxyRestore else { return }
        gateway.setRetryingLocalProxyRestore(true)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.gateway.setRetryingLocalProxyRestore(false) }
            guard !self.cutoverActive, !self.preparingToTerminate else { return }
            do {
                try await self.cutover.restoreAppliedLocalProxy()
                self.gateway.setLocalProxyRestoreError(nil)
                self.rebuildMenu()
            } catch {
                guard !Task.isCancelled, !self.preparingToTerminate else { return }
                if let copy = CutoverPresentation.localProxyRestoreFailureCopy(for: error) {
                    self.gateway.setLocalProxyRestoreError(copy)
                    self.rebuildMenu()
                } else {
                    self.gateway.setLocalProxyRestoreError(nil)
                    self.refreshCutoverPlan()
                }
            }
        }
    }

    private func refreshCutoverPlan() {
        guard !cutoverActive else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let plan = await self.cutover.run(.plan)
            guard !self.cutoverActive else { return }
            self.gateway.updateCutover(plan: plan)
            self.rebuildMenu()
        }
    }

    @objc private func showEngineManagement() {
        presentSettings(pane: .gateway)
        refreshCutoverPlan()
    }

    /// Every path ends in visible feedback: a sheet on Settings when possible,
    /// otherwise an app-modal alert.
    private func presentCutoverAlert(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        if let window = settingsWindowController?.window, window.isVisible, window.attachedSheet == nil {
            return await alert.beginSheetModal(for: window)
        }
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }

    private func presentCutoverInfo(title: String, message: String) async {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        _ = await presentCutoverAlert(alert)
    }

    private static func secondaryAccessory(title: String, body: String, monospaced: Bool) -> NSView {
        let field = NSTextField(wrappingLabelWithString: "\(title)\n\(body)")
        field.isSelectable = true
        field.font = monospaced
            ? NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            : NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        field.textColor = .secondaryLabelColor
        field.preferredMaxLayoutWidth = 320
        field.frame = NSRect(x: 0, y: 0, width: 320, height: ceil(field.fittingSize.height))
        return field
    }

    private func presentCutoverOutcome(_ result: CutoverPlan) async -> Bool {
        let outcome = CutoverPresentation.outcome(for: result)
        let alert = NSAlert()
        alert.alertStyle = outcome.succeeded ? .informational : .warning
        alert.messageText = outcome.title
        alert.informativeText = outcome.message
        alert.accessoryView = Self.secondaryAccessory(title: "Technical details", body: outcome.details, monospaced: true)
        alert.addButton(withTitle: "OK")
        let canRetryRollback = result.status == .rollbackFailed || result.status == .rollingBack
        if canRetryRollback { alert.addButton(withTitle: "Retry Rollback") }
        if !outcome.succeeded { alert.addButton(withTitle: "Open Diagnostics") }
        let response = await presentCutoverAlert(alert)
        switch response {
        case .alertSecondButtonReturn where canRetryRollback:
            return true
        case .alertSecondButtonReturn, .alertThirdButtonReturn:
            presentSettings(pane: .diagnostics)
            return false
        default:
            return false
        }
    }

    private func runCutoverWithOutcome(
        _ initialOperation: CutoverOperation,
        expectingLocalProxyAdoptionOnly: Bool = false,
        expectedApplyLocalProxyAdoption: Bool? = nil,
        expectedApplyConfirmation: CutoverOrchestrator.ApplyConfirmation? = nil
    ) async {
        var operation: CutoverOperation? = initialOperation
        var localProxyAdoptionOnly = expectingLocalProxyAdoptionOnly || expectedApplyLocalProxyAdoption == true
        while let current = operation {
            let result = await runCutover(
                current,
                expectingLocalProxyAdoptionOnly: current == .rollback && localProxyAdoptionOnly,
                expectedApplyLocalProxyAdoption: current == .apply ? expectedApplyLocalProxyAdoption : nil,
                expectedApplyConfirmation: current == .apply ? expectedApplyConfirmation : nil
            )
            if await presentCutoverOutcome(result) {
                operation = .rollback
                localProxyAdoptionOnly = localProxyAdoptionOnly || CutoverPresentation.isActiveLocalProxyAdoption(result)
            } else {
                operation = nil
            }
        }
    }

    private func confirmCutoverApply() {
        presentSettings(pane: .gateway)
        guard !cutoverPromptActive else { return }
        cutoverPromptActive = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.cutoverPromptActive = false }
            guard !self.cutoverActive else {
                await self.presentCutoverInfo(
                    title: "An engine switch is already running",
                    message: "\(CutoverPresentation.switchingLockReason) Progress is shown in Settings › Gateway."
                )
                return
            }
            let (plan, confirmation) = await self.cutover.planApplyConfirmation()
            guard !self.cutoverActive else { return }
            self.gateway.updateCutover(plan: plan)
            self.rebuildMenu()
            switch plan.status {
            case .applied:
                await self.presentCutoverInfo(
                    title: "The embedded engine is already active",
                    message: "Codex already routes through the embedded engine. To go back, use Roll Back to Legacy Routing in Settings › Gateway."
                )
                return
            case .rollingBack, .rollbackFailed:
                if await self.presentCutoverOutcome(plan) {
                    await self.runCutoverWithOutcome(
                        .rollback,
                        expectingLocalProxyAdoptionOnly: CutoverPresentation.isActiveLocalProxyAdoption(plan)
                    )
                }
                return
            case .planned, .rolledBack, .applying:
                break
            }
            if plan.status != .applying, plan.failureCode != nil {
                if await self.presentCutoverOutcome(plan) {
                    await self.runCutoverWithOutcome(
                        .rollback,
                        expectingLocalProxyAdoptionOnly: CutoverPresentation.isActiveLocalProxyAdoption(plan)
                    )
                }
                return
            }
            if plan.status != .applying, let reason = CutoverPresentation.blockedReason(for: plan) {
                await self.presentCutoverInfo(title: "Resolve accounts before switching", message: reason)
                return
            }
            guard let confirmation else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = CutoverPresentation.applyConfirmationTitle(for: plan)
            alert.informativeText = CutoverPresentation.applyConfirmationMessage(plan)
            if !plan.steps.isEmpty {
                alert.accessoryView = Self.secondaryAccessory(
                    title: "What happens", body: CutoverPresentation.stepsList(plan), monospaced: false
                )
            }
            let cancel = alert.addButton(withTitle: "Cancel")
            cancel.keyEquivalent = "\u{1b}"
            let confirm = alert.addButton(withTitle: CutoverPresentation.applyConfirmationButtonTitle(for: plan))
            confirm.keyEquivalent = ""
            confirm.hasDestructiveAction = true
            guard await self.presentCutoverAlert(alert) == .alertSecondButtonReturn else { return }
            await self.runCutoverWithOutcome(
                .apply,
                expectedApplyLocalProxyAdoption: CutoverPresentation.isLocalProxyAdoption(plan),
                expectedApplyConfirmation: confirmation
            )
        }
    }

    private func requestCutoverRollback(confirm: Bool) {
        presentSettings(pane: .gateway)
        guard !cutoverPromptActive else { return }
        cutoverPromptActive = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.cutoverPromptActive = false }
            guard !self.cutoverActive else {
                await self.presentCutoverInfo(
                    title: "An engine switch is already running",
                    message: "\(CutoverPresentation.switchingLockReason) Progress is shown in Settings › Gateway."
                )
                return
            }
            let plan = self.gateway.cutoverPlan
            let expectingLocalProxyAdoptionOnly = plan.map(CutoverPresentation.isActiveLocalProxyAdoption) == true
            if confirm {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = CutoverPresentation.rollbackConfirmationTitle(for: plan)
                alert.informativeText = CutoverPresentation.rollbackConfirmationMessage(for: plan)
                let cancel = alert.addButton(withTitle: "Cancel")
                cancel.keyEquivalent = "\u{1b}"
                let rollBack = alert.addButton(withTitle: "Roll Back")
                rollBack.keyEquivalent = ""
                rollBack.hasDestructiveAction = true
                guard await self.presentCutoverAlert(alert) == .alertSecondButtonReturn else { return }
            }
            await self.runCutoverWithOutcome(
                .rollback,
                expectingLocalProxyAdoptionOnly: expectingLocalProxyAdoptionOnly
            )
        }
    }

    private func presentQuitBlockedAlert() {
        guard cutoverActive, !quitBlockedAlertVisible else { return }
        quitBlockedAlertVisible = true
        defer { quitBlockedAlertVisible = false }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "CodexSwap can't quit while the engine switch runs"
        alert.informativeText = "Quitting now could leave Codex routing half-switched. Quit again after the switch finishes or rolls back; progress is shown in Settings › Gateway."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Show Progress")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn { presentSettings(pane: .gateway) }
    }

    private func resolvedGatewayActiveAccount(now: Date = Date()) -> GatewayActiveAccountSelection {
        guard latest.routingEngine == .gateway else {
            return GatewayActiveAccountSelection(alias: nil, source: nil)
        }
        let activeAccounts = AccountArchiveMenuPresentation.activeAccounts(from: latest.accounts)
        return gatewayActiveTracker.resolve(
            roster: activeAccounts,
            gatewaySnapshot: gateway.snapshot,
            pinnedAlias: latest.stickyAlias,
            now: now
        )
    }

    private func projectedSnapshotForSettings() -> EngineSnapshot {
        guard latest.routingEngine == .gateway else { return latest }
        return latest.withActiveAlias(resolvedGatewayActiveAccount().alias)
    }

    private func refreshGatewayAccountsForActivityIfNeeded(now: Date = Date()) {
        guard latest.routingEngine == .gateway,
              !cutoverActive,
              !preparingToTerminate,
              now.timeIntervalSince(lastGatewayActivityRefreshAt) >= 2.0 else {
            return
        }
        lastGatewayActivityRefreshAt = now
        gateway.refreshGatewayAccounts()
    }

    private func publishSnapshot() {
        gatewayActiveTracker.notePinnedAlias(latest.stickyAlias)
        if latest.routingEngine == .gateway, latest.servedCount > lastObservedGatewayServedCount {
            lastObservedGatewayServedCount = latest.servedCount
            refreshGatewayAccountsForActivityIfNeeded()
        }
        settingsViewModel?.update(snapshot: projectedSnapshotForSettings(), settings: settings)
        taskBoardViewModel?.update(snapshot: latest, settings: settings)
        rebuildMenu()
        scheduleGatewayUsageAutoRefreshIfNeeded()
    }

    @discardableResult
    private func cancelGatewayUsageAutoRefresh(clearAttempts: Bool) -> UInt64 {
        if clearAttempts {
            gatewayUsageAutoRefreshTracker.reset()
        } else {
            _ = gatewayUsageAutoRefreshTracker.beginManualRefresh()
        }
        gatewayUsageAutoRefreshTask?.cancel()
        gatewayUsageAutoRefreshTask = nil
        return gatewayUsageAutoRefreshTracker.generation
    }

    private func scheduleGatewayUsageAutoRefreshIfNeeded() {
        guard !preparingToTerminate else { return }
        guard let batch = gatewayUsageAutoRefreshTracker.nextBatch(
            accounts: latest.accounts,
            isGatewayMode: latest.routingEngine == .gateway,
            isCutoverActive: cutoverActive,
            isGatewayReachable: gateway.snapshot.status == .reachable,
            isTaskInFlight: gatewayUsageAutoRefreshTask != nil || manualUsageRefreshCount > 0
        ) else {
            if latest.routingEngine != .gateway || cutoverActive {
                gatewayUsageAutoRefreshTask?.cancel()
                gatewayUsageAutoRefreshTask = nil
            }
            return
        }
        gatewayUsageAutoRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.engine.refreshUsage(aliases: batch.aliases)
            let isCurrent = self.gatewayUsageAutoRefreshTracker.generation == batch.generation
            if isCurrent {
                self.gatewayUsageAutoRefreshTask = nil
            }
            if Task.isCancelled {
                self.gatewayUsageAutoRefreshTracker.revertCancelled(
                    accountIDs: batch.accountIDs,
                    generation: batch.generation
                )
                return
            }
            guard isCurrent, !self.cutoverActive, !self.preparingToTerminate else { return }
            await self.refreshSnapshot()
        }
    }

    private func handle(event: AppEvent) {
        switch event {
        case let .rotated(from, to, limit, resetAt):
            if settings.notifyOnRotate {
                let resetCaption = UsageResetPresentation().appCaption(
                    windowSeconds: Self.quotaWindowSeconds(for: limit),
                    resetAt: resetAt
                )
                let when = resetCaption.map { " (\($0))" } ?? ""
                notify(title: "Switched account", body: "\(from) hit \(limit) limit → now using \(to)\(when)")
            }
        case let .exhausted(limit):
            if settings.notifyOnExhausted {
                notify(title: "All accounts limited", body: "Every account is out on \(limit). Codex will error until one resets.")
            }
        case let .needsLogin(alias):
            // The engine dedupes to one event per logged-out episode; this gate lets the
            // user silence even that single reminder.
            if settings.notifyOnNeedsLogin {
                notify(title: "Account needs authentication", body: "\(alias) requires authentication attention. Open its owning login source, then rescan accounts.")
            }
        case let .windowReset(alias):
            if settings.notifyOnWindowReset {
                notify(title: "Quota reset", body: "\(alias) is back in rotation.")
            }
        case let .taskStarted(id, title, account):
            if settings.notifyOnTaskEvents {
                let body = account.map { "\(title) · \($0)" } ?? title
                notify(title: "Task started", body: body, taskID: id)
            }
        case let .taskCompleted(id, title):
            if settings.notifyOnTaskEvents {
                notify(
                    title: "Task completed",
                    body: title,
                    category: TaskNotification.completionCategory,
                    taskID: id
                )
            }
        case let .taskCycleCompleted(id, title):
            if settings.notifyOnTaskEvents {
                notify(
                    title: "Improvement cycle completed",
                    body: "\(title) — re-queued for the next window",
                    category: TaskNotification.completionCategory,
                    taskID: id
                )
            }
        case let .taskPausedQuota(id, title):
            if settings.notifyOnTaskEvents {
                notify(
                    title: "Task waiting for quota",
                    body: title,
                    category: TaskNotification.quotaCategory,
                    taskID: id
                )
            }
        case let .taskFailed(id, title, _):
            if settings.notifyOnTaskEvents {
                notify(
                    title: "Task failed",
                    body: title,
                    category: TaskNotification.failureCategory,
                    taskID: id
                )
            }
        case .refreshed, .snapshotChanged:
            break
        }
        scheduleSnapshotRefresh()
    }

    // MARK: - Alpha review delegation

    private func refreshAlphaDelegationMCP() {
        guard let viewModel = settingsViewModel,
              let generation = viewModel.beginAlphaDelegationMCPRefresh() else { return }

        Task { @MainActor [weak self] in
            guard let self, let viewModel = self.settingsViewModel else { return }
            let status = await self.alphaDelegationMCPManager.status()
            _ = viewModel.applyAlphaDelegationMCPStatus(status, generation: generation)
        }
    }

    private func copyAlphaDelegationMCPSetup() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let guidance = await self.alphaDelegationMCPManager.installGuidance() else {
                presentMessage("Setup guidance was not copied because the Alpha registration status changed. Refresh and verify the reserved name first.")
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(guidance, forType: .string)
            presentMessage("Manual Alpha review setup guidance copied. Verify codexswap_alpha is unused before running the command.")
        }
    }

    // MARK: - Menu

    private func rebuildMenu() {
        updateStatusIcon()
        if activeRosterView?.isTrackingPointer == true {
            pendingMenuRebuild = true
            return
        }
        pendingMenuRebuild = false
        activeRosterView = nil
        menu.removeAllItems()

        let statusTitle = menuStatusPresentation().summaryTitle
        let activeAccounts = AccountArchiveMenuPresentation.activeAccounts(from: latest.accounts)
        let archivedAccounts = latest.accounts.filter(\.isArchived)
        let activeAlias = latest.activeAlias.flatMap { alias in
            activeAccounts.contains(where: { $0.alias == alias }) ? alias : nil
        }
        let activeAliases = Set(activeAccounts.map(\.alias))
        let pool = UsageAnalytics.poolSummary(
            accounts: activeAccounts,
            drainingAliases: latest.drainingAliases.intersection(activeAliases)
        )
        var poolParts = [MenuAccountPresentation.poolCaption(pool)]
        if settings.smartSwitchEnabled, pool.drainingCount > 0 {
            poolParts.append("\(pool.drainingCount) draining by others")
        }
        let activeTasks = latest.tasks.filter { $0.archivedAt == nil }
        let runningCount = activeTasks.filter { latest.runningTaskIDs.contains($0.id) }.count
        let failedCount = activeTasks.filter { $0.phase == .failed }.count
        if runningCount > 0 { poolParts.append("\(runningCount) tasks running") }
        if failedCount > 0 { poolParts.append("\(failedCount) tasks failed") }
        let summary = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        let summaryView = MenuSummaryView(
            title: statusTitle,
            detail: poolParts.joined(separator: " · ")
        ).makeMenuView(width: 360)
        summary.view = summaryView
        menu.addItem(summary)
        let details = NSMenu()
        let embeddedRouting = latest.routingEngine == .gateway
        let selectionPresentation = AccountMenuSelectionPresentation.resolve(
            defaultAlias: activeAlias,
            lastRoutedAlias: latest.lastActivityAlias,
            accounts: latest.accounts
        )
        if embeddedRouting {
            for title in GatewayMenuPresentation.routingDetailsTitles(pinnedAlias: latest.stickyAlias) {
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.isEnabled = false
                details.addItem(item)
            }
        } else {
            let lastRouted = NSMenuItem(title: selectionPresentation.lastRoutedTitle, action: nil, keyEquivalent: "")
            lastRouted.isEnabled = false
            details.addItem(lastRouted)
            let defaultItem = NSMenuItem(title: selectionPresentation.defaultTitle, action: nil, keyEquivalent: "")
            defaultItem.isEnabled = false
            details.addItem(defaultItem)
            if let stickyAlias = latest.stickyAlias {
                let sticky = NSMenuItem(
                    title: "Sticky account: \(stickyAlias) · until quota error",
                    action: nil,
                    keyEquivalent: ""
                )
                sticky.isEnabled = false
                details.addItem(sticky)
            }
        }

        if !activeTasks.isEmpty {
            let runningTasks = activeTasks.filter { latest.runningTaskIDs.contains($0.id) }
            let waitingTasks = activeTasks.filter {
                ($0.column == .queued && $0.phase == .idle)
                    || ($0.column == .inProgress && ($0.phase == .pausedQuota || $0.phase == .retryWaiting))
            }
            let taskStatus = NSMenuItem(
                title: "Tasks: \(runningTasks.count) running",
                action: nil,
                keyEquivalent: ""
            )
            taskStatus.isEnabled = false
            details.addItem(taskStatus)

            for task in runningTasks
                .sorted(by: { $0.title.localizedStandardCompare($1.title) == .orderedAscending }) {
                let runningTask = NSMenuItem(title: runningTaskMenuTitle(task), action: nil, keyEquivalent: "")
                runningTask.isEnabled = false
                details.addItem(runningTask)
            }

            let resetAt = TaskBoardMenuStatus.nextQuotaReset(
                tasks: activeTasks,
                schedulingReasons: latest.schedulingReasons,
                accounts: activeAccounts,
                globalAliases: settings.automationAccounts,
                now: Date()
            )
            if !waitingTasks.isEmpty {
                let waitingTitle = resetAt.map {
                    "Waiting: \(waitingTasks.count) · next reset in \(Self.countdown(to: $0))"
                } ?? "Waiting: \(waitingTasks.count)"
                let waiting = NSMenuItem(
                    title: waitingTitle,
                    action: nil,
                    keyEquivalent: ""
                )
                waiting.isEnabled = false
                details.addItem(waiting)
            }
            if failedCount > 0 {
                let failed = NSMenuItem(title: "Failed: \(failedCount)", action: nil, keyEquivalent: "")
                failed.isEnabled = false
                details.addItem(failed)
            }
        }

        menu.addItem(.separator())

        if activeAccounts.isEmpty {
            let emptyTitle = embeddedRouting
                ? "No accounts — add one under Providers below"
                : "No accounts — open Settings to add one"
            let empty = NSMenuItem(title: emptyTitle, action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }

        // Rank display order everywhere: priority desc, alias asc for stable ties.
        let rankedAccounts = activeAccounts.sorted {
            $0.priority == $1.priority
                ? $0.alias.localizedCaseInsensitiveCompare($1.alias) == .orderedAscending
                : $0.priority > $1.priority
        }
        // Routing-disabled accounts stay out of the rotation list; they get their own submenu.
        let activeRoster = rankedAccounts.filter(\.routingEnabled)
        let pausedRoster = rankedAccounts.filter { !$0.routingEnabled }
        let rosterPolicy = GatewayMenuPresentation.rosterPolicy(
            engine: latest.routingEngine,
            cutoverActive: cutoverActive,
            cutoverSettingsLocked: gateway.cutoverSettingsLocked,
            cutoverLockReason: gateway.cutoverLockReason,
            gatewaySnapshot: gateway.snapshot,
            gatewayPhase: gateway.runtime.phase
        )
        if embeddedRouting, !activeRoster.isEmpty {
            let caption = NSMenuItem(
                title: rosterPolicy.caption,
                action: nil,
                keyEquivalent: ""
            )
            caption.isEnabled = false
            menu.addItem(caption)
        }
        if !activeRoster.isEmpty {
            let allowsReorder = rosterPolicy.isEnabled
                && activeRoster.count > 1
                && (!embeddedRouting || !gateway.accountOperationInFlight)
            let now = Date()
            let gatewayActive = embeddedRouting
                ? gatewayActiveTracker.resolve(
                    roster: activeRoster,
                    gatewaySnapshot: gateway.snapshot,
                    pinnedAlias: latest.stickyAlias,
                    now: now
                )
                : GatewayActiveAccountSelection(alias: nil, source: nil)
            let rosterItems: [MenuRosterItem] = activeRoster.enumerated().map { index, acc in
                let isRowPinned = acc.alias == latest.stickyAlias
                let isRowActive = embeddedRouting
                    ? (acc.alias == gatewayActive.alias)
                    : (acc.alias == selectionPresentation.displayedAlias)
                let (displayAlias, planLabel) = MenuAccountPresentation.displayAliasAndPlanBadge(
                    alias: acc.alias,
                    planType: acc.planType
                )
                let rowSelectionLabel: String
                if embeddedRouting {
                    rowSelectionLabel = isRowActive ? gatewayActive.menuSelectionLabel : "Unpinned"
                } else {
                    rowSelectionLabel = acc.alias == latest.lastActivityAlias ? "Last routed" : "Default for new tasks"
                }
                let row = MenuAccountRow(
                    rank: index + 1,
                    alias: displayAlias,
                    isActive: isRowActive,
                    isSticky: isRowPinned,
                    isEnabled: rosterPolicy.isEnabled,
                    needsLogin: acc.needsLogin,
                    isDraining: activeAliases.contains(acc.alias) && latest.drainingAliases.contains(acc.alias),
                    cooldownUntil: acc.cooldownUntil(now: now),
                    windows: acc.usage,
                    costEstimate: acc.usageStats.flatMap {
                        UsageAnalytics.costAvailability($0) == .complete ? UsageAnalytics.estimatedCost($0) : nil
                    },
                    usageLimitSettings: acc.usageLimitSettings,
                    selectionLabel: rowSelectionLabel,
                    allowsSingleClick: !embeddedRouting,
                    disabledReason: rosterPolicy.disabledReason,
                    showDragHandle: allowsReorder,
                    planLabel: planLabel
                )
                return MenuRosterItem(alias: acc.alias, row: row)
            }
            let rosterView = MenuAccountRosterView(
                items: rosterItems,
                width: 360,
                isEnabled: rosterPolicy.isEnabled,
                allowsReorder: allowsReorder,
                onSelect: { [weak self] alias in
                    self?.activateAccount(alias)
                },
                onDoubleClick: { [weak self] alias in
                    self?.togglePinnedAccountFromMenu(alias)
                },
                onReorder: { [weak self] orderedAliases in
                    self?.applyRanking(orderedAliases, fromMenu: true)
                }
            )
            rosterView.onDragStateChanged = { [weak self] dragging in
                guard let self, !dragging, self.pendingMenuRebuild else { return }
                self.rebuildMenu()
            }
            rosterView.onPointerTrackingEnded = { [weak self] in
                guard let self, self.pendingMenuRebuild else { return }
                self.rebuildMenu()
            }
            activeRosterView = rosterView
            let rosterItem = NSMenuItem(title: "Accounts", action: nil, keyEquivalent: "")
            rosterItem.view = rosterView
            rosterItem.isEnabled = rosterPolicy.isEnabled
            menu.addItem(rosterItem)
        }

        if !pausedRoster.isEmpty {
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for acc in pausedRoster {
                let entry = NSMenuItem(
                    title: "Enable Routing — \(acc.alias)",
                    action: #selector(enableRoutingFromMenu(_:)),
                    keyEquivalent: ""
                )
                entry.target = self
                entry.representedObject = acc.alias
                entry.isEnabled = rosterPolicy.isEnabled
                entry.toolTip = rosterPolicy.disabledReason
                submenu.addItem(entry)
            }
            let pausedItem = NSMenuItem(
                title: "Paused Accounts (\(pausedRoster.count))",
                action: nil,
                keyEquivalent: ""
            )
            pausedItem.submenu = submenu
            menu.addItem(pausedItem)
        }

        if let archivedTitle = AccountArchiveMenuPresentation.archivedTitle(count: archivedAccounts.count) {
            addAction(archivedTitle, #selector(showArchivedAccounts))
        }

        menu.addItem(.separator())
        GatewayMenuPresentation(
            gateway.snapshot,
            phase: gateway.runtime.phase,
            engine: latest.routingEngine,
            settingsLocked: gateway.cutoverSettingsLocked
        ).append(to: menu, model: gateway) { [weak self] action in
            self?.performProvidersRecovery(action)
        }
        let engineItem = NSMenuItem(
            title: CutoverPresentation.engineMenuTitle(engine: latest.routingEngine, cutoverActive: cutoverActive),
            action: cutoverActive ? nil : #selector(showEngineManagement),
            keyEquivalent: ""
        )
        engineItem.target = self
        engineItem.isEnabled = !cutoverActive
        if cutoverActive { engineItem.toolTip = CutoverPresentation.switchingLockReason }
        menu.addItem(engineItem)
        menu.addItem(.separator())
        let detailsItem = NSMenuItem(title: "Routing & Task Details", action: nil, keyEquivalent: "")
        detailsItem.submenu = details
        menu.addItem(detailsItem)
        addAction("Refresh Usage", #selector(refreshUsage))
        let warmTitle = latest.warmupInProgress ? "Warming Quota Windows…" : "Warm Quota Windows…"
        let warm = NSMenuItem(title: warmTitle, action: #selector(warmAllAccountsNow), keyEquivalent: "")
        warm.target = self
        warm.isEnabled = !latest.warmupInProgress
        menu.addItem(warm)
        menu.addItem(.separator())
        addAction("Usage Monitor…", #selector(showUsageMonitor))
        addAction("Diagnostics…", #selector(showDiagnostics))
        let taskBoard = NSMenuItem(title: "Task Board…", action: #selector(showTaskBoard), keyEquivalent: "t")
        taskBoard.target = self
        taskBoard.keyEquivalentModifierMask = [.command]
        menu.addItem(taskBoard)
        let preferences = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        preferences.target = self
        preferences.keyEquivalentModifierMask = [.command]
        menu.addItem(preferences)
        let quitItem = NSMenuItem(title: "Quit CodexSwap", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        quitItem.keyEquivalentModifierMask = [.command]
        menu.addItem(quitItem)
        MenuAccountPresentation.synchronizeCustomViewWidths(in: menu)
    }

    private func performProvidersRecovery(_ action: ProvidersRecoveryAction) {
        switch action {
        case .restartGateway:
            guard !gateway.cutoverSettingsLocked else {
                presentSettings(pane: .gateway)
                return
            }
            gateway.restart()
        case .openGatewaySettings:
            presentSettings(pane: .gateway)
        case .diagnostics:
            presentSettings(pane: .diagnostics)
        }
    }

    private func label(for acc: Account) -> String {
        var parts = [acc.alias]
        let u = acc.usage.map { "\($0.label) \($0.usedPercent)%" }.joined(separator: " · ")
        if !u.isEmpty { parts.append(u) }
        if let cd = acc.cooldownUntil(now: Date()) { parts.append("limited→\(Self.shortTime(cd))") }
        if acc.needsLogin { parts.append("NEEDS-LOGIN") }
        return parts.joined(separator: "  ")
    }

    private func addAction(_ title: String, _ action: Selector) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }

    private func runningTaskMenuTitle(_ task: AutomationTask) -> String {
        let title = String(task.title.prefix(54))
        if let progress = task.planProgress {
            return "↳ \(title) · \(progress.done)/\(progress.total)"
        }
        if let run = task.runs.last, let done = run.planDone, let total = run.planTotal {
            return "↳ \(title) · \(done)/\(total)"
        }
        return "↳ \(title) · working"
    }

    private func makeSettingsActions() -> SettingsActions {
        SettingsActions(
            setRouting: { [weak self] enabled in self?.setAutomaticRouting(enabled) },
            repairRouting: { [weak self] in self?.repairAutomaticRouting() },
            setLaunchAtLogin: { [weak self] enabled in self?.setLaunchAtLogin(enabled) },
            setStrategy: { [weak self] strategy in self?.changeStrategy(strategy) },
            switchAccount: { [weak self] alias in self?.activateAccount(alias) },
            restoreAccount: { [weak self] alias in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    _ = await self.engine.restoreAccount(alias: alias)
                    await self.refreshSnapshot()
                }
            },
            setPriority: { [weak self] alias, priority in self?.changePriority(alias, priority: priority) },
            reorderRank: { [weak self] alias, toIndex in
                self?.reorderRank(alias, toIndex: toIndex)
            },
            applyRanking: { [weak self] order in
                self?.applyRanking(order, fromMenu: false)
            },
            setAccountRouting: { [weak self] alias, enabled in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let expectedEngine = self.latest.routingEngine
                    if expectedEngine == .gateway {
                        guard !self.cutoverActive,
                              self.gateway.canEditRouting,
                              self.gateway.snapshot.status == .reachable,
                              !self.gateway.accountOperationInFlight else { return }
                    }
                    let errorMessage = await self.engine.setAccountRouting(
                        alias,
                        enabled: enabled,
                        expectedEngine: expectedEngine
                    )
                    await self.refreshSnapshot()
                    if expectedEngine == .gateway || self.latest.routingEngine == .gateway {
                        self.gateway.refreshGatewayAccounts()
                    }
                    if let errorMessage {
                        self.presentMessage("Could not update routing for \(alias): \(errorMessage)")
                    }
                }
            },
            setUsageLimitSettings: { [weak self] alias, usageLimitSettings in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard await self.accountStore.setUsageLimitSettings(alias, settings: usageLimitSettings) != nil else {
                        self.presentMessage("Could not update usage limits for \(alias).")
                        return
                    }
                    await self.refreshSnapshot()
                }
            },
            setAutomaticResetProtection: { [weak self] alias, protected in
                self?.updateSettings {
                    var aliases = Set($0.autoResetProtectedAccounts)
                    if protected { aliases.insert(alias) } else { aliases.remove(alias) }
                    $0.autoResetProtectedAccounts = aliases.sorted()
                }
            },
            useResetCredit: { [weak self] alias, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let result = await self.engine.resetQuota(alias: alias, trigger: .manual)
                    self.settingsViewModel.showMessage(ManualResetOutcomePresentation.message(for: result, alias: alias))
                    await self.refreshSnapshot()
                }
            },
            archiveAccount: { [weak self] alias in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    _ = await self.engine.archiveAccount(alias: alias, confirmed: true)
                    await self.refreshSnapshot()
                }
            },
            removeAccount: { [weak self] alias in self?.removeStandaloneAccount(alias) },
            importAccounts: { [weak self] in self?.rescanAccounts() },
            openCodexBar: { [weak self] in self?.openCodexBarForAccount() },
            addStandaloneAccount: { [weak self] in self?.addStandaloneAccount() },
            setAutomaticWarmup: { [weak self] enabled in self?.setAutomaticWarmup(enabled) },
            setAutomaticReset: { [weak self] enabled in self?.updateSettings { $0.automaticallyResetExhaustedAccounts = enabled } },
            setAutomaticExpiryReset: { [weak self] enabled in self?.updateSettings { $0.automaticallyResetExpiringCredits = enabled } },
            setInteractiveExhaustionPolicy: { [weak self] policy in self?.updateSettings { $0.interactiveExhaustionPolicy = policy } },
            setTaskBoardExhaustionPolicy: { [weak self] policy in self?.updateSettings { $0.taskBoardExhaustionPolicy = policy } },
            setWarmupExcludedAccounts: { [weak self] aliases in
                self?.updateSettings { $0.warmupExcludedAccounts = Array(Set(aliases)).sorted() }
            },
            warmAllAccounts: { [weak self] in self?.requestWarmAllAccounts() },
            setNotifyOnRotate: { [weak self] enabled in self?.updateSettings { $0.notifyOnRotate = enabled } },
            setNotifyOnExhausted: { [weak self] enabled in self?.updateSettings { $0.notifyOnExhausted = enabled } },
            setNotifyOnWindowReset: { [weak self] enabled in self?.updateSettings { $0.notifyOnWindowReset = enabled } },
            setNotifyOnNeedsLogin: { [weak self] enabled in self?.updateSettings { $0.notifyOnNeedsLogin = enabled } },
            setSmartSwitch: { [weak self] enabled in self?.updateSettings { $0.smartSwitchEnabled = enabled } },
            setMetadataTelemetry: { [weak self] enabled in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.engine.setMetadataTelemetryEnabled(enabled)
                    await self.refreshSnapshot()
                }
            },
            setAutomationEnabled: { [weak self] enabled in self?.updateSettings { $0.automationEnabled = enabled } },
            setAutomationAccounts: { [weak self] aliases in self?.updateSettings { $0.automationAccounts = Array(Set(aliases)).sorted() } },
            setNotifyOnTaskEvents: { [weak self] enabled in self?.updateSettings { $0.notifyOnTaskEvents = enabled } },
            setAutomationConsumeBankedWindow: { [weak self] enabled in
                self?.updateSettings { $0.automationConsumeBankedWindow = enabled }
            },
            setAutomationMaxConcurrent: { [weak self] value in
                self?.updateSettings { $0.automationMaxConcurrent = max(1, min(4, value)) }
            },
            refreshAlphaDelegationMCP: { [weak self] in self?.refreshAlphaDelegationMCP() },
            copyAlphaDelegationMCPSetup: { [weak self] in self?.copyAlphaDelegationMCPSetup() },
            installShim: { [weak self] in self?.setShimInstalled(true) },
            uninstallShim: { [weak self] in self?.setShimInstalled(false) }
        )
    }

    private func makeTaskBoardActions() -> TaskBoardActions {
        TaskBoardActions(
            addTask: { [weak self] task in
                guard let self else { return }
                Task { await self.engine.addTask(task); await self.refreshSnapshot() }
            },
            updateTask: { [weak self] task in
                guard let self else { return }
                Task { await self.engine.updateTask(task); await self.refreshSnapshot() }
            },
            deleteTask: { [weak self] id in
                guard let self else { return }
                Task { await self.engine.removeTask(id: id); await self.refreshSnapshot() }
            },
            archiveTask: { [weak self] id in
                guard let self else { return }
                Task { await self.engine.archiveTask(id: id); await self.refreshSnapshot() }
            },
            archiveAllDone: { [weak self] in
                guard let self else { return }
                Task { await self.engine.archiveAllDone(); await self.refreshSnapshot() }
            },
            restoreTask: { [weak self] id in
                guard let self else { return }
                Task { await self.engine.restoreTask(id: id); await self.refreshSnapshot() }
            },
            duplicateTask: { [weak self] id in
                guard let self else { return }
                Task { await self.engine.duplicateTask(id: id); await self.refreshSnapshot() }
            },
            moveTask: { [weak self] id, column, index in
                guard let self else { return }
                Task { await self.engine.moveTask(id: id, to: column, index: index); await self.refreshSnapshot() }
            },
            runNow: { [weak self] id in
                guard let self else { return .blocked(reason: "Task board closed") }
                let result = await self.engine.runTaskNow(id: id)
                await self.refreshSnapshot()
                return result
            },
            runNowAt: { [weak self] id, index in
                guard let self else { return .blocked(reason: "Task board closed") }
                let result = await self.engine.runTaskNow(id: id, inProgressIndex: index)
                await self.refreshSnapshot()
                return result
            },
            requeueTask: { [weak self] id in
                guard let self else { return }
                await self.engine.requeueTask(id: id)
                await self.refreshSnapshot()
            },
            stopTask: { [weak self] id in
                guard let self else { return }
                Task { await self.engine.stopTask(id: id); await self.refreshSnapshot() }
            },
            exportPrompt: { [weak self] id in
                guard let self else { return }
                Task { @MainActor in
                    if let text = await self.engine.exportPrompt(id: id) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        self.taskBoardViewModel.showMessage("Handoff prompt copied to clipboard.")
                    }
                    await self.refreshSnapshot()
                }
            },
            openAutomationLog: { [weak self] in
                self?.openAutomationLog()
            },
            openRunLog: { [weak self] id in
                self?.openLatestRunLog(taskID: id)
            },
            runLogURL: { [weak self] id, runNumber in
                guard let self else { return nil }
                return await self.engine.runLogURL(taskID: id, runNumber: runNumber)
            },
            planDocument: { [weak self] id in
                guard let self else { return nil }
                return await self.engine.planDocument(taskID: id)
            },
            setAutomationEnabled: { [weak self] enabled in
                self?.updateSettings { $0.automationEnabled = enabled }
            },
            setAutomationAccounts: { [weak self] aliases in
                self?.updateSettings { $0.automationAccounts = aliases }
            },
            setConsumeBanked: { [weak self] enabled in
                self?.updateSettings { $0.automationConsumeBankedWindow = enabled }
            },
            setMaxConcurrent: { [weak self] value in
                self?.updateSettings { $0.automationMaxConcurrent = max(1, min(4, value)) }
            },
            setNotifyOnTaskEvents: { [weak self] enabled in
                self?.updateSettings { $0.notifyOnTaskEvents = enabled }
            }
        )
    }

    // MARK: - Actions

    @objc private func showTaskBoard() {
        if taskBoardWindowController == nil {
            taskBoardWindowController = TaskBoardWindowController(viewModel: taskBoardViewModel)
        }
        taskBoardWindowController?.show()
    }

    @objc private func showUsageMonitor() {
        if usageMonitorWindowController == nil {
            usageMonitorWindowController = UsageMonitorWindowController(engine: engine)
        }
        usageMonitorWindowController?.show()
    }

    @discardableResult
    private func focusTaskBoard(taskID: UUID) -> TaskBoardFocusResult {
        let result = taskBoardViewModel.focusTask(taskID)
        showTaskBoard()
        return result
    }

    private func handleTaskNotification(action: String, taskID: UUID) async {
        guard action == UNNotificationDefaultActionIdentifier
            || action == TaskNotification.openBoardAction
            || action == TaskNotification.openLogAction
            || action == TaskNotification.retryAction else { return }
        await refreshSnapshot()
        guard focusTaskBoard(taskID: taskID) != .missing else {
            taskBoardViewModel.showTaskNoLongerExists()
            return
        }
        switch action {
        case TaskNotification.openLogAction:
            guard await engine.tasks().contains(where: { $0.id == taskID }) else {
                taskBoardViewModel.showTaskNoLongerExists()
                return
            }
            openLatestRunLog(taskID: taskID)
        case TaskNotification.retryAction:
            let result = await engine.runTaskNow(id: taskID)
            if case let .blocked(reason) = result, reason == "Task not found" {
                taskBoardViewModel.showTaskNoLongerExists()
                await refreshSnapshot()
                return
            }
            taskBoardViewModel.showMessage(result.feedback)
            await refreshSnapshot()
        default:
            break
        }
    }

    private func openGatewaySettingsFromNotification() {
        presentSettings(pane: .gateway)
        refreshCutoverPlan()
    }

    @objc private func showSettings() {
        presentSettings()
    }

    @objc private func showDiagnostics() {
        presentSettings(pane: .diagnostics)
    }

    @objc private func showArchivedAccounts() {
        presentSettings(pane: .accounts)
    }

    private func presentSettings(pane: SettingsPane? = nil) {
        if let pane {
            settingsViewModel.requestedPane = pane
        }
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(viewModel: settingsViewModel, gateway: gateway)
        }
        settingsWindowController?.show()
        Task { @MainActor in
            await engine.refreshResetCreditStatuses()
            await refreshSnapshot()
        }
    }

    private func openAutomationLog() {
        let url = AppPaths.automationLogFile()
        do {
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            if !FileManager.default.fileExists(atPath: url.path) {
                guard FileManager.default.createFile(
                    atPath: url.path,
                    contents: nil,
                    attributes: [.posixPermissions: 0o600]
                ) else {
                    presentMessage("Could not create the automation log.")
                    return
                }
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            if !NSWorkspace.shared.open(url) {
                presentMessage("Could not open the automation log.")
            }
        } catch {
            presentMessage("Could not open the automation log: \(error.localizedDescription)")
        }
    }

    private func openLatestRunLog(taskID: UUID) {
        guard let task = latest.tasks.first(where: { $0.id == taskID }),
              let fileName = task.runs.last?.logFileName,
              !fileName.isEmpty,
              URL(fileURLWithPath: fileName).lastPathComponent == fileName else {
            presentMessage("This task does not have a run log yet.")
            return
        }
        let url = AppPaths.supportDir()
            .appendingPathComponent("tasks", isDirectory: true)
            .appendingPathComponent(task.id.uuidString, isDirectory: true)
            .appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path), NSWorkspace.shared.open(url) else {
            presentMessage("The latest run log could not be opened.")
            return
        }
    }

    private func activateAccount(_ alias: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            // The menu can remain open while usage refreshes in the engine.
            // Re-read the account immediately before switching so a newly
            // capped account cannot be activated through stale menu state.
            let freshSnapshot = await engine.snapshot()
            switch AccountActivationGuard.evaluate(snapshot: freshSnapshot, alias: alias) {
            case .allowed:
                await engine.switchTo(alias)
            case .usageLimitReached:
                presentMessage("\(alias) is paused by a usage cap. Double-click its menu row to pin a manual override.")
            case .routingDisabled:
                presentMessage("\(alias) has routing disabled.")
            case .unavailable:
                presentMessage("\(alias) is unavailable.")
            }
            await refreshSnapshot()
        }
    }

    private func showMenuActionError(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @discardableResult
    private func reconcileAuthoritativeStateAfterRecoveryFailure(explicitAdoption: Bool = false) async -> Bool {
        await mutationLifecycle.reconcileRecoveryState(
            isGatewayMode: { self.latest.routingEngine == .gateway },
            isBlockedByLifecycle: { self.preparingToTerminate || self.cutoverActive },
            refreshGatewayAuthoritatively: { await self.gateway.refreshGatewayAccountsAuthoritatively() },
            refreshSnapshotAuthoritatively: { await self.refreshSnapshotAuthoritatively() },
            verifyEngineRoutingState: {
                await self.engine.verifyAuthoritativeRoutingState(explicitAdoption: explicitAdoption)
            }
        )
    }

    private func confirmAdoptVerifiedRoutingState() -> Bool {
        guard !preparingToTerminate, !cutoverActive else { return false }
        let ordered = latest.accounts.enumerated().map { idx, account in
            let pinMark = latest.stickyAlias == account.alias ? " [pinned]" : ""
            return "#\(idx + 1) \(account.alias) (priority \(account.priority))\(pinMark)"
        }
        let orderSummary = ordered.isEmpty
            ? "No Codex accounts found."
            : ordered.joined(separator: "\n")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Adopt current account priorities?"
        alert.informativeText = """
        An earlier account update could not be rolled back automatically. The gateway is reachable and its live priorities match disk:

        \(orderSummary)

        Adopt this verified order to resume account updates and quitting?
        """
        alert.addButton(withTitle: "Adopt Current Order")
        alert.addButton(withTitle: "Keep Locked")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func togglePinnedAccountFromMenu(_ alias: String) {
        guard !preparingToTerminate,
              !mutationLifecycle.hasInFlightOperation,
              !mutationLifecycle.hasUnresolvedRecoveryErrors else { return }
        let expectedEngine = latest.routingEngine
        let gate = MenuPinToggleGate(inFlight: pinToggleTask != nil || mutationLifecycle.hasInFlightOperation)
        guard gate.canBegin(
            engine: expectedEngine,
            cutoverActive: cutoverActive,
            cutoverSettingsLocked: gateway.cutoverSettingsLocked,
            gatewayReachable: gateway.snapshot.status == .reachable,
            accountOperationInFlight: gateway.accountOperationInFlight
        ) else { return }
        let engine = self.engine
        pinToggleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.pinToggleTask = nil }
            guard let op = self.mutationLifecycle.launch(
                cutoverActive: self.cutoverActive,
                operation: {
                    await engine.toggleStickyAccount(alias, expectedEngine: expectedEngine)
                }
            ) else { return }
            let errorMessage = await op.task.value
            self.mutationLifecycle.claimFinishedOperation(op, errorMessage: errorMessage)
            guard !Task.isCancelled, !self.cutoverActive, !self.preparingToTerminate else { return }
            if errorMessage != nil {
                self.menu.cancelTracking()
            }
            if errorMessage != nil {
                await self.reconcileAuthoritativeStateAfterRecoveryFailure()
            } else {
                await self.refreshSnapshot()
                if expectedEngine == .gateway {
                    self.gateway.refreshGatewayAccounts()
                }
            }
            if let errorMessage {
                guard !Task.isCancelled, !self.cutoverActive, !self.preparingToTerminate else { return }
                self.showMenuActionError(title: "Couldn’t update pin for \(alias)", message: errorMessage)
            }
        }
    }

    @objc private func enableRoutingFromMenu(_ sender: NSMenuItem) {
        guard let alias = sender.representedObject as? String else { return }
        let expectedEngine = latest.routingEngine
        guard !cutoverActive else { return }
        if expectedEngine == .gateway {
            guard !gateway.cutoverSettingsLocked,
                  gateway.snapshot.status == .reachable,
                  !gateway.accountOperationInFlight else { return }
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let errorMessage = await self.engine.setAccountRouting(
                alias,
                enabled: true,
                expectedEngine: expectedEngine
            )
            guard !Task.isCancelled, !self.cutoverActive else { return }
            await self.refreshSnapshot()
            if expectedEngine == .gateway {
                self.gateway.refreshGatewayAccounts()
            }
            if let errorMessage {
                self.showMenuActionError(title: "Couldn’t enable routing for \(alias)", message: errorMessage)
            } else if self.latest.routingEngine == expectedEngine {
                self.presentMessage("\(alias) is back in the rotation.")
            }
        }
    }

    private func applyRanking(_ orderedAliases: [String], fromMenu: Bool) {
        // Fence new ranking mutations whenever termination is active, an unreconciled
        // recovery error is pending, OR a prior detached op is still settling.
        let externallyFenced = preparingToTerminate
            || mutationLifecycle.hasUnresolvedRecoveryErrors
            || (rankingTask == nil && mutationLifecycle.hasInFlightOperation)
        if externallyFenced {
            if fromMenu {
                pendingMenuRebuild = false
                rebuildMenu()
            }
            return
        }
        let request = RankingRequest(
            orderedAliases: orderedAliases,
            expectedEngine: latest.routingEngine,
            fromMenu: fromMenu
        )
        let decision = rankingCoalescer.enqueue(
            request,
            cutoverActive: cutoverActive,
            gatewaySettingsLocked: gateway.cutoverSettingsLocked,
            gatewayLockReason: gateway.cutoverLockReason,
            gatewayReachable: gateway.snapshot.status == .reachable,
            accountOperationInFlight: gateway.accountOperationInFlight
        )
        switch decision {
        case let .rejected(shouldRevertMenu, alertMessage):
            if shouldRevertMenu {
                pendingMenuRebuild = false
                rebuildMenu()
            }
            if let alertMessage {
                presentMessage(alertMessage)
            }
            return
        case .coalesced:
            if fromMenu {
                pendingMenuRebuild = false
            }
            return
        case let .startDrain(generation):
            if fromMenu {
                pendingMenuRebuild = false
            }
            let engine = self.engine
            rankingTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.rankingCoalescer.generation == generation {
                        self.rankingTask = nil
                        self.rankingCoalescer.finishDrain(generation: generation)
                    }
                }
                while let next = self.rankingCoalescer.nextRequest(generation: generation) {
                    guard let op = self.mutationLifecycle.launch(
                        cutoverActive: self.cutoverActive,
                        operation: {
                            await engine.applyRanking(
                                next.orderedAliases,
                                expectedEngine: next.expectedEngine
                            )
                        }
                    ) else {
                        if next.fromMenu {
                            self.rebuildMenu()
                        }
                        return
                    }
                    let errorMessage = await op.task.value
                    self.mutationLifecycle.claimFinishedOperation(op, errorMessage: errorMessage)
                    guard !Task.isCancelled, !self.cutoverActive, !self.preparingToTerminate,
                          self.rankingCoalescer.generation == generation else { return }
                    if errorMessage != nil && next.fromMenu {
                        self.menu.cancelTracking()
                    }
                    if errorMessage != nil {
                        await self.reconcileAuthoritativeStateAfterRecoveryFailure()
                        self.rebuildMenu()
                    } else {
                        if next.expectedEngine == .gateway || self.latest.routingEngine == .gateway {
                            self.gatewayActiveTracker.clearObservedActivity()
                        }
                        await self.refreshSnapshot()
                        if next.expectedEngine == .gateway || self.latest.routingEngine == .gateway {
                            self.gateway.refreshGatewayAccounts()
                        }
                    }
                    if let errorMessage {
                        guard !Task.isCancelled, !self.cutoverActive, !self.preparingToTerminate else { return }
                        if next.fromMenu {
                            self.showMenuActionError(title: "Couldn’t update account ranking", message: errorMessage)
                        } else {
                            self.presentMessage("Couldn’t update account ranking: \(errorMessage)")
                        }
                    }
                }
            }
        }
    }

    private func reorderRank(_ alias: String, toIndex: Int) {
        let baseOrder: [String]
        if let pendingOrder = rankingCoalescer.pending?.orderedAliases,
           pendingOrder.contains(alias) {
            baseOrder = pendingOrder
        } else {
            let activeAccounts = AccountArchiveMenuPresentation.activeAccounts(from: latest.accounts)
            let ranked = activeAccounts.sorted { lhs, rhs in
                if lhs.priority != rhs.priority {
                    return lhs.priority > rhs.priority
                }
                let cmp = lhs.alias.localizedCaseInsensitiveCompare(rhs.alias)
                if cmp != .orderedSame {
                    return cmp == .orderedAscending
                }
                return lhs.alias < rhs.alias
            }
            baseOrder = ranked.map(\.alias)
        }
        guard let currentIndex = baseOrder.firstIndex(of: alias) else { return }
        let reordered = MenuRosterDragSession.reordered(baseOrder, from: currentIndex, to: toIndex)
        applyRanking(reordered, fromMenu: false)
    }

    private func changePriority(_ alias: String, priority: Int) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.engine.setPriority(alias, priority: priority)
            await self.refreshSnapshot()
            if self.latest.routingEngine == .gateway {
                self.gateway.refreshGatewayAccounts()
            }
        }
    }

    private func removeStandaloneAccount(_ alias: String) {
        guard let account = latest.accounts.first(where: { $0.alias == alias }) else { return }
        guard AccountOwnership.classify(account: account) == .standalone else {
            openCodexBarForAccount()
            return
        }
        let alert = NSAlert()
        alert.messageText = "Remove \(alias) from CodexSwap?"
        alert.informativeText = "This removes the account from routing and retires every CodexSwap-owned standalone login copy. CodexBar and normal Codex credentials are never changed."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await engine.removeStandaloneAccount(alias: alias)
            switch result {
            case .removed(let homeCount):
                let suffix = homeCount == 1 ? "login" : "logins"
                presentMessage("Removed \(alias) and retired \(homeCount) standalone \(suffix).")
            case .accountUnavailable:
                presentMessage("\(alias) is no longer available.")
            case .externalCredentialOwner:
                presentMessage("\(alias) is external or its credential owner could not be verified. Use the owning login or Archive it in CodexSwap.")
            case .sourceUnavailable:
                presentMessage("Could not verify \(alias)'s standalone login source. Nothing was removed.")
            case .failed:
                presentMessage("Could not finish removing \(alias). The account remains listed; check Diagnostics.")
            }
            await refreshSnapshot()
        }
    }

    private func changeStrategy(_ strategy: RotationStrategy) {
        Task { await engine.setStrategy(strategy); await refreshSnapshot() }
    }

    @objc private func refreshUsage() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let startedInGatewayMode = self.latest.routingEngine == .gateway
            self.manualUsageRefreshCount += 1
            let manualGeneration = self.cancelGatewayUsageAutoRefresh(clearAttempts: false)
            defer {
                self.manualUsageRefreshCount -= 1
                if self.manualUsageRefreshCount == 0 {
                    self.scheduleGatewayUsageAutoRefreshIfNeeded()
                }
            }
            await self.engine.refreshAllUsage()
            guard !self.preparingToTerminate else { return }
            if self.mutationLifecycle.hasUnresolvedRecoveryErrors {
                await self.mutationLifecycle.reconcileManualRefresh(
                    runReadOnlyReconciliation: {
                        await self.reconcileAuthoritativeStateAfterRecoveryFailure(explicitAdoption: false)
                    },
                    canExplicitlyAdopt: {
                        guard !self.preparingToTerminate, !self.cutoverActive,
                              self.latest.routingEngine == .gateway else { return false }
                        return await self.engine.canExplicitlyAdoptGatewayRoutingState()
                    },
                    confirmExplicitAdoption: {
                        self.confirmAdoptVerifiedRoutingState()
                    },
                    runExplicitAdoption: {
                        await self.reconcileAuthoritativeStateAfterRecoveryFailure(explicitAdoption: true)
                    }
                )
            } else {
                await self.refreshSnapshot()
            }
            if startedInGatewayMode,
               !self.cutoverActive,
               self.latest.routingEngine == .gateway,
               self.gateway.snapshot.status == .reachable {
                self.gatewayUsageAutoRefreshTracker.recordManualRefreshResult(
                    accounts: self.latest.accounts,
                    generation: manualGeneration
                )
            }
        }
    }

    private func rescanAccounts() {
        Task { await engine.importAccounts(); await refreshSnapshot() }
    }

    private func addStandaloneAccount() {
        guard let codex = CodexLauncher.resolveCodexBinary() else {
            DiagnosticsLog.shared.record(component: .accounts, operation: .configuration, outcome: .failed, level: .error, code: .notFound)
            presentMessage(CodexLoginLaunchError.binaryNotFound.userMessage)
            return
        }

        do {
            let launch = try CodexLoginLauncher.prepareStandaloneLogin(
                codexPath: codex,
                supportDirectory: AppPaths.supportDir()
            )
            let opened = NSWorkspace.shared.open(launch.commandFile)
            CodexLoginLauncher.recordOpenOutcome(opened: opened, correlationID: launch.correlationID)
            guard opened else {
                // Keep the exact command file so the user can double-click it if
                // Launch Services declines to open it automatically.
                throw CodexLoginLaunchError.terminalOpenFailed(path: launch.commandFile.path)
            }
        } catch let error as CodexLoginLaunchError {
            presentMessage(error.userMessage)
            return
        } catch {
            // `writeCommandFile` classifies its own failures, but retain a safe
            // fallback if that implementation ever gains another error source.
            presentMessage("Could not prepare the standalone login command. Try again.")
            return
        }
        presentMessage("Complete the standalone login in Terminal, then select Rescan Accounts.")
    }

    private func openCodexBarForAccount() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.steipete.codexbar") else {
            presentMessage("CodexBar is not installed. Use Add Standalone Account instead.")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] _, error in
            Task { @MainActor in
                if let error {
                    self?.presentMessage("Could not open CodexBar: \(error.localizedDescription)")
                } else {
                    let guidance = "In CodexBar, choose Add Account. CodexSwap will import it automatically."
                    self?.settingsViewModel?.showMessage(guidance)
                    self?.notify(title: "Add the account in CodexBar", body: guidance)
                }
            }
        }
    }

    private func presentMessage(_ message: String) {
        if settingsWindowController?.window?.isVisible == true {
            settingsViewModel?.showMessage(message)
        } else {
            notify(title: "CodexSwap", body: message)
        }
    }

    private func setShimInstalled(_ installed: Bool) {
        do {
            let manager = ShimManager()
            if installed { try manager.install() } else { try manager.uninstall() }
            presentMessage(installed
                ? "Installed the optional shim at ~/.local/bin/codexswap."
                : "Removed the CodexSwap shim. Automatic routing is unchanged.")
            Task { await refreshSnapshot() }
        } catch {
            presentMessage(error.localizedDescription)
        }
    }

    private func setAutomaticRouting(_ enabled: Bool) {
        Task { @MainActor in
            do {
                if enabled {
                    try await engine.setAutomaticRouting(true)
                    presentMessage("Routing enabled for model requests only. Restart Codex once; history remains tied to your signed-in Codex account.")
                } else {
                    try await engine.setAutomaticRouting(false)
                    presentMessage("Routing disabled. Your previous Codex provider settings were restored.")
                }
            } catch {
                presentMessage("Routing was not changed: \(error.localizedDescription)")
            }
            await refreshSnapshot()
        }
    }

    private func repairAutomaticRouting() {
        Task { @MainActor in
            do {
                try await engine.repairAutomaticRouting()
                presentMessage("Routing repaired. Restart existing Codex sessions to apply it.")
            } catch {
                presentMessage("Routing was not repaired: \(error.localizedDescription)")
            }
            await refreshSnapshot()
        }
    }

    private func setAutomaticWarmup(_ enabled: Bool) {
        if !enabled {
            Task { @MainActor in
                await engine.setAutomaticWarmup(false)
                presentMessage("Automatic warm-up disabled. Manual warm-up remains available.")
                await refreshSnapshot()
            }
            return
        }

        guard confirmWarmup(
            title: "Automatically warm allowed accounts?",
            message: "CodexSwap will send one small, real Codex request per allowed and eligible account when a new 5-hour cycle is available. Protected accounts are never warmed. This consumes a small amount of quota. OpenAI does not guarantee that one request starts every displayed quota window.",
            button: "Enable Automatic Warm-up"
        ) else { return }

        Task { @MainActor in
            await engine.setAutomaticWarmup(true)
            await refreshSnapshot()
        }
    }

    @objc private func warmAllAccountsNow() {
        requestWarmAllAccounts()
    }

    @objc private func systemDidWake() {
        DiagnosticsLog.shared.record(component: .app, operation: .lifecycle, outcome: .changed)
        Task { @MainActor in
            await engine.systemDidWake()
            await refreshSnapshot()
        }
    }

    private func requestWarmAllAccounts() {
        guard confirmWarmup(
            title: "Warm all allowed accounts now?",
            message: "This forces one small, real Codex request through each allowed and eligible account, even if it was already warmed during the current cycle. Protected accounts are never warmed.",
            button: "Warm Accounts"
        ) else { return }

        Task { @MainActor in
            let summary = await engine.warmAllAccountsNow()
            notify(title: "Quota warm-up finished", body: summary.statusText)
            await refreshSnapshot()
        }
    }

    private func confirmWarmup(title: String, message: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        guard hasBundle else {
            presentMessage("Launch at Login requires the packaged CodexSwap app.")
            return
        }
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            updateSettings { $0.launchAtLogin = enabled }
        } catch {
            presentMessage("Launch at Login was unchanged: \(error.localizedDescription)")
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func updateSettings(_ mutate: @escaping @Sendable (inout Settings) -> Void) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let previousSettings = self.settings
            self.settings = await SettingsStoreBridge.update(mutate)
            let updatedSettings = self.settings
            let engine = self.engine
            await engine.settingsDidChange(from: previousSettings, to: updatedSettings) { @MainActor [weak self] in
                await self?.refreshSnapshot()
            }
            Task { await engine.automationTick() }
        }
    }

    // MARK: - Helpers

    private func notify(title: String, body: String, category: String? = nil, taskID: UUID? = nil) {
        guard hasBundle else {
            FileHandle.standardError.write("[notify] \(title): \(body)\n".data(using: .utf8)!)
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let category { content.categoryIdentifier = category }
        if let taskID { content.userInfo[TaskNotification.taskIDKey] = taskID.uuidString }
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { error in
            DiagnosticsLog.shared.record(component: .notifications, operation: .notification, outcome: error == nil ? .succeeded : .failed, level: error == nil ? .debug : .warning, code: error == nil ? .none : .unavailable)
        }
    }

    private func registerTaskNotificationCategories(on center: UNUserNotificationCenter) {
        let openLog = UNNotificationAction(
            identifier: TaskNotification.openLogAction,
            title: "Open Log",
            options: [.foreground]
        )
        let retry = UNNotificationAction(
            identifier: TaskNotification.retryAction,
            title: "Retry",
            options: [.foreground]
        )
        let openBoard = UNNotificationAction(
            identifier: TaskNotification.openBoardAction,
            title: "Open Board",
            options: [.foreground]
        )
        let openGatewaySettings = UNNotificationAction(
            identifier: GatewayNotification.openGatewaySettingsAction,
            title: "Open Gateway Settings",
            options: [.foreground]
        )
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: GatewayNotification.restoreFailureCategory,
                actions: [openGatewaySettings],
                intentIdentifiers: []
            ),
            UNNotificationCategory(
                identifier: TaskNotification.failureCategory,
                actions: [openLog, retry],
                intentIdentifiers: []
            ),
            UNNotificationCategory(
                identifier: TaskNotification.quotaCategory,
                actions: [openBoard],
                intentIdentifiers: []
            ),
            UNNotificationCategory(
                identifier: TaskNotification.completionCategory,
                actions: [openBoard],
                intentIdentifiers: []
            ),
        ])
    }

    static func shortTime(_ date: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "MMM d HH:mm"; return f.string(from: date)
    }

    private static func quotaWindowSeconds(for label: String) -> Int? {
        switch label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "5h", "5-hour", "5 hour":
            UsageResetPresentation.fiveHourWindowSeconds
        case "weekly", "week", "7d", "7-day", "7 day":
            UsageResetPresentation.weeklyWindowSeconds
        default:
            nil
        }
    }

    static func ago(_ date: Date) -> String {
        let s = Int(Date().timeIntervalSince(date))
        if s < 5 { return "just now" }
        if s < 60 { return "\(s)s ago" }
        if s < 3600 { return "\(s / 60)m ago" }
        return "\(s / 3600)h ago"
    }

    static func countdown(to date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(date.timeIntervalSince(now).rounded(.up)))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3_600 { return "\((seconds + 59) / 60)m" }
        return "\(seconds / 3_600)h \((seconds % 3_600) / 60)m"
    }

    private func menuStatusPresentation() -> MenuStatusPresentation {
        let activeAccounts = AccountArchiveMenuPresentation.activeAccounts(from: latest.accounts)
        let activeAliases = Set(activeAccounts.map(\.alias))
        let pool = UsageAnalytics.poolSummary(
            accounts: activeAccounts,
            drainingAliases: latest.drainingAliases.intersection(activeAliases)
        )
        // Pool eligibility describes the legacy roster only.
        let legacy = latest.routingEngine == .legacy
        return MenuStatusPresentation(MenuStatusInput(
            proxyPort: latest.proxyURL?.port,
            routingState: latest.routingState,
            servedCount: latest.servedCount,
            lastActivityAt: latest.lastActivityAt,
            lastActivityAlias: latest.lastActivityAlias,
            tasksRunning: !latest.runningTaskIDs.isEmpty,
            engine: latest.routingEngine,
            gatewayEnabled: gateway.configuration.embeddedGatewayEnabled,
            gatewayPhase: gateway.runtime.phase,
            gatewayStatus: gateway.snapshot.status,
            cutoverActive: cutoverActive,
            cutoverStatus: gateway.cutoverPlan?.status,
            settingsLocked: gateway.cutoverSettingsLocked,
            localProxyRestoreFailed: gateway.localProxyRestoreError != nil,
            accountCount: legacy ? pool.accountCount : 0,
            eligibleAccountCount: legacy ? pool.eligibleCount : 0,
            now: Date()
        ))
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let status = menuStatusPresentation()
        let image = NSImage(systemSymbolName: status.symbolName, accessibilityDescription: status.accessibilityDescription)
        image?.isTemplate = status.usesTemplateImage
        button.image = image
        button.contentTintColor = status.tint.color
        button.setAccessibilityLabel(status.accessibilityDescription)
        button.toolTip = status.accessibilityDescription
    }

}

extension AppDelegate: NSMenuDelegate {
    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        for candidate in menu.items {
            (candidate.view as? MenuRowContainer)?.setMenuHighlighted(candidate === item)
            (candidate.view as? MenuAccountRosterView)?.setMenuHighlighted(candidate === item)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshGatewayAccountsForActivityIfNeeded()
        Task { @MainActor in await refreshSnapshot() }
    }

    func menuDidClose(_ menu: NSMenu) {
        activeRosterView?.cancelActiveDrag()
        if pendingMenuRebuild {
            rebuildMenu()
        }
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier != UNNotificationDismissActionIdentifier else { return }
        let content = response.notification.request.content
        if content.categoryIdentifier == GatewayNotification.restoreFailureCategory {
            guard response.actionIdentifier == UNNotificationDefaultActionIdentifier
                || response.actionIdentifier == GatewayNotification.openGatewaySettingsAction else { return }
            await openGatewaySettingsFromNotification()
            return
        }
        guard let rawTaskID = content.userInfo[TaskNotification.taskIDKey] as? String,
              let taskID = UUID(uuidString: rawTaskID) else { return }
        await handleTaskNotification(action: response.actionIdentifier, taskID: taskID)
    }
}
