import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum AppEngineError: LocalizedError, Sendable {
    case proxyNotRunning

    public var errorDescription: String? {
        "CodexSwap proxy is not running on its configured port. Routing was not changed."
    }
}

public enum AccountArchiveResult: Sendable, Equatable {
    case archived(Account)
    case confirmationRequired(alias: String)
    case accountUnavailable
}

public enum StandaloneAccountRemovalResult: Sendable, Equatable {
    case removed(homeCount: Int)
    case accountUnavailable
    case externalCredentialOwner
    case sourceUnavailable
    case failed
}

public enum AppEvent: Sendable {
    case rotated(from: String, to: String, limit: String, resetAt: Date?)
    case exhausted(limit: String)
    case needsLogin(alias: String)
    case windowReset(alias: String)
    case refreshed(alias: String)
    case taskStarted(id: UUID, title: String, account: String?)
    case taskCompleted(id: UUID, title: String)
    case taskCycleCompleted(id: UUID, title: String)
    case taskPausedQuota(id: UUID, title: String)
    case taskFailed(id: UUID, title: String, reason: String)
    case snapshotChanged
}

public struct EngineSnapshot: Sendable {
    public let accounts: [Account]
    public let activeAlias: String?
    public let stickyAlias: String?
    public let proxyURL: URL?
    public let strategy: RotationStrategy
    public let servedCount: Int
    public let lastActivityAt: Date?
    public let lastActivityAlias: String?
    public let routingState: CodexRoutingState
    public let warmupSummary: WarmupSummary?
    public let warmupInProgress: Bool
    public let resetCreditStatuses: [String: AccountResetCreditStatus]
    public let tasks: [AutomationTask]
    public let runningTaskIDs: Set<UUID>
    public let schedulingReasons: [String: String]
    /// Aliases currently assessed as draining from other users' activity (smart switch).
    public let drainingAliases: Set<String>
    public let routingEngine: CodexRoutingEngine

    public var isRunning: Bool { proxyURL != nil }

    public init(accounts: [Account], activeAlias: String?, stickyAlias: String? = nil, proxyURL: URL?, strategy: RotationStrategy,
                servedCount: Int = 0, lastActivityAt: Date? = nil, lastActivityAlias: String? = nil,
                routingState: CodexRoutingState = .disabled, warmupSummary: WarmupSummary? = nil,
                warmupInProgress: Bool = false,
                resetCreditStatuses: [String: AccountResetCreditStatus] = [:], tasks: [AutomationTask] = [],
                runningTaskIDs: Set<UUID> = [], schedulingReasons: [String: String] = [:],
                drainingAliases: Set<String> = [], routingEngine: CodexRoutingEngine = .legacy) {
        self.accounts = accounts
        self.activeAlias = activeAlias
        self.stickyAlias = stickyAlias
        self.proxyURL = proxyURL
        self.strategy = strategy
        self.servedCount = servedCount
        self.lastActivityAt = lastActivityAt
        self.lastActivityAlias = lastActivityAlias
        self.routingState = routingState
        self.warmupSummary = warmupSummary
        self.warmupInProgress = warmupInProgress
        self.resetCreditStatuses = resetCreditStatuses
        self.tasks = tasks
        self.runningTaskIDs = runningTaskIDs
        self.schedulingReasons = schedulingReasons
        self.drainingAliases = drainingAliases
        self.routingEngine = routingEngine
    }

    public func withActiveAlias(_ activeAlias: String?) -> EngineSnapshot {
        EngineSnapshot(
            accounts: accounts,
            activeAlias: activeAlias,
            stickyAlias: stickyAlias,
            proxyURL: proxyURL,
            strategy: strategy,
            servedCount: servedCount,
            lastActivityAt: lastActivityAt,
            lastActivityAlias: lastActivityAlias,
            routingState: routingState,
            warmupSummary: warmupSummary,
            warmupInProgress: warmupInProgress,
            resetCreditStatuses: resetCreditStatuses,
            tasks: tasks,
            runningTaskIDs: runningTaskIDs,
            schedulingReasons: schedulingReasons,
            drainingAliases: drainingAliases,
            routingEngine: routingEngine
        )
    }
}

private actor TaskStartGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending { continuation.resume() }
    }
}

private enum TaskStartResult: Sendable, Equatable {
    case started
    case unavailable
    case failed
}

/// Orchestrates the proxy, the usage poller, proactive pre-switching, and cooldown expiry.
/// UI layers observe it via an AppEvent callback and `snapshot()`.
public actor AppEngine {
    private let store: AccountStore
    private let settingsStore: SettingsStore
    private let usage: any UsageFetching
    private let refresher: TokenRefresher
    private let standaloneCredentialRenewal: StandaloneCredentialRenewal
    private let credentialRenewalCoordinator: CredentialRenewalCoordinator
    private let configManager: CodexConfigManager
    private let warmupService: QuotaWarmupService
    private let resetService: any QuotaResetServing
    private let quotaHubKeys: any QuotaHubKeyStore
    private let quotaResetCoordinator: QuotaResetCoordinator
    private let taskStore: TaskStore
    private let taskRunner: any TaskRunning
    private let autoLog: AutomationLog
    private let supportDir: URL
    private let telemetry: UsageTelemetryStore
    private let beforeTaskLaunch: (@Sendable (String) async -> Void)?
    private let networkCheck: @Sendable () -> Bool
    private var proxy: ProxyServer?
    private var pollerTask: Task<Void, Never>?
    private var credentialRenewalTask: Task<Void, Never>?
    private var expiryResetTask: Task<Void, Never>?
    private static let expiryResetFailureCooldown: TimeInterval = 60.0
    private var expiryResetFailures: [String: Date] = [:]
    private var credentialRenewalInProgress = false
    private var elapsedUsagePolledAt: [String: Date] = [:]
    private var onEvent: (@Sendable (AppEvent) -> Void)?
    private var watcher: CodexBarWatcher?
    private var warmupInProgress = false
    private var resetRefreshTask: Task<Void, Never>?
    private var resetRefreshPending = false
    private var resetRefreshAllAccounts = false
    private var resetRefreshAliases: Set<String> = []
    private var resetRefreshGeneration: UInt64 = 0
    private var isStopped = false
    private var schedulingTaskIDs: Set<UUID> = []
    private var interruptingTaskIDs: Set<UUID> = []
    private var repositoryLeases: [UUID: String] = [:]
    private var taskAccountLeases: [UUID: String] = [:]
    private var schedulingReasons: [String: String] = [:]
    /// Aliases whose logged-out episode already raised a notification; cleared on recovery.
    private var needsLoginNotified: Set<String> = []
    private struct QuotaHubModelCatalogCacheKey: Equatable {
        let dev: dev_t
        let ino: ino_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: off_t
    }

    /// Cached local session-log scan (dashboard input), refreshed at most every TTL.
    private var localUsageCache: (generatedAt: Date, value: LocalUsageAttribution)?
    private var quotaHubModelCatalogCache: (key: QuotaHubModelCatalogCacheKey, slugs: [String])?
    private let gatewaySupervisor: GatewaySupervisor?
    private let gatewaySource: GatewayCodexAccounts?
    private var gatewayAccounts: GatewayCodexAccounts? {
        gatewaySource?.isSelected == true ? gatewaySource : nil
    }

    public var usesGatewayRouting: Bool { gatewayAccounts != nil }

    public init(
        store: AccountStore = AccountStore(),
        settingsStore: SettingsStore = SettingsStore(),
        usage: any UsageFetching = UsageClient(),
        refresher: TokenRefresher = TokenRefresher(),
        configManager: CodexConfigManager = CodexConfigManager(),
        warmupService: QuotaWarmupService = QuotaWarmupService(),
        resetService: any QuotaResetServing = QuotaResetClient(),
        quotaHubKeys: any QuotaHubKeyStore = GatewayKeychain(),
        quotaResetCoordinator: QuotaResetCoordinator? = nil,
        taskStore: TaskStore = TaskStore(),
        taskRunner: TaskRunner? = nil,
        autoLog: AutomationLog = AutomationLog(),
        supportDir: URL = AppPaths.supportDir(),
        networkCheck: (@Sendable () -> Bool)? = nil,
        gatewaySupervisor: GatewaySupervisor? = nil,
        gatewayAccounts: GatewayCodexAccounts? = nil
    ) {
        self.store = store
        self.settingsStore = settingsStore
        self.usage = usage
        let gatewaySource = gatewayAccounts ?? gatewaySupervisor.map { supervisor in
            GatewayCodexAccounts(supportDirectory: supportDir, legacyStore: store, supervisor: supervisor)
        }
        self.gatewaySupervisor = gatewaySupervisor
        self.gatewaySource = gatewaySource
        self.refresher = refresher
        let standaloneCredentialRenewal = StandaloneCredentialRenewal(
            supportDirectory: supportDir,
            refresher: refresher
        )
        self.standaloneCredentialRenewal = standaloneCredentialRenewal
        self.credentialRenewalCoordinator = CredentialRenewalCoordinator(
            store: store,
            standaloneRenewal: standaloneCredentialRenewal
        )
        self.configManager = configManager
        self.warmupService = warmupService
        self.resetService = resetService
        self.quotaHubKeys = quotaHubKeys
        self.quotaResetCoordinator = quotaResetCoordinator ?? QuotaResetCoordinator(
            accountStore: store,
            settings: { [settingsStore] in await settingsStore.get() },
            resetService: resetService,
            usageService: usage,
            pendingRecordURL: supportDir.appendingPathComponent("pending-quota-reset.json"),
            gatewayAccounts: gatewaySource
        )
        self.taskStore = taskStore
        self.autoLog = autoLog
        self.supportDir = supportDir
        self.telemetry = UsageTelemetryStore(url: supportDir.appendingPathComponent(UsageTelemetryStore.defaultFileName))
        self.beforeTaskLaunch = nil
        self.networkCheck = networkCheck ?? { NetworkReachability.shared.isOnline }
        self.taskRunner = taskRunner ?? TaskRunner(
            logSink: { [autoLog] category, message in
                await autoLog.write(category, message)
            },
            taskHomeMaterializer: { [settingsStore] task, codexHome, proxyURL, allowedAliases, runID in
                let settings = await settingsStore.get()
                let sourceHome = CodexAuth.codexHome()
                try CodexTaskPolicyMaterializer(sourceCodexHome: sourceHome).materialize(
                    policyProfiles: settings.subagentModelPolicy,
                    targetCodexHome: codexHome,
                    proxyURL: proxyURL,
                    allowedAliases: allowedAliases,
                    runID: runID,
                    parentModelID: task.model,
                    bridgedModels: settings.bridgedModels
                )
            }
        )
    }

    init(
        store: AccountStore = AccountStore(),
        settingsStore: SettingsStore = SettingsStore(),
        usage: any UsageFetching = UsageClient(),
        refresher: TokenRefresher = TokenRefresher(),
        configManager: CodexConfigManager = CodexConfigManager(),
        warmupService: QuotaWarmupService = QuotaWarmupService(),
        resetService: any QuotaResetServing = QuotaResetClient(),
        quotaHubKeys: any QuotaHubKeyStore = GatewayKeychain(),
        quotaResetCoordinator: QuotaResetCoordinator? = nil,
        taskStore: TaskStore = TaskStore(),
        taskRunning: any TaskRunning,
        autoLog: AutomationLog = AutomationLog(),
        supportDir: URL = AppPaths.supportDir(),
        proxyForTesting: ProxyServer? = nil,
        beforeTaskLaunch: (@Sendable (String) async -> Void)? = nil,
        networkCheck: (@Sendable () -> Bool)? = nil,
        credentialRenewalCoordinator: CredentialRenewalCoordinator? = nil
    ) {
        self.store = store
        self.settingsStore = settingsStore
        self.usage = usage
        self.gatewaySupervisor = nil
        self.gatewaySource = nil
        self.refresher = refresher
        let standaloneCredentialRenewal = StandaloneCredentialRenewal(
            supportDirectory: supportDir,
            refresher: refresher
        )
        self.standaloneCredentialRenewal = standaloneCredentialRenewal
        self.credentialRenewalCoordinator = credentialRenewalCoordinator ?? CredentialRenewalCoordinator(
            store: store,
            standaloneRenewal: standaloneCredentialRenewal
        )
        self.configManager = configManager
        self.warmupService = warmupService
        self.resetService = resetService
        self.quotaHubKeys = quotaHubKeys
        self.quotaResetCoordinator = quotaResetCoordinator ?? QuotaResetCoordinator(
            accountStore: store,
            settings: { [settingsStore] in await settingsStore.get() },
            resetService: resetService,
            usageService: usage,
            pendingRecordURL: supportDir.appendingPathComponent("pending-quota-reset.json")
        )
        self.taskStore = taskStore
        self.taskRunner = taskRunning
        self.autoLog = autoLog
        self.supportDir = supportDir
        self.telemetry = UsageTelemetryStore(url: supportDir.appendingPathComponent(UsageTelemetryStore.defaultFileName))
        self.proxy = proxyForTesting
        self.beforeTaskLaunch = beforeTaskLaunch
        self.networkCheck = networkCheck ?? { NetworkReachability.shared.isOnline }
    }

    public func setEventHandler(_ handler: @escaping @Sendable (AppEvent) -> Void) {
        onEvent = handler
    }

    private func emit(_ event: AppEvent) {
        switch event {
        case .taskStarted(let id, _, _):
            DiagnosticsLog.shared.record(component: .tasks, operation: .taskRun, outcome: .started, correlationID: id)
        case .taskCompleted(let id, _), .taskCycleCompleted(let id, _):
            DiagnosticsLog.shared.record(component: .tasks, operation: .taskRun, outcome: .succeeded, correlationID: id)
        case .taskFailed(let id, _, _):
            DiagnosticsLog.shared.record(component: .tasks, operation: .taskRun, outcome: .failed, level: .error, code: .unknown, correlationID: id)
        case .taskPausedQuota(let id, _):
            DiagnosticsLog.shared.record(component: .tasks, operation: .taskRun, outcome: .skipped, level: .warning, code: .rateLimited, correlationID: id)
        case .rotated:
            DiagnosticsLog.shared.record(component: .routing, operation: .selection, outcome: .changed)
        case .exhausted:
            DiagnosticsLog.shared.record(component: .quota, operation: .usageFetch, outcome: .failed, level: .warning, code: .rateLimited)
        case .needsLogin:
            DiagnosticsLog.shared.record(component: .accounts, operation: .authentication, outcome: .failed, level: .error, code: .unauthorized)
        case .refreshed:
            DiagnosticsLog.shared.record(component: .accounts, operation: .authentication, outcome: .succeeded)
        case .windowReset:
            DiagnosticsLog.shared.record(component: .quota, operation: .reset, outcome: .changed)
        case .snapshotChanged:
            break
        }
        onEvent?(event)
    }

    public func start() async throws {
        isStopped = false
        DiagnosticsLog.shared.record(component: .proxy, operation: .lifecycle, outcome: .started)
        let settings = await settingsStore.get()
        await telemetry.setEnabled(settings.metadataTelemetryEnabled)
        await store.setStrategy(settings.rotationStrategy)

        try await startListener(settings)

        // Store migration has completed in AccountStore's initializer. Archive due
        // paused accounts before any periodic quota/reset/warm-up network work.
        if gatewayAccounts == nil {
            _ = await archiveDueAccounts()
            await syncCodexBar()
            await importNewestCodexAuthAccounts(includeLegacy: false)
        }
        updateCodexBarWatcher()
        let runningIDs = await taskRunner.runningIDs()
        let storedTasks = await taskStore.all()
        for task in storedTasks where runningIDs.contains(task.id) {
            repositoryLeases[task.id] = Self.canonicalRepositoryPath(task.repoPath)
        }
        let reconciled = Self.interruptedTasks(in: storedTasks, running: runningIDs)
        var recoveredCount = 0
        for (before, after) in zip(storedTasks, reconciled) where before != after {
            var recovered = after
            let gitState = await GitProbe.repositoryState(at: recovered.repoPath)
            if let runIndex = recovered.runs.indices.last {
                recovered.runs[runIndex].headSHA = gitState?.headSHA
                recovered.runs[runIndex].actualBranch = gitState?.branch
            }
            await taskStore.update(recovered)
            recoveredCount += 1
            await autoLog.write("lifecycle", "recovered interrupted task \(Self.taskLabel(recovered))")
        }
        await autoLog.write("lifecycle", "engine start reconciled \(recoveredCount) interrupted task(s)")
        await quotaResetCoordinator.openAdmission()
        startPoller()
        if gatewayAccounts == nil { startCredentialRenewalScheduler() }
        startExpiryResetScheduler()
    }

    func cutoverListenerPort() async throws -> Int {
        let settings = await settingsStore.get()
        guard let port = await proxy?.port(), port == settings.proxyPort else {
            throw CutoverError.portUnavailable
        }
        // The real catalog request goes through the same interactive routing gate as Codex.
        guard verifiedRoutingState(settings: settings) == .enabled else { throw CutoverError.routingUnavailable }
        return port
    }

    func configuredCutoverProxyPort() async -> Int {
        (await settingsStore.get()).proxyPort
    }

    func restartCutoverListener(engine: CodexRoutingEngine, expectedProxyPort: Int? = nil) async throws {
        guard (engine == .gateway) == (gatewayAccounts != nil) else { throw CutoverError.invalidState }
        let confirmedSettings: Settings?
        if let expectedProxyPort {
            let current = await settingsStore.get()
            guard current.proxyPort == expectedProxyPort else { throw CutoverError.configChanged }
            confirmedSettings = current
        } else {
            confirmedSettings = nil
        }
        RuntimeHandoff.clearProxyURL()
        await proxy?.stop()
        proxy = nil
        if let confirmedSettings {
            // Bind from the same settings validated before stopping the old listener.
            try await startListener(confirmedSettings)
        } else {
            try await startListener(await settingsStore.get())
        }
        updateCodexBarWatcher()
        if engine == .gateway {
            credentialRenewalTask?.cancel()
            credentialRenewalTask = nil
        } else {
            startCredentialRenewalScheduler()
        }
        emit(.snapshotChanged)
    }

    private func startListener(_ settings: Settings) async throws {
        let sink = EngineSink(engine: self)
        var proxyConfig = ProxyServer.Config()
        proxyConfig.port = settings.proxyPort
        let stableURL = stableProxyURL(port: settings.proxyPort)
        if settings.routeCodexAutomatically {
            _ = try? configManager.migrateLegacyBackendRouting(proxyURL: stableURL)
        }
        let automaticQuotaReset = proxyAutomaticResetHandler()
        let standaloneRenewal = standaloneCredentialRenewal
        let accountStore = store
        let gatewayAccounts = self.gatewayAccounts
        let proxy = ProxyServer(
            store: store,
            refresher: refresher,
            config: proxyConfig,
            settingsProvider: { [settingsStore] in await settingsStore.get() },
            routingEnabledProvider: { [configManager] in
                (try? configManager.state(proxyURL: stableURL)) == .enabled
            },
            automaticQuotaReset: automaticQuotaReset,
            freshAlternative: { [store, usage] currentAlias, allowedAliases in
                await Self.freshAlternative(
                    store: store,
                    usage: usage,
                    currentAlias: currentAlias,
                    allowedAliases: allowedAliases
                )
            },
            sink: sink,
            verbose: ProcessInfo.processInfo.environment["CODEXSWAP_VERBOSE"] != nil,
            telemetry: telemetry,
            routingLog: RoutingDecisionLog(url: supportDir.appendingPathComponent(RoutingDecisionLog.defaultFileName)),
            standaloneCredentialRenewal: { account, force in
                await standaloneRenewal.renew(account, store: accountStore, force: force)
            },
            gatewaySupervisor: gatewaySupervisor,
            gatewaySettings: GatewaySettingsStore(url: supportDir.appendingPathComponent("gateway-settings.json")),
            gatewaySelected: gatewayAccounts != nil,
            gatewayWarmupAccount: { alias in await gatewayAccounts?.account(alias) },
            quotaHubBridge: makeQuotaHubBridge()
        )
        do {
            try await proxy.start()
            DiagnosticsLog.shared.record(component: .proxy, operation: .lifecycle, outcome: .succeeded)
        } catch {
            DiagnosticsLog.shared.record(component: .proxy, operation: .lifecycle, outcome: .failed, level: .error, code: .unavailable)
            // A failed bind must still shut the HTTP client down: dropping the server
            // otherwise traps in AsyncHTTPClient's deinit and crashes the app.
            await proxy.stop()
            throw error
        }
        self.proxy = proxy
        if let url = await proxy.proxyURL() { RuntimeHandoff.writeProxyURL(url) }
    }

    private func makeQuotaHubBridge() -> QuotaHubBridge {
        let store = self.store
        let gatewaySource = self.gatewaySource
        let quotaResetCoordinator = self.quotaResetCoordinator
        let resetService = self.resetService
        let quotaHubKeys = self.quotaHubKeys
        return QuotaHubBridge(dependencies: .init(
            keyStore: quotaHubKeys,
            listAccounts: {
                if let gatewaySource, gatewaySource.isSelected {
                    return await gatewaySource.all()
                }
                return await store.activeAccounts()
            },
            refreshUsage: { [weak self] account in
                guard let self else { return .failed }
                return await self.refreshUsageForQuotaHub(telemetryID: account.telemetryID)
            },
            prepareCredential: { [weak self] account, forceRefresh in
                guard let self else { return .failed }
                return await self.prepareCredentialForQuotaHub(
                    telemetryID: account.telemetryID,
                    forceRefresh: forceRefresh,
                    failedAccessToken: forceRefresh ? account.accessToken : nil
                )
            },
            loadModels: { [weak self] in
                guard let self else { return [] }
                let cachedSlugs = await DispatcherCatalogCache.shared.cachedKnownDispatcherSlugs()
                return await self.loadQuotaHubModels(knownDispatcherSlugs: cachedSlugs)
            },
            cachedCredits: { alias in
                await quotaResetCoordinator.cachedCreditSnapshots()[alias]
            },
            invalidateCoordinatorCredits: { alias in
                await quotaResetCoordinator.invalidateCachedCredits(alias: alias)
            },
            resetService: resetService,
            resetCooldown: { account in
                if let gatewaySource, gatewaySource.isSelected {
                    let cleared = try await gatewaySource.resetCooldown(telemetryID: account.telemetryID)
                    if !cleared { throw GatewayError.accountNotFound }
                } else {
                    let cleared = await store.clearCooldown(telemetryID: account.telemetryID)
                    if !cleared { throw GatewayError.accountNotFound }
                }
            },
            onStateMutated: { [weak self] alias, mutation in
                guard let self else { return }
                await self.handleQuotaHubStateMutation(alias: alias, mutation: mutation)
            }
        ))
    }

    private func handleQuotaHubStateMutation(alias: String, mutation: QuotaHubStateMutation) async {
        guard !isStopped, !Task.isCancelled else { return }
        emit(.snapshotChanged)
        if mutation == .creditConsumed {
            await scheduleResetCreditStatusRefresh(aliases: [alias])
        }
    }

    func loadQuotaHubModels(knownDispatcherSlugs: Set<String> = []) async -> [String] {
        let supportFD = open(supportDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard supportFD >= 0 else { return [] }
        defer { _ = close(supportFD) }

        let gatewayFD = openat(supportFD, "Gateway", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard gatewayFD >= 0 else { return [] }
        defer { _ = close(gatewayFD) }

        let fileFD = openat(gatewayFD, "models.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fileFD >= 0 else { return [] }
        defer { _ = close(fileFD) }

        var st = stat()
        guard fstat(fileFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0,
              st.st_size <= off_t(CodexModelCatalogService.maximumOutputBytes) else {
            return []
        }

        let cacheKey = QuotaHubModelCatalogCacheKey(
            dev: st.st_dev,
            ino: st.st_ino,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: st.st_size
        )
        let rawSlugs: [String]
        if knownDispatcherSlugs.isEmpty, let cached = quotaHubModelCatalogCache, cached.key == cacheKey {
            rawSlugs = cached.slugs
        } else {
            let maxBytes = CodexModelCatalogService.maximumOutputBytes
            let handle = FileHandle(fileDescriptor: fileFD, closeOnDealloc: false)
            guard let data = try? handle.read(upToCount: maxBytes + 1),
                  !data.isEmpty,
                  data.count <= maxBytes,
                  let sanitized = DispatcherUpstream.strippingClonedDispatcherEntries(
                      from: data,
                      knownDispatcherSlugs: knownDispatcherSlugs
                  ) ?? Optional(data),
                  let slugs = try? CodexModelCatalogService.parseSlugs(sanitized),
                  !slugs.isEmpty else {
                return []
            }
            rawSlugs = slugs.sorted()
            if knownDispatcherSlugs.isEmpty {
                quotaHubModelCatalogCache = (cacheKey, rawSlugs)
            }
        }
        let settings = await settingsStore.get()
        let bridgedIDs = Set(settings.bridgedModels.map { $0.modelID.trimmingCharacters(in: .whitespacesAndNewlines) })
        return rawSlugs.filter { !bridgedIDs.contains($0) }
    }

    func prepareCredentialForQuotaHub(
        telemetryID: UUID,
        forceRefresh: Bool,
        failedAccessToken: String? = nil
    ) async -> QuotaHubCredentialResult {
        if let gatewayAccounts {
            return await gatewayAccounts.prepareCredentialForQuotaHub(
                telemetryID: telemetryID,
                forceRefresh: forceRefresh,
                failedAccessToken: failedAccessToken
            )
        }

        let accounts = await store.activeAccounts()
        guard var acc = accounts.first(where: { $0.telemetryID == telemetryID }) else {
            return .notFound
        }
        if acc.managedHomePath != nil || acc.credentialSource?.kind == .managedHome,
           let hydrated = await store.hydrateFromManagedHome(acc.alias) {
            acc = hydrated
        }
        if acc.needsLogin || acc.accessToken.isEmpty {
            return .unauthorized
        }
        if forceRefresh,
           let failedAccessToken,
           !failedAccessToken.isEmpty,
           acc.accessToken != failedAccessToken,
           !JWT.isStale(acc.accessToken) {
            return .ready(acc)
        }
        if forceRefresh || JWT.isStale(acc.accessToken) {
            switch await credentialRenewalCoordinator.renew(acc, force: forceRefresh, leadTime: 30) {
            case .renewed(let renewed):
                acc = renewed
            case .unavailable:
                return .failed
            case .invalidated, .notRenewable:
                return .unauthorized
            }
        }
        guard !acc.needsLogin, !acc.accessToken.isEmpty else { return .unauthorized }
        return .ready(acc)
    }

    func refreshUsageForQuotaHub(telemetryID: UUID) async -> QuotaHubUsageFetchResult {
        if let gatewayAccounts {
            let result = await gatewayAccounts.fetchLiveUsage(telemetryID: telemetryID, using: usage)
            switch result {
            case .ok(let updated):
                await warmupService.observeUsage(for: updated)
                emit(.snapshotChanged)
                return .ok(updated)
            case .unauthorized:
                emit(.snapshotChanged)
                return .unauthorized
            case .notFound, .failed:
                return result
            }
        }

        let accounts = await store.activeAccounts()
        guard var acc = accounts.first(where: { $0.telemetryID == telemetryID }) else {
            return .notFound
        }
        if acc.managedHomePath != nil || acc.credentialSource?.kind == .managedHome,
           let hydrated = await store.hydrateFromManagedHome(acc.alias) {
            acc = hydrated
        }
        if acc.needsLogin || acc.accessToken.isEmpty {
            return .unauthorized
        }
        if JWT.isStale(acc.accessToken) {
            switch await credentialRenewalCoordinator.renew(acc, leadTime: 30) {
            case .renewed(let renewed):
                acc = renewed
            case .unavailable:
                return .failed
            case .invalidated, .notRenewable:
                return .unauthorized
            }
        }
        guard !acc.needsLogin else { return .unauthorized }

        do {
            let windows: [UsageWindow]
            do {
                windows = try await usage.fetch(accessToken: acc.accessToken, accountID: acc.accountID)
            } catch UsageClient.UsageError.unauthorized {
                switch await credentialRenewalCoordinator.renew(acc, force: true) {
                case .renewed(let renewed):
                    acc = renewed
                case .unavailable:
                    return .failed
                case .invalidated, .notRenewable:
                    return .unauthorized
                }
                windows = try await usage.fetch(accessToken: acc.accessToken, accountID: acc.accountID)
            }
            guard !windows.isEmpty else { return .failed }
            await store.updateUsage(acc.alias, windows: windows)
            guard let updated = await store.account(acc.alias) else { return .notFound }
            await warmupService.observeUsage(for: updated)
            emit(.snapshotChanged)
            return .ok(updated)
        } catch UsageClient.UsageError.unauthorized {
            return .unauthorized
        } catch {
            return .failed
        }
    }

    private func updateCodexBarWatcher() {
        watcher?.stop()
        watcher = nil
        if gatewayAccounts == nil, CodexBarBridge.isPresent() {
            let watcher = CodexBarWatcher { [weak self] in
                guard let self else { return }
                Task { await self.syncCodexBar(); await self.emitSnapshot() }
            }
            watcher.start()
            self.watcher = watcher
        }
    }

    public func stop() async {
        isStopped = true
        credentialRenewalTask?.cancel()
        credentialRenewalTask = nil
        expiryResetTask?.cancel()
        expiryResetTask = nil
        pollerTask?.cancel()
        pollerTask = nil
        resetRefreshTask?.cancel()
        resetRefreshTask = nil
        resetRefreshPending = false
        resetRefreshAllAccounts = false
        resetRefreshAliases.removeAll()
        await credentialRenewalCoordinator.closeAdmission()
        await quotaResetCoordinator.closeAdmission()
        DiagnosticsLog.shared.record(component: .proxy, operation: .lifecycle, outcome: .cancelled)
        watcher?.stop()
        watcher = nil
        let runningIDs = await taskRunner.runningIDs()
        let shutdownRunIDs = (await taskStore.all())
            .filter { runningIDs.contains($0.id) }
            .compactMap { task in task.runs.last(where: { $0.finishedAt == nil })?.id.uuidString }
        interruptingTaskIDs.formUnion(runningIDs)
        for runID in shutdownRunIDs {
            await proxy?.unpinTaskStart(runID: runID)
        }
        for taskID in runningIDs {
            await taskRunner.stop(taskID: taskID)
        }
        for _ in 0..<30 {
            let remaining = Set(await taskRunner.runningIDs()).intersection(runningIDs)
            if remaining.isEmpty { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let stillRunning = Set(await taskRunner.runningIDs()).intersection(runningIDs)
        var pausedCount = 0
        for taskID in runningIDs {
            if let task = await taskStore.task(id: taskID),
               var interrupted = Self.interruptedTasks(in: [task], running: [], now: Date()).first,
               interrupted != task {
                if !stillRunning.contains(taskID) {
                    let gitState = await GitProbe.repositoryState(at: interrupted.repoPath)
                    if let runIndex = interrupted.runs.indices.last {
                        interrupted.runs[runIndex].headSHA = gitState?.headSHA
                        interrupted.runs[runIndex].actualBranch = gitState?.branch
                    }
                }
                await taskStore.update(interrupted)
                pausedCount += 1
                await autoLog.write("lifecycle", "paused interrupted task \(Self.taskLabel(interrupted)) for shutdown")
            }
            repositoryLeases.removeValue(forKey: taskID)
            if let alias = taskAccountLeases.removeValue(forKey: taskID) {
                await store.releaseRoutingLease(alias)
            }
        }
        interruptingTaskIDs.subtract(runningIDs)
        await autoLog.write("lifecycle", "engine stop: paused \(pausedCount) running task(s) for shutdown")
        RuntimeHandoff.clearProxyURL()
        await proxy?.stop()
        proxy = nil
        await telemetry.flush()
        await store.flushPendingUsage()
        await BridgedUsageStore.shared.flush()
    }

    /// Reconcile our roster with CodexBar's live account list: add new, drop removed, keep our overlay.
    public func syncCodexBar() async {
        guard gatewayAccounts == nil else { return }
        await syncCodexBar(snapshot: CodexBarBridge.readManagedAccountsSnapshot())
    }

    func syncCodexBar(snapshot: Result<CodexBarBridge.ManagedAccountsSnapshot, CodexBarBridge.RosterReadError>) async {
        let directory = CutoverFiles.directory(in: supportDir)
        guard gatewayAccounts == nil, case .success(let snapshot) = snapshot,
              let lease = try? CutoverLock(directory: directory, exclusive: false) else { return }
        defer { withExtendedLifetime(lease) {} }
        var transferred: Set<String> = []
        do {
            if let journal = try CutoverJournal.read(in: directory), journal.status != .rolledBack, journal.importWriteStarted {
                transferred = Set(journal.imports.compactMap(\.codexID))
            }
        } catch { return }
        await reconcileManagedAccounts(
            AccountImporter.codexBarAccounts(snapshot.accounts).filter {
                !transferred.contains($0.credentialAccountID ?? $0.accountID)
            },
            presentAccountIDs: snapshot.accountIDs.union(transferred)
        )
    }

    func reconcileManagedAccounts(_ accounts: [Account], presentAccountIDs: Set<String>) async {
        for account in accounts {
            await store.reconcileManagedAccount(account, presentAccountIDs: presentAccountIDs)
        }
        let removal = await store.reconcileManagedWithTelemetry(present: presentAccountIDs)
        needsLoginNotified.subtract(removal.removedAliases)
        for telemetryID in removal.removedTelemetryIDs {
            await telemetry.purge(accountTelemetryID: telemetryID)
        }
        await recoverBlockedAuthentication()
        emit(.snapshotChanged)
        await scheduleResetCreditStatusRefresh()
    }

    public func snapshot() async -> EngineSnapshot {
        let activity = await proxy?.activity()
        let settings = await settingsStore.get()
        let routingState = verifiedRoutingState(settings: settings)
        let warmupSummary = await warmupService.lastSummary()
        let currentGatewayAccounts = gatewayAccounts
        let accounts: [Account]
        let activeAlias: String?
        let stickyAlias: String?
        let strategy: RotationStrategy
        let drainingAliases: Set<String>
        let routingEngine: CodexRoutingEngine
        if let currentGatewayAccounts {
            let (roster, pinned) = await currentGatewayAccounts.rosterAndPinnedAlias()
            accounts = roster
            activeAlias = nil
            stickyAlias = pinned
            strategy = .roundRobin
            drainingAliases = []
            routingEngine = .gateway
        } else {
            accounts = await store.all()
            activeAlias = await store.activeAlias()
            stickyAlias = await store.stickyAlias()
            strategy = await store.strategy
            drainingAliases = await store.currentDrainingAliases()
            routingEngine = .legacy
        }
        return EngineSnapshot(
            accounts: accounts,
            activeAlias: activeAlias,
            stickyAlias: stickyAlias,
            proxyURL: await proxy?.proxyURL(),
            strategy: strategy,
            servedCount: activity?.servedCount ?? 0,
            lastActivityAt: activity?.lastAt,
            lastActivityAlias: activity?.lastAlias,
            routingState: routingState,
            warmupSummary: warmupSummary,
            warmupInProgress: warmupInProgress,
            resetCreditStatuses: await sanitizedResetCreditStatuses(),
            tasks: await taskStore.all(),
            runningTaskIDs: await taskRunner.runningIDs(),
            schedulingReasons: schedulingReasons,
            drainingAliases: drainingAliases,
            routingEngine: routingEngine
        )
    }

    /// Refreshes the reset-credit cache before returning the snapshot published by Settings.
    /// Keep generic event-driven snapshots on `snapshot()` so task activity does not trigger
    /// reset-credit network requests.
    public func settingsSnapshot() async -> EngineSnapshot {
        await scheduleResetCreditStatusRefresh()
        return await snapshot()
    }

    /// Analytics-enriched view of the whole pool for the usage monitor UI.
    public func usageOverview() async -> PoolUsageOverview {
        let settings = await settingsStore.get()
        let accounts = gatewayAccounts == nil ? await store.activeAccounts() : await gatewayAccounts?.all() ?? []
        return UsageOverviewBuilder.build(
            accounts: accounts,
            activeAlias: gatewayAccounts == nil ? await store.activeAlias() : nil,
            drainingAliases: gatewayAccounts == nil ? await store.currentDrainingAliases() : [],
            smartSwitchEnabled: gatewayAccounts == nil && settings.smartSwitchEnabled
        )
    }

    /// Returns the opt-in metadata dashboard snapshot without exposing the
    /// telemetry store or any raw request data to the app target.
    public func usageAnalytics(
        range: UsageTelemetryRange,
        includeArchivedHistory: Bool = false
    ) async -> UsageAnalyticsDerivedSnapshot {
        let accounts = await store.all()
        let telemetrySnapshot = await telemetry.snapshot(range: range)
        let rangeStart = telemetrySnapshot.rangeStart
        let taskRuns = (await taskStore.all()).flatMap(\.runs).compactMap { run -> UsageTelemetryTaskBoardRun? in
            if let rangeStart, let finishedAt = run.finishedAt, finishedAt < rangeStart {
                return nil
            }
            return UsageTelemetryTaskBoardRun(
                runID: run.id,
                startedAt: run.startedAt,
                finishedAt: run.finishedAt,
                outcome: run.outcome,
                inputTokens: run.inputTokens,
                cachedInputTokens: run.cachedTokens,
                outputTokens: run.outputTokens,
                retryCount: 0,
                modelFallbackCount: 0
            )
        }
        return UsageAnalytics.derive(
            snapshot: telemetrySnapshot,
            accounts: accounts,
            scope: includeArchivedHistory ? .all : .active,
            taskRuns: taskRuns
        )
    }

    public func metadataTelemetryEnabled() async -> Bool {
        await settingsStore.metadataTelemetryEnabled()
    }

    public func clearMetadataTelemetry() async {
        await telemetry.clear()
        emit(.snapshotChanged)
    }

    /// Token usage recovered from each account's local codex session logs (last 7 days),
    /// cached briefly so dashboard refreshes do not rescan the disk every tick.
    public func localUsageAttribution(forceRefresh: Bool = false) async -> LocalUsageAttribution {
        if !forceRefresh, let cache = localUsageCache,
           Date().timeIntervalSince(cache.generatedAt) < Self.localUsageCacheTTL {
            return cache.value
        }
        let accounts = await store.activeAccounts()
        // Managed homes attribute 1:1. Standalone accounts all share ~/.codex, so their
        // history is only attributable when exactly one standalone account exists.
        var byHome: [String: [String]] = [:]
        for account in accounts where account.routingEnabled || account.needsLogin == false {
            let home = account.managedHomePath ?? SessionUsageScanner.defaultHome().path
            byHome[home, default: []].append(account.alias)
        }
        let scanStart = Date()
        let homeKeys = Array(byHome.keys)
        let scanned = await withTaskGroup(
            of: (String, LocalUsageTotals).self,
            returning: [String: LocalUsageTotals].self
        ) { group in
            for home in homeKeys {
                group.addTask(priority: .utility) {
                    (home, SessionUsageScanner.scan(home: URL(fileURLWithPath: home), days: 7, now: scanStart))
                }
            }
            var out: [String: LocalUsageTotals] = [:]
            for await (home, totals) in group { out[home] = totals }
            return out
        }
        var attributed: [String: LocalUsageTotals] = [:]
        var unattributed: LocalUsageTotals?
        for (home, aliases) in byHome {
            guard let totals = scanned[home] else { continue }
            if aliases.count == 1, let alias = aliases.first {
                attributed[alias] = totals
            } else if totals.sessionCount > 0 {
                unattributed = totals
            }
        }
        let value = LocalUsageAttribution(attributed: attributed, unattributed: unattributed)
        localUsageCache = (generatedAt: Date(), value: value)
        return value
    }

    private static let localUsageCacheTTL: TimeInterval = 60

    /// Moves an account within the priority ranking; `toIndex` 0 is the top rank.
    @discardableResult
    public func reorderRank(
        _ alias: String,
        toIndex: Int,
        expectedEngine: CodexRoutingEngine? = nil
    ) async -> String? {
        let currentGatewayAccounts = gatewayAccounts
        let currentEngine: CodexRoutingEngine = currentGatewayAccounts == nil ? .legacy : .gateway
        if let expectedEngine, expectedEngine != currentEngine {
            emit(.snapshotChanged)
            return nil
        }
        if let currentGatewayAccounts {
            do {
                try await currentGatewayAccounts.reorderAccount(alias, toIndex: toIndex)
                emit(.snapshotChanged)
                return nil
            } catch is CancellationError {
                return nil
            } catch {
                emit(.snapshotChanged)
                return (error as? GatewayCodexAccountsError)?.errorDescription
                    ?? (error as? GatewayError)?.localizedDescription
                    ?? "The gateway request failed."
            }
        }
        await store.reorderAccount(alias, toIndex: toIndex)
        emit(.snapshotChanged)
        return nil
    }

    /// Applies a full drag-and-drop ranking (top rank first) from the menu bar or reorder sheet.
    @discardableResult
    public func applyRanking(
        _ orderedAliases: [String],
        expectedEngine: CodexRoutingEngine? = nil
    ) async -> String? {
        let currentGatewayAccounts = gatewayAccounts
        let currentEngine: CodexRoutingEngine = currentGatewayAccounts == nil ? .legacy : .gateway
        if let expectedEngine, expectedEngine != currentEngine {
            emit(.snapshotChanged)
            return nil
        }
        if let currentGatewayAccounts {
            do {
                try await currentGatewayAccounts.applyRanking(orderedAliases)
                emit(.snapshotChanged)
                return nil
            } catch is CancellationError {
                return nil
            } catch {
                emit(.snapshotChanged)
                return (error as? GatewayCodexAccountsError)?.errorDescription
                    ?? (error as? GatewayError)?.localizedDescription
                    ?? "The gateway request failed."
            }
        }
        await store.applyRanking(orderedAliases)
        emit(.snapshotChanged)
        return nil
    }

    /// Performs a fresh authoritative check of routing/priority state before clearing a
    /// pending recovery gate. In gateway mode, verifies live reachability, disk-vs-live
    /// parity, and any pending rollback expectations.
    public func verifyAuthoritativeRoutingState(explicitAdoption: Bool = false) async -> Bool {
        if let currentGatewayAccounts = gatewayAccounts {
            return await currentGatewayAccounts.verifyAuthoritativeRoutingState(
                explicitAdoption: explicitAdoption
            )
        }
        return !Task.isCancelled
    }

    /// Read-only check indicating whether live gateway reachability and disk-vs-live parity
    /// hold so the UI may offer explicit user confirmation to adopt the current order.
    public func canExplicitlyAdoptGatewayRoutingState() async -> Bool {
        if let currentGatewayAccounts = gatewayAccounts {
            return await currentGatewayAccounts.canExplicitlyAdoptRoutingState()
        }
        return false
    }

    public func refreshResetCreditStatuses(aliases: Set<String>? = nil) async {
        await refreshResetCreditsAndEmitSnapshot(aliases: aliases)
    }

    private func refreshResetCreditsAndEmitSnapshot(aliases: Set<String>? = nil) async {
        _ = await archiveDueAccounts()
        await quotaResetCoordinator.refreshCredits(aliases: aliases)
        emit(.snapshotChanged)
    }

    private func scheduleResetCreditStatusRefresh(aliases: Set<String>? = nil) async {
        resetRefreshGeneration = await quotaResetCoordinator.reserveOperationGeneration()
        resetRefreshPending = true
        if let aliases, !resetRefreshAllAccounts {
            resetRefreshAliases.formUnion(aliases)
        } else {
            resetRefreshAllAccounts = true
            resetRefreshAliases.removeAll()
        }
        guard resetRefreshTask == nil else { return }
        resetRefreshTask = Task { [weak self] in
            await self?.drainResetCreditStatusRefreshes()
        }
    }

    static let resetRefreshFailureBackoffNanoseconds: UInt64 = 60_000_000_000

    private func drainResetCreditStatusRefreshes() async {
        while resetRefreshPending {
            let generation = resetRefreshGeneration
            let aliases = resetRefreshAllAccounts ? nil : resetRefreshAliases
            resetRefreshPending = false
            resetRefreshAllAccounts = false
            resetRefreshAliases.removeAll()
            // Offline, every request fails in milliseconds. Skip the requests and let the
            // backoff below pace the retries instead of spinning on the failure.
            let committed: Bool
            if networkCheck() {
                committed = await quotaResetCoordinator.refreshCredits(aliases: aliases, generation: generation)
            } else {
                committed = false
            }
            if !committed {
                await quotaResetCoordinator.waitForInFlightResets()
                // A superseded refresh retries at once. A refresh that was still current
                // genuinely failed (offline, HTTP error), so retrying immediately would
                // loop at full speed; wait before the next attempt.
                if await quotaResetCoordinator.isLatestRefreshGeneration(generation), !resetRefreshPending {
                    try? await Task.sleep(nanoseconds: Self.resetRefreshFailureBackoffNanoseconds)
                    guard !Task.isCancelled else { break }
                }
                await scheduleResetCreditStatusRefresh(aliases: aliases)
            } else if generation == resetRefreshGeneration {
                emit(.snapshotChanged)
            }
        }
        resetRefreshTask = nil
    }

    public func settingsDidChange(
        from previous: Settings,
        to current: Settings,
        publish: (@Sendable () async -> Void)? = nil
    ) async {
        DiagnosticsLog.shared.record(component: .settings, operation: .configuration, outcome: .changed)
        await publish?()
        // SettingsStore is shared with the agent CLI. Keep the live engine's
        // actor caches in step with an external update instead of waiting for
        // a process restart (the proxy also reads SettingsStore per request).
        if previous.rotationStrategy != current.rotationStrategy {
            await store.setStrategy(current.rotationStrategy)
        }
        if previous.metadataTelemetryEnabled != current.metadataTelemetryEnabled {
            await telemetry.setEnabled(current.metadataTelemetryEnabled)
            if !current.metadataTelemetryEnabled { await telemetry.prune() }
        }
        let smartSwitchChanged = previous.smartSwitchEnabled != current.smartSwitchEnabled
        if smartSwitchChanged {
            if current.smartSwitchEnabled {
                // Enabling Smart Switch establishes a fresh baseline for every
                // active account immediately. A first reading remains Learning
                // until a subsequent same-window reading can be compared.
                await pollUsage(activeOnly: false, settingsOverride: current)
            } else {
                // Drain state is runtime-only and must not survive an opt-out.
                await store.setDrainingAliases([])
            }
            emit(.snapshotChanged)
        }
        let resetPolicyChanged = previous.automaticallyResetExhaustedAccounts
            != current.automaticallyResetExhaustedAccounts
            || previous.automaticallyResetExpiringCredits
            != current.automaticallyResetExpiringCredits
            || previous.autoResetProtectedAccounts != current.autoResetProtectedAccounts
        guard resetPolicyChanged else { return }
        emit(.snapshotChanged)
        await scheduleResetCreditStatusRefresh()
    }

    public func resetQuota(alias: String, trigger: ResetTrigger) async -> ResetAttemptResult {
        _ = await archiveDueAccounts()
        let result = await quotaResetCoordinator.reset(alias: alias, trigger: trigger)
        await quotaResetCoordinator.refreshCredits(aliases: [alias])
        emit(.snapshotChanged)
        return result
    }

    func proxyAutomaticResetHandler() -> @Sendable (String) async -> ResetAttemptResult {
        let coordinator = quotaResetCoordinator
        return { alias in
            await coordinator.reset(alias: alias, trigger: .automatic)
        }
    }

    static func freshAlternative(
        store: AccountStore,
        usage: any UsageFetching,
        currentAlias: String,
        allowedAliases: [String]?
    ) async -> Account? {
        await FreshAlternativeResolver.resolve(
            store: store,
            usage: usage,
            currentAlias: currentAlias,
            allowedAliases: allowedAliases
        )
    }

    private func sanitizedResetCreditStatuses() async -> [String: AccountResetCreditStatus] {
        let coordinatorStatuses = await quotaResetCoordinator.cachedStatuses()
        let snapshots = await quotaResetCoordinator.cachedCreditSnapshots()
        var result: [String: AccountResetCreditStatus] = [:]
        let accounts = gatewayAccounts == nil ? await store.activeAccounts() : await gatewayAccounts?.all() ?? []
        for account in accounts {
            switch coordinatorStatuses[account.alias] {
            case .refreshing:
                result[account.alias] = .loading
            case .ready:
                guard let snapshot = snapshots[account.alias] else {
                    result[account.alias] = .unavailable
                    continue
                }
                result[account.alias] = snapshot.availableCount > 0
                    ? .available(count: snapshot.availableCount, earliestExpiry: snapshot.earliestAvailable?.expiresAt)
                    : .noCredit
            case .failed:
                result[account.alias] = account.needsLogin || account.accessToken.isEmpty
                    ? .unavailable
                    : .networkFailure
            case .idle, nil:
                result[account.alias] = .unavailable
            }
        }
        return result
    }

    public func tasks() async -> [AutomationTask] {
        await taskStore.all()
    }

    public func runLogURL(taskID: UUID, runNumber: Int) async -> URL? {
        guard let task = await taskStore.task(id: taskID),
              let run = task.runs.first(where: { $0.logFileName == "run-\(runNumber).log" }) else {
            return nil
        }
        let fileName = run.logFileName
        guard !fileName.isEmpty, URL(fileURLWithPath: fileName).lastPathComponent == fileName else { return nil }
        let url = task.taskDirURL(supportDir: supportDir).appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public func planDocument(taskID: UUID) async -> String? {
        guard let task = await taskStore.task(id: taskID) else { return nil }
        let url = URL(fileURLWithPath: task.repoPath, isDirectory: true)
            .appendingPathComponent(task.planRelativePath)
        return await Task.detached(priority: .utility) {
            try? String(contentsOf: url, encoding: .utf8)
        }.value
    }

    static func interruptedTasks(
        in tasks: [AutomationTask],
        running runningIDs: Set<UUID>,
        now: Date = Date()
    ) -> [AutomationTask] {
        tasks.map { task in
            guard task.column == .inProgress,
                  task.phase == .planning || task.phase == .running,
                  !runningIDs.contains(task.id),
                  let runIndex = task.runs.indices.last,
                  task.runs[runIndex].finishedAt == nil else {
                return task
            }
            var recovered = task
            recovered.runs[runIndex].finishedAt = now
            recovered.runs[runIndex].outcome = "interrupted"
            recovered.phase = .pausedQuota
            recovered.updatedAt = now
            return recovered
        }
    }

    private static func shortID(_ id: UUID) -> String {
        String(id.uuidString.lowercased().prefix(8))
    }

    private static func oneLine(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func taskLabel(_ task: AutomationTask) -> String {
        "\(oneLine(task.title)) [\(shortID(task.id))]"
    }

    private static func aliasList(_ aliases: [String]) -> String {
        aliases.map(oneLine).joined(separator: ", ")
    }

    private static func shortDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d HH:mm"
        return formatter.string(from: date)
    }

    private static func errorExcerpt(_ value: String) -> String {
        String(oneLine(value).prefix(120))
    }

    public func addTask(_ task: AutomationTask) async {
        await autoLog.write("api", "addTask \(Self.taskLabel(task))")
        await taskStore.add(task)
        emit(.snapshotChanged)
        await automationTick()
    }

    public func updateTask(_ task: AutomationTask) async {
        await autoLog.write("api", "updateTask \(Self.taskLabel(task))")
        await taskStore.update(task)
        emit(.snapshotChanged)
        await automationTick()
    }

    public func removeTask(id: UUID) async {
        let task = await taskStore.task(id: id)
        let openRunIDs = task?.runs.filter { $0.finishedAt == nil }.map(\.id) ?? []
        if let task {
            await autoLog.write("api", "removeTask \(Self.taskLabel(task))")
        }
        let wasRunning = await taskRunner.runningIDs().contains(id)
        for runID in openRunIDs {
            await proxy?.unpinTaskStart(runID: runID.uuidString)
        }
        await taskStore.remove(id: id)
        if wasRunning { await taskRunner.stop(taskID: id) }
        if let task {
            try? FileManager.default.removeItem(at: task.taskDirURL(supportDir: supportDir))
        }
        emit(.snapshotChanged)
    }

    public func archiveTask(id: UUID) async {
        guard let task = await taskStore.task(id: id),
              task.column == .done || task.phase == .failed else { return }
        await taskStore.archive(id: id)
        schedulingReasons.removeValue(forKey: id.uuidString)
        emit(.snapshotChanged)
    }

    public func archiveAllDone() async {
        _ = await taskStore.archiveAllDone()
        emit(.snapshotChanged)
    }

    public func restoreTask(id: UUID) async {
        await taskStore.restore(id: id)
        emit(.snapshotChanged)
    }

    public func duplicateTask(id: UUID) async {
        _ = await taskStore.duplicate(id: id)
        emit(.snapshotChanged)
    }

    public func moveTask(id: UUID, to column: TaskColumn, index: Int) async {
        if let task = await taskStore.task(id: id) {
            await autoLog.write("api", "moveTask \(Self.taskLabel(task)) to \(column.rawValue)")
        }
        let isRunning = await taskRunner.runningIDs().contains(id)
        await taskStore.move(id: id, to: column, index: index)
        if !isRunning, column == .todo || column == .queued,
           var task = await taskStore.task(id: id) {
            task.phase = .idle
            task.updatedAt = Date()
            await taskStore.update(task)
        }
        emit(.snapshotChanged)
        await automationTick()
    }

    public func stopTask(id: UUID) async {
        guard var task = await taskStore.task(id: id) else { return }
        await autoLog.write("api", "stopTask \(Self.taskLabel(task))")
        task.phase = .stopped
        task.updatedAt = Date()
        await taskStore.update(task)
        await taskRunner.stop(taskID: id)
        emit(.snapshotChanged)
    }

    public func runTaskNow(id: UUID) async -> TaskRunNowResult {
        await runTaskNow(id: id, inProgressIndex: nil)
    }

    public func runTaskNow(id: UUID, inProgressIndex: Int?) async -> TaskRunNowResult {
        guard gatewayAccounts == nil else {
            return .blocked(reason: "Account-scoped Task Board runs require legacy routing")
        }
        guard var task = await taskStore.task(id: id) else { return .blocked(reason: "Task not found") }
        guard task.archivedAt == nil else {
            return .blocked(reason: "Archived tasks must be restored before running")
        }
        await autoLog.write("api", "runTaskNow \(Self.taskLabel(task))")
        if task.phase == .failed || task.phase == .stopped || task.phase == .retryWaiting {
            // A deliberate manual retry earns a fresh bounded retry budget.
            task.retryAttempts = 0
            task.nextRetryAt = nil
            task.updatedAt = Date()
            await taskStore.update(task)
        }
        let runningIDs = await taskRunner.runningIDs()
        guard !runningIDs.contains(id), !schedulingTaskIDs.contains(id) else {
            return .blocked(reason: "Task is already running")
        }
        guard !Self.repositoryIsBusy(
            for: task,
            tasks: await taskStore.all(),
            runningIDs: runningIDs,
            schedulingIDs: schedulingTaskIDs,
            leasedRepositories: repositoryLeases
        ) else {
            await autoLog.write("tick", "\(Self.taskLabel(task)) repo-busy")
            schedulingReasons[id.uuidString] = "Repository is busy"
            return .blocked(reason: "Repository is busy")
        }
        schedulingTaskIDs.insert(id)
        var reservationHeld = true
        defer {
            if reservationHeld { schedulingTaskIDs.remove(id) }
        }

        let settings = await settingsStore.get()
        let proxyURL = await proxy?.proxyURL()
        let allowedAliases = Self.allowedAliases(for: task, settings: settings)
        let occupiedCount = runningIDs.count + schedulingTaskIDs.count - 1
        let maximumConcurrent = max(1, min(4, settings.automationMaxConcurrent))
        let now = Date()
        let hydratedAccounts = await hydratedAutomationAccounts(aliases: allowedAliases)
        if let proxyURL,
           !allowedAliases.isEmpty,
           occupiedCount < maximumConcurrent,
           let account = Self.automationAccount(
               from: hydratedAccounts,
               settings: settings,
               now: now,
               drainingAliases: settings.smartSwitchEnabled ? await store.currentDrainingAliases() : []
           ) {
            switch await startTask(
                task,
                account: account,
                settings: settings,
                proxyURL: proxyURL,
                reservationHeld: true,
                preferredInProgressIndex: inProgressIndex
            ) {
            case .started:
                schedulingTaskIDs.remove(id)
                reservationHeld = false
                schedulingReasons.removeValue(forKey: id.uuidString)
                await automationTick()
                return .started
            case .failed:
                let reason = await taskStore.task(id: id)?.lastError ?? "Task could not start"
                schedulingReasons[id.uuidString] = reason
                return .blocked(reason: reason)
            case .unavailable:
                schedulingTaskIDs.remove(id)
                reservationHeld = false
                let reason = "Task became unavailable during launch"
                schedulingReasons[id.uuidString] = reason
                return .blocked(reason: reason)
            }
        } else if !allowedAliases.isEmpty {
            let reasons = Self.accountEligibilityReasons(
                aliases: allowedAliases,
                accounts: hydratedAccounts,
                settings: settings,
                now: now
            )
            await autoLog.write(
                "tick",
                "\(Self.taskLabel(task)) no eligible account among [\(Self.aliasList(allowedAliases))] (reasons per alias: \(reasons))"
            )
        }

        let queueReason: String
        if proxyURL == nil {
            queueReason = "Proxy is unavailable"
        } else if allowedAliases.isEmpty {
            queueReason = "No accounts configured"
        } else if occupiedCount >= maximumConcurrent {
            queueReason = "Waiting for an available run slot"
        } else {
            queueReason = Self.accountEligibilityReasons(
                aliases: allowedAliases,
                accounts: hydratedAccounts,
                settings: settings,
                now: now
            )
        }
        let queueIndex = await taskStore.tasks(in: .queued).count
        await taskStore.move(id: id, to: .queued, index: queueIndex)
        if var queued = await taskStore.task(id: id) {
            queued.phase = .idle
            queued.updatedAt = Date()
            await taskStore.update(queued)
        }
        schedulingReasons[id.uuidString] = queueReason
        DiagnosticsLog.shared.record(component: .tasks, operation: .taskQueue, outcome: .changed, code: proxyURL == nil ? .unavailable : occupiedCount >= maximumConcurrent ? .busy : .none, correlationID: id, count: queueIndex + 1)
        emit(.snapshotChanged)
        return .queued(reason: queueReason)
    }

    public func requeueTask(id: UUID) async {
        guard var task = await taskStore.task(id: id) else { return }
        let queueIndex = await taskStore.tasks(in: .queued).count
        task.column = .queued
        task.phase = .idle
        task.orderIndex = queueIndex
        task.retryAttempts = 0
        task.nextRetryAt = nil
        task.updatedAt = Date()
        await taskStore.update(task)
        schedulingReasons.removeValue(forKey: id.uuidString)
        DiagnosticsLog.shared.record(component: .tasks, operation: .taskQueue, outcome: .changed, correlationID: id, count: queueIndex + 1)
        await autoLog.write("api", "requeueTask \(Self.taskLabel(task))")
        emit(.snapshotChanged)
        await automationTick()
    }

    public func exportPrompt(id: UUID) async -> String? {
        guard let task = await taskStore.task(id: id) else { return nil }
        let planURL = URL(fileURLWithPath: task.repoPath, isDirectory: true)
            .appendingPathComponent(task.planRelativePath)
        let planDoc = try? String(contentsOf: planURL, encoding: .utf8)
        return TaskPrompt.export(task: task, planDoc: planDoc)
    }

    // MARK: - Actions

    public func setPriority(_ alias: String, priority: Int) async {
        if let gatewayAccounts {
            do { try await gatewayAccounts.setPriority(priority, alias: alias) }
            catch { return }
        } else {
            await store.setPriority(alias, priority: priority)
        }
        emit(.snapshotChanged)
        await scheduleResetCreditStatusRefresh()
    }

    public func switchTo(_ alias: String) async {
        guard gatewayAccounts == nil else { return }
        // Manual action implies the user saw the account state; a later break may notify again.
        needsLoginNotified.remove(alias)
        await store.setActive(alias)
        emit(.snapshotChanged)
        await scheduleResetCreditStatusRefresh()
    }

    @discardableResult
    public func toggleStickyAccount(_ alias: String, expectedEngine: CodexRoutingEngine? = nil) async -> String? {
        let currentGatewayAccounts = gatewayAccounts
        let currentEngine: CodexRoutingEngine = currentGatewayAccounts == nil ? .legacy : .gateway
        if let expectedEngine, expectedEngine != currentEngine {
            emit(.snapshotChanged)
            return nil
        }
        if let currentGatewayAccounts {
            do {
                _ = try await currentGatewayAccounts.togglePin(alias: alias)
                emit(.snapshotChanged)
                return nil
            } catch is CancellationError {
                return nil
            } catch {
                emit(.snapshotChanged)
                return (error as? GatewayCodexAccountsError)?.errorDescription
                    ?? (error as? GatewayError)?.localizedDescription
                    ?? "The gateway request failed."
            }
        }
        needsLoginNotified.remove(alias)
        _ = await store.toggleStickyAlias(alias)
        emit(.snapshotChanged)
        return nil
    }

    @discardableResult
    public func setAccountRouting(
        _ alias: String,
        enabled: Bool,
        expectedEngine: CodexRoutingEngine? = nil
    ) async -> String? {
        let currentGatewayAccounts = gatewayAccounts
        let currentEngine: CodexRoutingEngine = currentGatewayAccounts == nil ? .legacy : .gateway
        if let expectedEngine, expectedEngine != currentEngine {
            emit(.snapshotChanged)
            return nil
        }
        if let currentGatewayAccounts {
            do {
                try await currentGatewayAccounts.setDisabled(!enabled, alias: alias)
                emit(.snapshotChanged)
                return nil
            } catch is CancellationError {
                return nil
            } catch {
                emit(.snapshotChanged)
                return (error as? GatewayCodexAccountsError)?.errorDescription
                    ?? (error as? GatewayError)?.localizedDescription
                    ?? "The gateway request failed."
            }
        } else {
            await store.setRoutingEnabled(alias, enabled: enabled)
        }
        emit(.snapshotChanged)
        return nil
    }

    /// Archives due paused accounts using the same store transaction as manual
    /// archive. Leases and group-owned pauses defer archival while preserving
    /// the persisted pause timestamp.
    @discardableResult
    public func archiveDueAccounts(now: Date? = nil) async -> [Account] {
        guard gatewayAccounts == nil else { return [] }
        let leasedAliases = Set(taskAccountLeases.values).union(await store.routingLeaseAliases())
        let groupsURL = AppPaths.accountGroupsFile(supportDir: supportDir)
        guard let accountGroups = AccountGroupStore(validating: groupsURL) else { return [] }
        let archived = await store.archiveDueAccounts(
            now: now,
            leasedAliases: leasedAliases,
            protectedAliases: accountGroups.allGroupPausedMemberKeys(provider: "codex")
        )
        if !archived.isEmpty { emit(.snapshotChanged) }
        return archived
    }

    /// Manual archive entry point. A leased Task Board account requires an
    /// explicit confirmation before it is removed from future selection. The
    /// current in-flight attempt keeps its lease and may finish normally.
    public func archiveAccount(alias: String, confirmed: Bool = false, now: Date? = nil) async -> AccountArchiveResult {
        guard gatewayAccounts == nil else { return .accountUnavailable }
        guard await store.account(alias) != nil else { return .accountUnavailable }
        let storeLeases = await store.routingLeaseAliases()
        let leased = taskAccountLeases.values.contains(alias)
            || storeLeases.contains(alias)
        guard !leased || confirmed else { return .confirmationRequired(alias: alias) }
        guard let archived = await store.archive(alias: alias, now: now) else {
            return .accountUnavailable
        }
        emit(.snapshotChanged)
        return .archived(archived)
    }

    public func restoreAccount(alias: String, now: Date? = nil) async -> Account? {
        guard gatewayAccounts == nil else { return nil }
        let restored = await store.restore(alias: alias, now: now)
        if restored != nil { emit(.snapshotChanged) }
        return restored
    }

    public func removeStandaloneAccount(alias: String) async -> StandaloneAccountRemovalResult {
        guard gatewayAccounts == nil else { return .accountUnavailable }
        return await removeStandaloneAccount(
            alias: alias,
            externalAccountIDs: Self.externalCredentialAccountIDs(),
            recheckExternalAccountIDs: Self.externalCredentialAccountIDs
        )
    }

    func removeStandaloneAccount(
        alias: String,
        externalAccountIDs: Set<String>?,
        recheckExternalAccountIDs: @Sendable () -> Set<String>? = { [] }
    ) async -> StandaloneAccountRemovalResult {
        let operationID = UUID()
        DiagnosticsLog.shared.record(
            component: .accounts,
            operation: .removeAccount,
            outcome: .started,
            correlationID: operationID
        )
        guard let account = await store.account(alias) else {
            DiagnosticsLog.shared.record(
                component: .accounts,
                operation: .removeAccount,
                outcome: .failed,
                level: .warning,
                code: .notFound,
                correlationID: operationID
            )
            return .accountUnavailable
        }
        guard StandaloneAccountRemoval.ownsCredentialSource(account, supportDirectory: supportDir) else {
            DiagnosticsLog.shared.record(
                component: .accounts,
                operation: .removeAccount,
                outcome: .skipped,
                level: .warning,
                code: .unavailable,
                correlationID: operationID
            )
            return .externalCredentialOwner
        }
        guard let externalAccountIDs else {
            DiagnosticsLog.shared.record(
                component: .accounts,
                operation: .removeAccount,
                outcome: .failed,
                level: .error,
                code: .unavailable,
                correlationID: operationID
            )
            return .failed
        }
        let credentialOwnerID = account.credentialAccountID ?? account.accountID
        guard !externalAccountIDs.contains(credentialOwnerID) else {
            DiagnosticsLog.shared.record(
                component: .accounts,
                operation: .removeAccount,
                outcome: .skipped,
                level: .warning,
                code: .busy,
                correlationID: operationID
            )
            return .externalCredentialOwner
        }
        do {
            let homesLock = try StandaloneHomesLock.acquire(supportDirectory: supportDir)
            defer { homesLock.release() }
            let quarantine = try StandaloneAccountRemoval.quarantineHomes(
                account: account,
                supportDirectory: supportDir,
                lock: homesLock
            )
            guard let latestExternalAccountIDs = recheckExternalAccountIDs() else {
                try quarantine.restore()
                DiagnosticsLog.shared.record(
                    component: .accounts,
                    operation: .removeAccount,
                    outcome: .failed,
                    level: .error,
                    code: .unavailable,
                    correlationID: operationID
                )
                return .failed
            }
            guard !latestExternalAccountIDs.contains(credentialOwnerID) else {
                try quarantine.restore()
                DiagnosticsLog.shared.record(
                    component: .accounts,
                    operation: .removeAccount,
                    outcome: .skipped,
                    level: .warning,
                    code: .busy,
                    correlationID: operationID
                )
                return .externalCredentialOwner
            }
            let removal = await store.removeWithTelemetryAtomically(
                alias,
                expectedTelemetryID: account.telemetryID,
                expectedAccountID: account.accountID,
                expectedCredentialSource: account.credentialSource
            )
            guard case .removed(let details) = removal else {
                try quarantine.restore()
                DiagnosticsLog.shared.record(
                    component: .accounts,
                    operation: .removeAccount,
                    outcome: .failed,
                    level: .error,
                    code: removal == .accountNotFound ? .notFound : (removal == .accountChanged ? .busy : .io),
                    correlationID: operationID
                )
                return removal == .accountNotFound ? .accountUnavailable : .failed
            }
            for telemetryID in details.removedTelemetryIDs {
                await telemetry.purge(accountTelemetryID: telemetryID)
            }
            var collapsePreferences = MenuAccountCollapseStore(url: AppPaths.menuCollapseFile(supportDir: supportDir))
            collapsePreferences.removePreference(for: alias)
            var accountGroups = AccountGroupStore(url: AppPaths.accountGroupsFile(supportDir: supportDir))
            accountGroups.removeMember(alias, provider: "codex")
            needsLoginNotified.remove(alias)
            emit(.snapshotChanged)
            await scheduleResetCreditStatusRefresh()
            DiagnosticsLog.shared.record(
                component: .accounts,
                operation: .removeAccount,
                outcome: .succeeded,
                correlationID: operationID,
                count: quarantine.count
            )
            return .removed(homeCount: quarantine.count)
        } catch StandaloneAccountRemovalError.sourceUnavailable {
            DiagnosticsLog.shared.record(
                component: .accounts,
                operation: .removeAccount,
                outcome: .failed,
                level: .warning,
                code: .notFound,
                correlationID: operationID
            )
            return .sourceUnavailable
        } catch StandaloneAccountRemovalError.busy {
            DiagnosticsLog.shared.record(
                component: .accounts,
                operation: .removeAccount,
                outcome: .failed,
                level: .warning,
                code: .busy,
                correlationID: operationID
            )
            return .failed
        } catch {
            DiagnosticsLog.shared.record(
                component: .accounts,
                operation: .removeAccount,
                outcome: .failed,
                level: .error,
                code: DiagnosticCode.classify(error),
                correlationID: operationID
            )
            return .failed
        }
    }

    private static func externalCredentialAccountIDs() -> Set<String>? {
        var accountIDs = Set<String>()
        switch CodexBarBridge.readManagedAccountsSnapshot() {
        case .success(let snapshot):
            accountIDs.formUnion(snapshot.accountIDs)
        case .failure(.absent):
            break
        case .failure:
            return nil
        }
        if let current = AccountImporter.currentCodexAccount(), !current.accountID.isEmpty {
            accountIDs.insert(current.accountID)
        }
        accountIDs.formUnion(
            AccountImporter.existingCodexAuthAccounts()
                .map(\.accountID)
                .filter { !$0.isEmpty }
        )
        return accountIDs
    }

    public func setMetadataTelemetryEnabled(_ enabled: Bool) async {
        _ = await settingsStore.setMetadataTelemetryEnabled(enabled)
        await telemetry.setEnabled(enabled)
        if !enabled { await telemetry.prune() }
        emit(.snapshotChanged)
    }

    public func setStrategy(_ s: RotationStrategy) async {
        _ = await settingsStore.update { $0.rotationStrategy = s }
        await store.setStrategy(s)
        emit(.snapshotChanged)
        await scheduleResetCreditStatusRefresh()
    }

    public func setAutomaticRouting(_ enabled: Bool, proxyURL override: URL? = nil) async throws {
        let settings = await settingsStore.get()
        if enabled {
            let runningURL: URL?
            if let override {
                runningURL = override
            } else {
                runningURL = await proxy?.proxyURL()
            }
            guard let url = runningURL, url.host == "127.0.0.1", url.port == settings.proxyPort else {
                throw AppEngineError.proxyNotRunning
            }
            try configManager.enable(proxyURL: url)
        } else {
            try configManager.disable()
        }
        _ = await settingsStore.update { $0.routeCodexAutomatically = enabled }
        emit(.snapshotChanged)
    }

    public func repairAutomaticRouting(proxyURL override: URL? = nil) async throws {
        let settings = await settingsStore.get()
        let runningURL: URL?
        if let override {
            runningURL = override
        } else {
            runningURL = await proxy?.proxyURL()
        }
        guard let url = runningURL, url.host == "127.0.0.1", url.port == settings.proxyPort else {
            throw AppEngineError.proxyNotRunning
        }
        try configManager.repair(proxyURL: url)
        guard try configManager.state(proxyURL: url) == .enabled else {
            throw CodexConfigManagerError.damagedManagedBlock
        }
        _ = await settingsStore.update { $0.routeCodexAutomatically = true }
        emit(.snapshotChanged)
    }

    public func setAutomaticWarmup(_ enabled: Bool) async {
        _ = await settingsStore.update { $0.automaticallyWarmAccounts = enabled }
        emit(.snapshotChanged)
        if enabled, let url = await proxy?.proxyURL() {
            _ = await automaticWarmupTick(proxyURL: url)
        }
    }

    public func warmAllAccountsNow(proxyURL override: URL? = nil) async -> WarmupSummary {
        let runningURL: URL?
        if let override {
            runningURL = override
        } else {
            runningURL = await proxy?.proxyURL()
        }
        guard let url = runningURL else {
            return WarmupSummary(startedAt: Date(), finishedAt: Date(), failed: ["all": "proxy not running"])
        }
        guard networkCheck() else {
            return WarmupSummary(startedAt: Date(), finishedAt: Date(), skipped: ["all": "network unavailable"])
        }
        return await performWarmup(proxyURL: url, force: true)
    }

    /// Warm-up eligibility must see the same credentials the proxy would use: adopt CodexBar's
    /// fresher tokens for managed accounts so a stale store copy cannot silently starve warm-ups.
    private func warmupCandidates() async -> [Account] {
        if let gatewayAccounts { return await gatewayAccounts.all() }
        var candidates: [Account] = []
        for account in await store.activeAccounts() {
            if account.managedHomePath != nil, let hydrated = await store.hydrateFromManagedHome(account.alias) {
                candidates.append(hydrated)
            } else {
                candidates.append(account)
            }
        }
        return candidates
    }

    static func quotaWarmupEligible(_ account: Account, settings: Settings) -> Bool {
        !account.isArchived
            && account.routingEnabled
            && !account.isUsageLimitReached
            && !settings.warmupExcludedAccounts.contains(account.id)
            && !settings.warmupExcludedAccounts.contains(account.alias)
            && (account.accountID.isEmpty || !settings.warmupExcludedAccounts.contains(account.accountID))
    }

    /// Automatic warm-up may only spend quota on accounts the user has opted into:
    /// rotation participants (priority > 0) or automation-enabled accounts. Durable
    /// exclusions apply to both automatic and manual warm-up.
    static func autoWarmupEligible(_ account: Account, settings: Settings) -> Bool {
        quotaWarmupEligible(account, settings: settings)
            && (account.priority > 0 || settings.automationAccounts.contains(account.alias))
    }

    static func warmupSkipReason(_ account: Account, settings: Settings, now: Date = Date()) -> String? {
        if account.isArchived { return "archived" }
        if !account.routingEnabled { return "routing disabled" }
        if settings.warmupExcludedAccounts.contains(account.id)
            || settings.warmupExcludedAccounts.contains(account.alias)
            || (!account.accountID.isEmpty && settings.warmupExcludedAccounts.contains(account.accountID)) {
            return "warm-up excluded"
        }
        if let reason = QuotaWarmupService.skipReason(account, now: now) {
            return reason
        }
        if account.usage.contains(where: { $0.windowSeconds >= 604_800 && $0.usedPercent >= 100 }) {
            return "weekly quota exhausted"
        }
        if account.usage.contains(where: { $0.usedPercent >= 100 }) {
            return "quota exhausted"
        }
        let shortWindows = account.usage.filter { $0.windowSeconds > 0 && $0.windowSeconds < 604_800 }
        if shortWindows.isEmpty {
            return "no usage data"
        }
        if !shortWindows.allSatisfy({ $0.usedPercent == 0 }) {
            return "usage non-zero"
        }
        return nil
    }

    private func performWarmup(proxyURL: URL, force: Bool) async -> WarmupSummary {
        if gatewayAccounts != nil {
            await pollUsage(activeOnly: false)
        } else {
            _ = await archiveDueAccounts()
            _ = await store.expireCooldowns()
        }
        return await performWarmup(candidates: await warmupCandidates(), proxyURL: proxyURL, force: force, now: Date())
    }

    /// Runs the automatic path after reconciling all candidate usage that could have
    /// changed while the app was asleep or not running. The poller calls this after its
    /// ordinary refresh; tests and wake/relaunch callers can invoke it directly to make
    /// the catch-up ordering explicit.
    func automaticWarmupTick(
        proxyURL: URL,
        settings: Settings? = nil,
        now: Date = Date(),
        usageAlreadyRefreshed: Bool = false
    ) async -> WarmupSummary? {
        guard networkCheck() else { return nil }
        let currentSettings: Settings
        if let settings {
            currentSettings = settings
        } else {
            currentSettings = await settingsStore.get()
        }
        guard currentSettings.automaticallyWarmAccounts else { return nil }
        let preHydrationAccounts = gatewayAccounts == nil ? await store.activeAccounts() : []
        let staleManagedAliases = Set(
            preHydrationAccounts.compactMap { account -> String? in
                guard account.managedHomePath != nil,
                      JWT.isStale(account.accessToken, now: now) else { return nil }
                return account.alias
            }
        )
        let autoCandidates = (await warmupCandidates()).filter {
            Self.autoWarmupEligible($0, settings: currentSettings)
        }
        guard !autoCandidates.isEmpty else { return nil }

        // Hydrating managed homes above can replace an expired access token with
        // a fresher CodexBar-owned token. The poller's preceding Smart Switch
        // refresh may have skipped that account before hydration because it
        // rejected stale tokens. Refresh only those recovered aliases; fresh
        // candidates were already covered by the ordinary poll and must not
        // incur another request on every automatic tick.
        let eligibleAliases = Set(autoCandidates.map(\.alias))
        let aliasesToRefresh = usageAlreadyRefreshed
            ? eligibleAliases.intersection(staleManagedAliases)
            : eligibleAliases
        if !aliasesToRefresh.isEmpty {
            _ = await pollUsage(
                activeOnly: false,
                aliases: aliasesToRefresh,
                settingsOverride: currentSettings,
                now: now
            )
        }
        let refreshedCandidates = (await warmupCandidates()).filter {
            Self.autoWarmupEligible($0, settings: currentSettings)
        }
        guard await warmupService.hasDueAccount(in: refreshedCandidates, now: now) else { return nil }
        return await performWarmup(
            candidates: refreshedCandidates,
            proxyURL: proxyURL,
            force: false,
            now: now
        )
    }

    public func systemDidWake() async {
        await expireCooldownsAndNotify()
        guard networkCheck() else {
            emit(.snapshotChanged)
            return
        }
        await proactiveCredentialRenewalTick()
        let settings = await settingsStore.get()
        await pollUsage(activeOnly: !settings.smartSwitchEnabled)
        if settings.automaticallyWarmAccounts, let url = await proxy?.proxyURL() {
            _ = await automaticWarmupTick(
                proxyURL: url,
                settings: settings,
                usageAlreadyRefreshed: settings.smartSwitchEnabled
            )
        }
        emit(.snapshotChanged)
    }

    private func performWarmup(
        candidates: [Account],
        proxyURL: URL,
        force: Bool,
        now: Date
    ) async -> WarmupSummary {
        guard !warmupInProgress else {
            return WarmupSummary(startedAt: now, finishedAt: now, skipped: ["all": "warm-up already running"])
        }
        guard networkCheck() else {
            return WarmupSummary(startedAt: now, finishedAt: now, skipped: ["all": "network unavailable"])
        }
        warmupInProgress = true
        emit(.snapshotChanged)
        defer {
            warmupInProgress = false
            emit(.snapshotChanged)
        }
        let settings = await settingsStore.get()
        let allowedCandidates = candidates.filter {
            Self.quotaWarmupEligible($0, settings: settings)
                && QuotaWarmupService.usageAllowsWarmup($0)
        }
        let recheck: QuotaWarmupService.AccountRecheck = { [store, settings, now, gatewayAccounts] account in
            let fresh = gatewayAccounts == nil
                ? await store.hydrateFromManagedHome(account.alias)
                : await gatewayAccounts?.account(account.alias)
            guard let fresh, gatewayAccounts == nil || fresh.telemetryID == account.telemetryID else {
                return "account unavailable"
            }
            if let reason = Self.warmupSkipReason(fresh, settings: settings, now: now) {
                return reason
            }
            return nil
        }
        var summary = await warmupService.run(
            accounts: allowedCandidates,
            proxyURL: proxyURL,
            force: force,
            now: now,
            recheck: recheck
        )
        for account in candidates where !allowedCandidates.contains(where: { $0.alias == account.alias }) {
            if summary.skipped[account.alias] == nil {
                summary.skipped[account.alias] = Self.warmupSkipReason(account, settings: settings, now: now) ?? "warm-up not eligible"
            }
        }
        // Refresh every command attempt, including failures. `warmed` is deliberately
        // not used as the target set because a zero exit is only an unverified attempt.
        let attemptedAliases = Set(summary.attempted)
        if !attemptedAliases.isEmpty {
            _ = await pollUsage(activeOnly: false, aliases: attemptedAliases, now: now)
            let refreshed = (await warmupCandidates()).filter { attemptedAliases.contains($0.alias) }
            summary = await warmupService.reconcileSummary(summary, accounts: refreshed)
        }
        return summary
    }

    private func stableProxyURL(port: Int) -> URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }

    private func verifiedRoutingState(settings: Settings) -> CodexRoutingState {
        do {
            let actual = try configManager.state(proxyURL: stableProxyURL(port: settings.proxyPort))
            if settings.routeCodexAutomatically, actual == .disabled {
                return .needsRepair("routing configuration is missing")
            }
            return actual
        } catch {
            return .needsRepair(error.localizedDescription)
        }
    }

    public func importAccounts() async {
        guard gatewayAccounts == nil else { return }
        let operationID = UUID()
        DiagnosticsLog.shared.record(component: .accounts, operation: .importAccounts, outcome: .started, correlationID: operationID)
        await syncCodexBar()
        await importNewestCodexAuthAccounts(includeLegacy: true)
        await recoverBlockedAuthentication()
        DiagnosticsLog.shared.record(component: .accounts, operation: .importAccounts, outcome: .changed, correlationID: operationID, count: await store.all().count)
    }

    func recoverBlockedAuthentication() async {
        for account in await store.all() where account.needsLogin && account.routingEnabled && !account.isArchived {
            let renewalResult = await credentialRenewalCoordinator.renew(account, force: true)
            switch renewalResult {
            case .renewed:
                if account.credentialSource?.kind == .standaloneHome {
                    needsLoginNotified.remove(account.alias)
                    continue
                }
            case .invalidated:
                continue
            case .notRenewable, .unavailable:
                break
            }
            if await AuthenticationRecovery.recoverFromSource(alias: account.alias, store: store, usage: usage) == .committed {
                needsLoginNotified.remove(account.alias)
            }
        }
        emit(.snapshotChanged)
    }

    func reconcileImportedAccounts(_ accounts: [Account]) async {
        for account in accounts { await store.upsert(account) }
        emit(.snapshotChanged)
        await scheduleResetCreditStatusRefresh()
    }

    private func importNewestCodexAuthAccounts(includeLegacy: Bool) async {
        _ = await AccountImporter.importNewestCodexAuthAccounts(
            into: store,
            supportDirectory: supportDir,
            includeLegacy: includeLegacy
        )
        emit(.snapshotChanged)
        await scheduleResetCreditStatusRefresh()
    }

    public func refreshAllUsage() async {
        _ = await archiveDueAccounts()
        await pollUsage(activeOnly: false)
        emit(.snapshotChanged)
    }

    public func gatewayCodexCredentialNames() async -> Set<String> {
        await gatewayAccounts?.credentialFileNames() ?? []
    }

    public func refreshUsage(aliases: Set<String>) async {
        guard !aliases.isEmpty, !Task.isCancelled else { return }
        await pollUsage(activeOnly: false, aliases: aliases)
        guard !Task.isCancelled else { return }
        emit(.snapshotChanged)
    }

    public func reconcileGatewayCodexSignIn(previousCredentialNames: Set<String>) async {
        guard let gatewayAccounts, !Task.isCancelled else { return }
        _ = try? await gatewayAccounts.reconcileDuplicateCredentialsAfterSignIn(
            previousCredentialNames: previousCredentialNames
        )
        guard !Task.isCancelled else { return }
        await pollUsage(activeOnly: false)
        guard !Task.isCancelled else { return }
        emit(.snapshotChanged)
    }

    func forwardProxyEvent(_ event: ProxyEvent) async {
        let runningIDs = await taskRunner.runningIDs()
        if !runningIDs.isEmpty || !schedulingTaskIDs.isEmpty {
            switch event.kind {
            case .exhausted:
                let resetAt = event.resetAt.map(Self.shortDate) ?? "unknown"
                await autoLog.write(
                    "proxy",
                    "exhausted alias \(Self.oneLine(event.from ?? "unknown")) limit \(Self.oneLine(event.limit ?? "codex")) resetAt \(resetAt)"
                )
            case .needsLogin:
                await autoLog.write("proxy", "needsLogin alias \(Self.oneLine(event.from ?? "unknown"))")
            case .rotated:
                await autoLog.write(
                    "proxy",
                    "rotated \(Self.oneLine(event.from ?? "unknown")) to \(Self.oneLine(event.to ?? "unknown")) limit \(Self.oneLine(event.limit ?? "codex"))"
                )
            case .refreshed, .tokensUpdated, .served, .usage:
                break
            }
        }
        switch event.kind {
        case .rotated:
            emit(.rotated(from: event.from ?? "?", to: event.to ?? "?", limit: event.limit ?? "codex", resetAt: event.resetAt))
        case .exhausted:
            let mappedTaskID: UUID?
            if let runID = event.runID {
                mappedTaskID = await taskRunner.taskID(forRunID: runID)
            } else {
                mappedTaskID = nil
                await autoLog.write("proxy", "legacy exhausted event without runID; broadcasting to all running tasks")
            }
            let targets = Self.quotaTargetTaskIDs(
                for: event,
                mappedTaskID: mappedTaskID,
                runningIDs: runningIDs
            )
            if event.runID != nil, targets.isEmpty {
                await autoLog.write("proxy", "run-scoped exhausted event did not map to a running task")
            }
            for taskID in targets {
                await taskRunner.noteQuotaExhausted(taskID: taskID)
            }
            // A run-scoped 429 concerns one task; other accounts may be healthy, so the
            // global "all accounts limited" event fires only for legacy unscoped events.
            if event.runID == nil {
                emit(.exhausted(limit: event.limit ?? "codex"))
            }
        case .needsLogin:
            // One notification per logged-out episode: the proxy emits an event per failing
            // request, so without this gate the same login problem re-notifies every poll.
            let alias = event.from ?? "?"
            if !needsLoginNotified.contains(alias) {
                needsLoginNotified.insert(alias)
                emit(.needsLogin(alias: alias))
            }
        case .refreshed:
            needsLoginNotified.remove(event.from ?? "?")
            emit(.refreshed(alias: event.from ?? "?"))
        case .tokensUpdated:
            needsLoginNotified.remove(event.from ?? "?")
            break
        case .usage:
            guard let alias = event.from, !alias.isEmpty, let sample = event.usage else { break }
            await store.updateUsageStats(
                alias,
                model: sample.model,
                inputTokens: sample.inputTokens,
                cachedInputTokens: sample.cachedInputTokens,
                cacheWriteInputTokens: sample.cacheWriteInputTokens,
                outputTokens: sample.outputTokens,
                cachedInputPresence: sample.cachedInputPresence,
                cacheWriteInputPresence: sample.cacheWriteInputPresence
            )
            needsLoginNotified.remove(alias)
        case .served:
            if let alias = event.from, !alias.isEmpty {
                needsLoginNotified.remove(alias)
            }
            if event.runID == nil {
                await autoLog.write("proxy", "serving interactive traffic on \(Self.oneLine(event.from ?? "unknown"))")
            } else {
                await recordServedAlias(event.from, runID: event.runID)
            }
        }
        emit(.snapshotChanged)
    }

    static func quotaTargetTaskIDs(
        for event: ProxyEvent,
        mappedTaskID: UUID?,
        runningIDs: Set<UUID>
    ) -> Set<UUID> {
        guard event.runID != nil else { return runningIDs }
        guard let mappedTaskID, runningIDs.contains(mappedTaskID) else { return [] }
        return [mappedTaskID]
    }

    private func recordServedAlias(_ alias: String?, runID: String?) async {
        guard let alias, !alias.isEmpty,
              let runID, let id = UUID(uuidString: runID) else { return }
        for var task in await taskStore.all() {
            guard let runIndex = task.runs.firstIndex(where: { $0.id == id }) else { continue }
            guard !task.runs[runIndex].servedAliases.contains(alias) else { return }
            task.runs[runIndex].servedAliases.append(alias)
            task.runs[runIndex].servedAliases.sort()
            task.updatedAt = Date()
            await taskStore.update(task)
            return
        }
    }

    public func automationTick() async {
        let settings = await settingsStore.get()
        let runningIDs = await taskRunner.runningIDs()
        let storedTasks = await taskStore.all()
        let now = Date()
        let reasonTasks = storedTasks.filter {
            $0.archivedAt == nil && (($0.column == .queued && $0.phase == .idle)
                || ($0.column == .inProgress && ($0.phase == .pausedQuota || $0.phase == .retryWaiting))
            )
        }
        schedulingReasons = Dictionary(uniqueKeysWithValues: reasonTasks.compactMap { task in
            guard task.phase == .retryWaiting, let retryAt = task.nextRetryAt, retryAt > now else { return nil }
            return (task.id.uuidString, "Retrying when backoff ends")
        })
        let repositoryBlocked = Self.repositoryBlockedTasks(
            storedTasks,
            runningIDs: runningIDs,
            schedulingIDs: schedulingTaskIDs,
            leasedRepositories: repositoryLeases,
            now: now
        )
        let waiting = Self.schedulableTasks(
            storedTasks,
            runningIDs: runningIDs,
            schedulingIDs: schedulingTaskIDs,
            leasedRepositories: repositoryLeases,
            now: now
        )
        await autoLog.write(
            "tick",
            "entering running \(runningIDs.count) scheduling \(schedulingTaskIDs.count) waiting \(waiting.count)"
        )
        guard settings.automationEnabled else {
            for task in reasonTasks { schedulingReasons[task.id.uuidString] = "Automation is disabled" }
            await autoLog.write("tick", "early-out: disabled")
            return
        }
        guard let proxyURL = await proxy?.proxyURL() else {
            for task in reasonTasks { schedulingReasons[task.id.uuidString] = "Proxy is unavailable" }
            await autoLog.write("tick", "early-out: no proxy")
            return
        }
        let maximumConcurrent = max(1, min(4, settings.automationMaxConcurrent))
        guard runningIDs.count + schedulingTaskIDs.count < maximumConcurrent else {
            for task in reasonTasks where schedulingReasons[task.id.uuidString] == nil {
                schedulingReasons[task.id.uuidString] = "Waiting for an available run slot"
            }
            await autoLog.write("tick", "early-out: concurrency full")
            return
        }
        for task in repositoryBlocked {
            schedulingReasons[task.id.uuidString] = "Repository is busy"
            await autoLog.write("tick", "\(Self.taskLabel(task)) repo-busy")
        }
        guard !waiting.isEmpty else {
            await autoLog.write("tick", "early-out: no waiting tasks")
            return
        }
        guard !settings.automationAccounts.isEmpty || waiting.contains(where: { !$0.accountAliases.isEmpty }) else {
            for task in waiting { schedulingReasons[task.id.uuidString] = "No accounts configured" }
            await autoLog.write("tick", "early-out: no accounts configured")
            return
        }

        var didRefreshUsage = false
        var candidates = waiting
        while true {
            var ineligibleTasks: [AutomationTask] = []
            var candidateAliases: Set<String> = []

            for task in candidates {
                let currentRunningIDs = await taskRunner.runningIDs()
                guard currentRunningIDs.count + schedulingTaskIDs.count < maximumConcurrent else {
                    await autoLog.write("tick", "early-out: concurrency full")
                    return
                }
                guard !currentRunningIDs.contains(task.id), !schedulingTaskIDs.contains(task.id) else { continue }

                let aliases = Self.allowedAliases(for: task, settings: settings)
                let now = Date()
                let hydratedAccounts = await hydratedAutomationAccounts(aliases: aliases)
                guard !aliases.isEmpty,
                      let account = Self.automationAccount(
                        from: hydratedAccounts,
                        settings: settings,
                        now: now,
                        drainingAliases: settings.smartSwitchEnabled ? await store.currentDrainingAliases() : []
                      ) else {
                    let reasons = Self.accountEligibilityReasons(
                        aliases: aliases,
                        accounts: hydratedAccounts,
                        settings: settings,
                        now: now
                    )
                    await autoLog.write(
                        "tick",
                        "\(Self.taskLabel(task)) no eligible account among [\(Self.aliasList(aliases))] (reasons per alias: \(reasons))"
                    )
                    schedulingReasons[task.id.uuidString] = reasons
                    ineligibleTasks.append(task)
                    candidateAliases.formUnion(aliases)
                    continue
                }
                if await startTask(task, account: account, settings: settings, proxyURL: proxyURL) == .started {
                    schedulingReasons.removeValue(forKey: task.id.uuidString)
                }
            }

            let currentRunningIDs = await taskRunner.runningIDs()
            guard currentRunningIDs.count + schedulingTaskIDs.count < maximumConcurrent,
                  !didRefreshUsage, !ineligibleTasks.isEmpty, !candidateAliases.isEmpty else { return }
            didRefreshUsage = true
            await autoLog.write(
                "tick",
                "usage-refresh retry trigger for aliases [\(Self.aliasList(candidateAliases.sorted()))]"
            )
            await pollUsage(activeOnly: false, aliases: candidateAliases)
            candidates = ineligibleTasks
        }
    }

    static func allowedAliases(for task: AutomationTask, settings: Settings) -> [String] {
        task.accountAliases.isEmpty ? settings.automationAccounts : task.accountAliases
    }

    static func schedulableTasks(
        _ tasks: [AutomationTask],
        runningIDs: Set<UUID>,
        schedulingIDs: Set<UUID>,
        leasedRepositories: [UUID: String] = [:],
        now: Date
    ) -> [AutomationTask] {
        schedulingCandidates(
            tasks,
            runningIDs: runningIDs,
            schedulingIDs: schedulingIDs,
            now: now
        ).filter {
            !repositoryIsBusy(
                for: $0,
                tasks: tasks,
                runningIDs: runningIDs,
                schedulingIDs: schedulingIDs,
                leasedRepositories: leasedRepositories
            )
        }
    }

    static func repositoryBlockedTasks(
        _ tasks: [AutomationTask],
        runningIDs: Set<UUID>,
        schedulingIDs: Set<UUID>,
        leasedRepositories: [UUID: String] = [:],
        now: Date
    ) -> [AutomationTask] {
        schedulingCandidates(
            tasks,
            runningIDs: runningIDs,
            schedulingIDs: schedulingIDs,
            now: now
        ).filter {
            repositoryIsBusy(
                for: $0,
                tasks: tasks,
                runningIDs: runningIDs,
                schedulingIDs: schedulingIDs,
                leasedRepositories: leasedRepositories
            )
        }
    }

    private static func schedulingCandidates(
        _ tasks: [AutomationTask],
        runningIDs: Set<UUID>,
        schedulingIDs: Set<UUID>,
        now: Date
    ) -> [AutomationTask] {
        func ordered(_ tasks: [AutomationTask]) -> [AutomationTask] {
            tasks.sorted {
                if $0.orderIndex != $1.orderIndex { return $0.orderIndex < $1.orderIndex }
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.id.uuidString < $1.id.uuidString
            }
        }
        let inProgress = ordered(tasks.filter {
            guard $0.archivedAt == nil else { return false }
            guard $0.column == .inProgress else { return false }
            if $0.phase == .pausedQuota { return true }
            return $0.phase == .retryWaiting && $0.nextRetryAt.map { $0 <= now } == true
        })
        let queued = ordered(tasks.filter { $0.archivedAt == nil && $0.column == .queued && $0.phase == .idle })
        return (inProgress + queued).filter {
            !runningIDs.contains($0.id) && !schedulingIDs.contains($0.id)
        }
    }

    static func repositoryIsBusy(
        for task: AutomationTask,
        tasks: [AutomationTask],
        runningIDs: Set<UUID>,
        schedulingIDs: Set<UUID>,
        leasedRepositories: [UUID: String] = [:]
    ) -> Bool {
        let repository = canonicalRepositoryPath(task.repoPath)
        if leasedRepositories.contains(where: {
            canonicalRepositoryPath($0.value) == repository
        }) {
            return true
        }
        let occupiedIDs = runningIDs
            .union(schedulingIDs)
            .union(leasedRepositories.keys)
            .subtracting([task.id])
        guard !occupiedIDs.isEmpty else { return false }
        return tasks.contains {
            occupiedIDs.contains($0.id) && canonicalRepositoryPath($0.repoPath) == repository
        }
    }

    private static func canonicalRepositoryPath(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }

    private func hydratedAutomationAccounts(aliases: [String]) async -> [Account] {
        var accounts: [Account] = []
        for alias in aliases {
            guard let stored = await store.account(alias) else { continue }
            if stored.isArchived {
                // Keep the row for an actionable "archived" scheduling reason,
                // but never read credentials or otherwise hydrate it.
                accounts.append(stored)
            } else if let account = await store.hydrateFromManagedHome(alias) {
                accounts.append(account)
            }
        }
        return accounts
    }

    /// "Started" must be judged from whatever windows are actually reported: while the 5h limit
    /// is suspended only the weekly window exists, and demanding a started short window would
    /// park the account forever even though no banked short reset exists to preserve.
    static func hasStartedWindow(_ account: Account) -> Bool {
        if let short = account.usage.first(where: { $0.windowSeconds > 0 && $0.windowSeconds < 604_800 }) {
            return short.usedPercent > 0
        }
        return account.usage.contains { $0.usedPercent > 0 }
    }

    /// Same selection contract as the proxy: honor the configured rotation strategy and
    /// prefer accounts under the pre-emptive thresholds, falling back to the best
    /// over-threshold account when none has headroom.
    static func automationAccount(
        from accounts: [Account],
        settings: Settings,
        now: Date,
        drainingAliases: Set<String> = []
    ) -> Account? {
        let eligible = accounts
            .filter { account in
                guard account.isEligible(now: now) else { return false }
                if settings.automationConsumeBankedWindow { return true }
                return hasStartedWindow(account)
            }
            .sorted { AccountStore.selectionOrder($0, $1, strategy: settings.rotationStrategy) }
        let ordered: [Account]
        if settings.smartSwitchEnabled {
            let state = Dictionary(uniqueKeysWithValues: eligible.map { ($0.alias, drainingAliases.contains($0.alias)) })
            ordered = SmartSwitchPolicy.sortWithDrainingFirst(eligible, drainState: state)
        } else {
            ordered = eligible
        }
        // Starting a fresh unattended session on an over-threshold or headroom-starved
        // account is wasted quota; unlike serving live traffic, a start has no fallback.
        return ordered.first {
            $0.isWithinRotationThresholds(
                primaryPercent: settings.primaryThresholdPercent,
                secondaryPercent: settings.secondaryThresholdPercent
            ) && hasHeadroom($0, minimumPercent: settings.automationMinHeadroomPercent)
        }
    }


    static func nextFallback(for task: AutomationTask) -> (model: String, index: Int)? {
        var index = task.modelFallbacksUsed
        while task.fallbackModels.indices.contains(index) {
            let candidate = task.fallbackModels[index].trimmingCharacters(in: .whitespaces)
            if !candidate.isEmpty, candidate != task.model {
                return (candidate, index)
            }
            index += 1
        }
        return nil
    }

    static func hasHeadroom(_ account: Account, minimumPercent: Int) -> Bool {
        account.usage.allSatisfy { 100 - $0.usedPercent >= minimumPercent }
    }

    private static func accountEligibilityReasons(
        aliases: [String],
        accounts: [Account],
        settings: Settings,
        now: Date
    ) -> String {
        TaskSchedulingReasonFormatter.format(
            aliases: aliases,
            accounts: accounts,
            consumeBankedWindow: settings.automationConsumeBankedWindow,
            minHeadroomPercent: settings.automationMinHeadroomPercent,
            primaryThresholdPercent: settings.primaryThresholdPercent,
            secondaryThresholdPercent: settings.secondaryThresholdPercent,
            now: now
        )
    }

    private func startTask(
        _ task: AutomationTask,
        account: Account,
        settings: Settings,
        proxyURL: URL,
        reservationHeld: Bool = false,
        preferredInProgressIndex: Int? = nil
    ) async -> TaskStartResult {
        guard TaskRepositoryValidator.isGitWorkingTree(at: task.repoPath) else {
            await handleTaskLaunchError(taskID: task.id, error: TaskRunnerError.invalidRepository)
            return .failed
        }
        guard TaskRepositoryValidator.isValidBranchName(task.branch) else {
            await handleTaskLaunchError(taskID: task.id, error: TaskRunnerError.invalidBranch)
            return .failed
        }
        let ownsReservation: Bool
        if reservationHeld {
            guard schedulingTaskIDs.contains(task.id) else { return .unavailable }
            ownsReservation = false
        } else {
            guard !schedulingTaskIDs.contains(task.id) else { return .unavailable }
            schedulingTaskIDs.insert(task.id)
            ownsReservation = true
        }
        defer {
            if ownsReservation { schedulingTaskIDs.remove(task.id) }
        }
        let maximumConcurrent = max(1, min(4, settings.automationMaxConcurrent))
        let runningIDs = await taskRunner.runningIDs()
        guard runningIDs.count + schedulingTaskIDs.count <= maximumConcurrent else { return .unavailable }
        guard !Self.repositoryIsBusy(
            for: task,
            tasks: await taskStore.all(),
            runningIDs: runningIDs,
            schedulingIDs: schedulingTaskIDs,
            leasedRepositories: repositoryLeases
        ) else {
            await autoLog.write("tick", "\(Self.taskLabel(task)) repo-busy")
            return .unavailable
        }
        guard let currentAccount = await store.account(account.alias), currentAccount.isEligible(now: Date()) else {
            await autoLog.write("tick", "\(Self.taskLabel(task)) account became ineligible before launch")
            return .unavailable
        }
        await store.acquireRoutingLease(currentAccount.alias)
        taskAccountLeases[task.id] = currentAccount.alias
        repositoryLeases[task.id] = Self.canonicalRepositoryPath(task.repoPath)

        let startGate = TaskStartGate()
        let runID = UUID()
        let now = Date()
        let gitState = await GitProbe.repositoryState(at: task.repoPath)
        let runNumber = max(task.totalRuns, task.runs.count) + 1
        var started = task
        if task.column != .inProgress {
            started.orderIndex = await taskStore.tasks(in: .inProgress).count
        }
        started.column = .inProgress
        started.phase = task.runs.isEmpty ? .planning : .running
        started.updatedAt = now
        started.lastError = nil
        started.nextRetryAt = nil
        started.totalRuns = runNumber
        started.runs.append(TaskRunRecord(
            id: runID,
            startedAt: now,
            outcome: "",
            logFileName: "run-\(runNumber).log",
            baseSHA: await GitProbe.branchTip(at: task.repoPath, branch: task.branch) ?? gitState?.headSHA
        ))
        await taskStore.update(started)
        if let preferredInProgressIndex, task.column != .inProgress {
            await taskStore.move(id: task.id, to: .inProgress, index: preferredInProgressIndex)
        }

        await proxy?.pinTaskStart(runID: runID.uuidString, alias: account.alias)
        await beforeTaskLaunch?(account.alias)
        guard let launchAccount = await store.account(account.alias), launchAccount.isEligible(now: Date()) else {
            await proxy?.unpinTaskStart(runID: runID.uuidString)
            await releaseTaskLease(task.id)
            await taskStore.update(task)
            await autoLog.write("tick", "\(Self.taskLabel(task)) account became ineligible at launch gate")
            return .unavailable
        }
        do {
            try await taskRunner.start(
                task: task,
                allowedAliases: Self.allowedAliases(for: task, settings: settings),
                runID: runID,
                runNumber: runNumber,
                proxyURL: proxyURL,
                supportDir: supportDir
            ) { [weak self] taskID, exit in
                await startGate.wait()
                guard let self else { return }
                await self.handleTaskExit(taskID: taskID, exit: exit)
            }
        } catch {
            await handleTaskLaunchError(taskID: task.id, error: error)
            await releaseTaskLease(task.id)
            await proxy?.unpinTaskStart(runID: runID.uuidString)
            return .failed
        }

        guard await taskStore.task(id: task.id) != nil else {
            await proxy?.unpinTaskStart(runID: runID.uuidString)
            await taskRunner.stop(taskID: task.id)
            await releaseTaskLease(task.id)
            await startGate.release()
            return .unavailable
        }
        await autoLog.write(
            "tick",
            "started task \(Self.taskLabel(started)) on alias \(Self.oneLine(account.alias)) (run \(runNumber))"
        )
        emit(.taskStarted(id: task.id, title: task.title, account: account.alias))
        emit(.snapshotChanged)
        await startGate.release()
        return .started
    }

    private func releaseTaskLease(_ taskID: UUID) async {
        repositoryLeases.removeValue(forKey: taskID)
        if let alias = taskAccountLeases.removeValue(forKey: taskID) {
            await store.releaseRoutingLease(alias)
        }
    }

    private func handleTaskLaunchError(taskID: UUID, error: any Error) async {
        guard var task = await taskStore.task(id: taskID) else { return }
        let now = Date()
        let gitState = await GitProbe.repositoryState(at: task.repoPath)
        let transition = TaskOutcomeReducer.reduce(TaskExitContext(
            exitCode: 1,
            stderrTail: error.localizedDescription,
            isEvergreen: task.isEvergreen,
            previousRuns: task.runs.filter { $0.finishedAt != nil },
            retryAttempts: task.retryAttempts,
            nextRetryAt: task.nextRetryAt,
            stagnationRecoveries: task.stagnationRecoveries,
            planRelativePath: task.planRelativePath,
            now: now,
            launchError: error as? TaskRunnerError,
            currentModel: task.model,
            nextFallbackModel: Self.nextFallback(for: task)?.model
        ))
        await autoLog.write(
            "run",
            "launch exit \(Self.taskLabel(task)) outcome \(transition.outcome) reason \(Self.oneLine(transition.lastError ?? error.localizedDescription))"
        )
        task.phase = transition.phase
        task.column = transition.column
        task.lastError = transition.lastError
        task.retryAttempts = transition.retryAttempts
        task.nextRetryAt = transition.nextRetryAt
        task.stagnationRecoveries = transition.stagnationRecoveries
        if let fallback = transition.fallbackModel,
           let selected = Self.nextFallback(for: task), selected.model == fallback {
            task.model = fallback
            task.modelFallbacksUsed = selected.index + 1
        }
        if let runIndex = task.runs.lastIndex(where: { $0.finishedAt == nil }) {
            task.runs[runIndex].finishedAt = now
            task.runs[runIndex].exitCode = 1
            task.runs[runIndex].outcome = transition.outcome
            task.runs[runIndex].headSHA = gitState?.headSHA
            task.runs[runIndex].actualBranch = gitState?.branch
        }
        Self.archiveExcessRuns(&task, taskDir: task.taskDirURL(supportDir: supportDir))
        task.updatedAt = now
        await taskStore.update(task)
        switch transition.terminalEvent {
        case .completed:
            emit(.taskCompleted(id: task.id, title: task.title))
        case .cycleCompleted:
            emit(.taskCycleCompleted(id: task.id, title: task.title))
        case .pausedQuota:
            emit(.taskPausedQuota(id: task.id, title: task.title))
        case .failed:
            emit(.taskFailed(id: task.id, title: task.title, reason: transition.lastError ?? error.localizedDescription))
        case nil:
            break
        }
        emit(.snapshotChanged)
        if transition.scheduleAnotherTick { await automationTick() }
    }

    private func handleTaskExit(taskID: UUID, exit: TaskRunner.RunExit) async {
        guard !interruptingTaskIDs.contains(taskID) else {
            await autoLog.write(
                "lifecycle",
                "deferred shutdown exit for task [\(Self.shortID(taskID))]"
            )
            await releaseTaskLease(taskID)
            return
        }
        if let openRun = (await taskStore.task(id: taskID))?.runs.last(where: { $0.finishedAt == nil }) {
            await proxy?.unpinTaskStart(runID: openRun.id.uuidString)
        }
        guard var task = await taskStore.task(id: taskID) else {
            await releaseTaskLease(taskID)
            return
        }
        guard let lastRun = task.runs.last, lastRun.finishedAt == nil else {
            await autoLog.write(
                "lifecycle",
                "ignored late exit for \(Self.taskLabel(task)); run already closed"
            )
            await releaseTaskLease(taskID)
            return
        }
        let now = Date()
        let gitState = await GitProbe.repositoryState(at: task.repoPath)
        let planURL = URL(fileURLWithPath: task.repoPath, isDirectory: true)
            .appendingPathComponent(task.planRelativePath)
        let planText = try? String(contentsOf: planURL, encoding: .utf8)
        let progress = planText.flatMap(PlanDocParser.parse)
        task.planProgress = progress

        let context = TaskExitContext(
            exitCode: exit.exitCode,
            quotaExhausted: exit.quotaExhausted,
            stopped: task.phase == .stopped,
            stalled: exit.stalled,
            stderrTail: exit.stderrTail,
            progress: progress,
            isEvergreen: task.isEvergreen,
            previousRuns: Array(task.runs.dropLast()),
            retryAttempts: task.retryAttempts,
            nextRetryAt: task.nextRetryAt,
            stagnationRecoveries: task.stagnationRecoveries,
            planRelativePath: task.planRelativePath,
            now: now,
            currentModel: task.model,
            nextFallbackModel: Self.nextFallback(for: task)?.model
        )
        let transition = TaskOutcomeReducer.reduce(context)
        task.phase = transition.phase
        task.column = transition.column
        task.lastError = transition.lastError
        task.retryAttempts = transition.retryAttempts
        task.nextRetryAt = transition.nextRetryAt
        task.stagnationRecoveries = transition.stagnationRecoveries
        if let fallback = transition.fallbackModel,
           let selected = Self.nextFallback(for: task), selected.model == fallback {
            task.model = fallback
            task.modelFallbacksUsed = selected.index + 1
        }
        if task.column == .done {
            task.orderIndex = await taskStore.tasks(in: .done).count
        }

        if task.column == .inProgress,
           !(await taskStore.tasks(in: .inProgress).contains(where: { $0.id == task.id })) {
            task.orderIndex = await taskStore.tasks(in: .inProgress).count
        }
        let taskDir = task.taskDirURL(supportDir: supportDir)
        if let runIndex = task.runs.lastIndex(where: { $0.finishedAt == nil }) {
            task.runs[runIndex].finishedAt = now
            task.runs[runIndex].exitCode = exit.exitCode
            task.runs[runIndex].outcome = transition.outcome
            task.runs[runIndex].planDone = progress?.done
            task.runs[runIndex].planTotal = progress?.total
            task.runs[runIndex].headSHA = gitState?.headSHA
            task.runs[runIndex].actualBranch = gitState?.branch
            Self.ingestRunTelemetry(into: &task.runs[runIndex], taskDir: taskDir)
        }
        Self.archiveExcessRuns(&task, taskDir: taskDir)
        task.updatedAt = now
        await taskStore.update(task)
        let progressText = "done \(progress?.done ?? 0) total \(progress?.total ?? 0) status \(progress?.status ?? "none")"
        let nextState: String
        switch task.phase {
        case .completed:
            nextState = "done"
        case .pausedQuota:
            nextState = "pausedQuota"
        case .retryWaiting:
            nextState = "retryWaiting"
        case .failed:
            nextState = "failed error \(Self.errorExcerpt(task.lastError ?? exit.stderrTail))"
        case .stopped:
            nextState = "stopped"
        case .idle, .planning, .running:
            nextState = task.phase.rawValue
        }
        await autoLog.write(
            "run",
            "exit \(Self.taskLabel(task)) code \(exit.exitCode) outcome \(transition.outcome) plan \(progressText) next \(nextState)"
        )
        switch transition.terminalEvent {
        case .completed:
            emit(.taskCompleted(id: task.id, title: task.title))
        case .cycleCompleted:
            emit(.taskCycleCompleted(id: task.id, title: task.title))
        case .pausedQuota:
            emit(.taskPausedQuota(id: task.id, title: task.title))
        case .failed:
            emit(.taskFailed(id: task.id, title: task.title, reason: transition.lastError ?? exit.stderrTail))
        case nil:
            break
        }
        emit(.snapshotChanged)
        await releaseTaskLease(taskID)
        if transition.scheduleAnotherTick { await automationTick() }
    }


    static func ingestRunTelemetry(into run: inout TaskRunRecord, taskDir: URL) {
        guard isSafeTaskDirectory(taskDir), isSafeRunFilename(run.logFileName) else { return }
        let logURL = taskDir.appendingPathComponent(run.logFileName, isDirectory: false)
        guard isSafeRegularDirectChild(logURL, parent: taskDir) else { return }
        let telemetry = CodexEventDecoder.decode(logURL: logURL)
        run.sessionID = telemetry.sessionID
        run.inputTokens = telemetry.inputTokens
        run.cachedTokens = telemetry.cachedTokens
        run.cachedTokensCompleteness = telemetry.cachedTokensCompleteness
        run.cacheWriteTokens = telemetry.cacheWriteTokens
        run.cacheWriteTokensCompleteness = telemetry.cacheWriteTokensCompleteness
        run.outputTokens = telemetry.outputTokens
        var finalText: String?
        if run.logFileName.hasSuffix(".log") {
            let stem = String(run.logFileName.dropLast(4))
            let finalURL = taskDir.appendingPathComponent("\(stem).final.md", isDirectory: false)
            if FileManager.default.fileExists(atPath: finalURL.path) {
                // Never read or remove a pre-existing symlink/non-regular file.
                guard isSafeRegularDirectChild(finalURL, parent: taskDir) else {
                    run.summary = telemetry.finalMessage.map {
                        String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2_000))
                    }
                    return
                }
                finalText = try? String(contentsOf: finalURL, encoding: .utf8)
                try? FileManager.default.removeItem(at: finalURL)
            }
        }
        let summary = (finalText?.isEmpty == false ? finalText : telemetry.finalMessage)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        run.summary = summary.map { String($0.prefix(2_000)) }
    }

    static func capRuns(_ runs: [TaskRunRecord], limit: Int) -> (kept: [TaskRunRecord], evicted: [TaskRunRecord]) {
        guard runs.count > limit else { return (runs, []) }
        return (Array(runs.suffix(limit)), Array(runs.prefix(runs.count - limit)))
    }

    static func archiveExcessRuns(_ task: inout AutomationTask, taskDir: URL) {
        let (kept, evicted) = Self.capRuns(task.runs, limit: 25)
        guard !evicted.isEmpty else { return }
        guard isSafeTaskDirectory(taskDir) else { return }
        // History is only dropped from memory after every evicted record is durably
        // appended as single-line JSONL; any failure keeps the full in-memory history.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var lines = Data()
        for record in evicted {
            guard let data = try? encoder.encode(record) else { return }
            lines.append(data)
            lines.append(Data("\n".utf8))
        }
        let archiveURL = taskDir.appendingPathComponent("runs-archive.jsonl")
        guard let handle = openArchiveAppend(archiveURL, parent: taskDir) else { return }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: lines)
            try handle.close()
        } catch {
            try? handle.close()
            return
        }
        task.runs = kept
    }

    private static func isSafeTaskDirectory(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeDirectory else { return false }
        return canonicalSystemPath(url.standardizedFileURL.path)
            == canonicalSystemPath(url.resolvingSymlinksInPath().standardizedFileURL.path)
    }

    private static func isSafeRunFilename(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 255, value != ".", value != ".." else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F && scalar != "/" && scalar != "\\"
        }
    }

    private static func isSafeRegularDirectChild(_ url: URL, parent: URL) -> Bool {
        guard url.deletingLastPathComponent().standardizedFileURL == parent.standardizedFileURL,
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return false }
        return canonicalSystemPath(url.standardizedFileURL.path)
            == canonicalSystemPath(url.resolvingSymlinksInPath().standardizedFileURL.path)
    }

    private static func openArchiveAppend(_ url: URL, parent: URL) -> FileHandle? {
        guard isSafeTaskDirectory(parent),
              url.deletingLastPathComponent().standardizedFileURL == parent.standardizedFileURL else {
            return nil
        }
        let descriptor = open(
            url.path,
            O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard descriptor >= 0 else { return nil }
        var descriptorStat = stat()
        guard fstat(descriptor, &descriptorStat) == 0,
              (descriptorStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              fchmod(descriptor, mode_t(0o600)) == 0 else {
            close(descriptor)
            return nil
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private static func canonicalSystemPath(_ path: String) -> String {
        if path == "/var" { return "/private/var" }
        if path.hasPrefix("/var/") { return "/private" + path }
        return path
    }

    // MARK: - Poller

    func proactiveCredentialRenewalTick(now: Date = Date()) async {
        guard networkCheck(), !credentialRenewalInProgress else { return }
        credentialRenewalInProgress = true
        defer { credentialRenewalInProgress = false }
        for account in await store.activeAccounts() where account.routingEnabled {
            guard !Task.isCancelled else { break }
            guard (JWT.expiry(account.accessToken) ?? .distantPast).timeIntervalSince(now) <= 86_400 else { continue }
            _ = await credentialRenewalCoordinator.renew(account, leadTime: 86_400, now: now)
        }
        emit(.snapshotChanged)
    }

    private func startCredentialRenewalScheduler() {
        credentialRenewalTask?.cancel()
        credentialRenewalTask = Task { [weak self] in
            while !Task.isCancelled {
                let deadline = ContinuousClock.now.advanced(by: .seconds(900))
                guard self != nil else { return }
                await self?.proactiveCredentialRenewalTick()
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch { return }
            }
        }
    }

    private func startExpiryResetScheduler() {
        expiryResetTask?.cancel()
        expiryResetTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let sleepSeconds = await self.proactiveExpiryResetTick()
                let deadline = ContinuousClock.now.advanced(by: .seconds(sleepSeconds))
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch { return }
            }
        }
    }

    @discardableResult
    public func proactiveExpiryResetTick(now: Date? = nil) async -> TimeInterval {
        let currentSettings = await settingsStore.get()
        guard currentSettings.automaticallyResetExpiringCredits else {
            return 60.0
        }
        _ = await archiveDueAccounts()
        let effectiveNow: Date
        if let now {
            effectiveNow = now
        } else {
            effectiveNow = await quotaResetCoordinator.currentClockDate()
        }
        let active = gatewayAccounts == nil ? await store.activeAccounts() : await gatewayAccounts?.all() ?? []
        let protected = Set(currentSettings.autoResetProtectedAccounts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        var earliestFutureExpiryLead: TimeInterval?

        for account in active {
            guard !account.isArchived,
                  account.routingEnabled,
                  !account.needsLogin,
                  !protected.contains(account.alias.lowercased()) else { continue }

            if let failureCooldown = expiryResetFailures[account.alias], failureCooldown > effectiveNow {
                continue
            }

            let hasBenefit = account.usage.contains { window in
                window.usedPercent > 0 && (window.resetAt == nil || window.resetAt! > effectiveNow)
            }
            guard hasBenefit else { continue }

            let refreshed = await quotaResetCoordinator.refreshCredits(aliases: [account.alias])
            guard refreshed else {
                expiryResetFailures[account.alias] = effectiveNow.addingTimeInterval(Self.expiryResetFailureCooldown)
                continue
            }
            let statuses = await quotaResetCoordinator.cachedStatuses()
            guard statuses[account.alias] == .ready else {
                expiryResetFailures[account.alias] = effectiveNow.addingTimeInterval(Self.expiryResetFailureCooldown)
                continue
            }

            let snapshots = await quotaResetCoordinator.cachedCreditSnapshots()
            guard let snap = snapshots[account.alias],
                  let credit = snap.earliestUnexpiredAvailable(now: effectiveNow),
                  let expiresAt = credit.expiresAt else { continue }

            let leadTime = expiresAt.timeIntervalSince(effectiveNow)
            if leadTime > 0 && leadTime <= 300 {
                guard !Task.isCancelled else { return 60.0 }

                let result = await quotaResetCoordinator.reset(alias: account.alias, trigger: .automaticExpiry)
                switch result {
                case .reset:
                    expiryResetFailures.removeValue(forKey: account.alias)
                    // Prevent multiple expiring credits drained due to stale quota:
                    await pollUsage(activeOnly: false)
                    await quotaResetCoordinator.refreshCredits(aliases: [account.alias])
                    emit(.snapshotChanged)
                case .failed, .networkFailure, .ambiguousFailure:
                    expiryResetFailures[account.alias] = effectiveNow.addingTimeInterval(Self.expiryResetFailureCooldown)
                default:
                    break
                }
            } else if leadTime > 300 {
                let secondsUntilLead = leadTime - 300
                earliestFutureExpiryLead = min(earliestFutureExpiryLead ?? secondsUntilLead, secondsUntilLead)
            }
        }

        if let earliest = earliestFutureExpiryLead {
            return min(max(earliest, 30.0), 60.0)
        }
        return 60.0
    }

    private func startPoller() {
        pollerTask?.cancel()
        pollerTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let settings = await self.settingsPoll()
                if await self.usesGatewayRouting {
                    await self.pollUsage(activeOnly: false)
                    if settings.automaticallyWarmAccounts, let url = await self.proxy?.proxyURL() {
                        _ = await self.automaticWarmupTick(proxyURL: url, settings: settings, usageAlreadyRefreshed: true)
                    }
                    await self.emitSnapshot()
                    try? await Task.sleep(nanoseconds: UInt64(max(15, settings.usagePollSeconds)) * 1_000_000_000)
                    continue
                }
                // Archive due paused accounts before this tick can issue quota
                // requests. Leases defer without extending their pause deadline.
                await self.archiveDueAccounts()
                await self.syncCodexBar()
                await self.expireCooldownsAndNotify()
                // Smart switching needs fresh readings for the whole pool: drain detection
                // watches accounts CodexSwap itself is not serving, which active-only
                // polling never sees.
                // Keep ordinary polling scoped as before. The automatic tick adds an
                // alias-filtered refresh for its own eligible candidates when Smart Switch
                // is off, while a full Smart Switch poll can be reused directly.
                await self.pollUsage(activeOnly: !settings.smartSwitchEnabled)
                await self.pollRunningTaskUsage(settings: settings)
                await self.automationTick()
                if settings.automaticallyWarmAccounts,
                   let url = await self.proxy?.proxyURL() {
                    _ = await self.automaticWarmupTick(
                        proxyURL: url,
                        settings: settings,
                        usageAlreadyRefreshed: settings.smartSwitchEnabled
                    )
                }
                await self.emitSnapshot()
                try? await Task.sleep(nanoseconds: UInt64(max(15, settings.usagePollSeconds)) * 1_000_000_000)
            }
        }
    }

    /// Accounts consumed by running tasks are usually not the active account, so the
    /// active-only poll never refreshes them and their quota display goes stale mid-run.
    private func pollRunningTaskUsage(settings: Settings) async {
        let runningIDs = await taskRunner.runningIDs()
        guard !runningIDs.isEmpty else { return }
        var aliases: Set<String> = []
        for id in runningIDs {
            guard let task = await taskStore.task(id: id) else { continue }
            aliases.formUnion(Self.allowedAliases(for: task, settings: settings))
        }
        guard !aliases.isEmpty else { return }
        await pollUsage(activeOnly: false, aliases: aliases)
    }

    private func settingsPoll() async -> Settings { await settingsStore.get() }
    private func emitSnapshot() async { emit(.snapshotChanged) }

    private func expireCooldownsAndNotify() async {
        let reset = await store.expireCooldowns()
        for acc in reset { emit(.windowReset(alias: acc.alias)) }
        if !reset.isEmpty { await automationTick() }
    }

    @discardableResult
    func pollUsage(
        activeOnly: Bool,
        aliases: Set<String>? = nil,
        settingsOverride: Settings? = nil,
        now: Date = Date()
    ) async -> [Account] {
        if let gatewayAccounts {
            let observed = await gatewayAccounts.refreshUsage(using: usage, aliases: aliases)
            for account in observed {
                await warmupService.observeUsage(for: account, now: now)
            }
            return observed
        }
        let settings: Settings
        if let settingsOverride {
            settings = settingsOverride
        } else {
            settings = await settingsStore.get()
        }
        let accounts = await store.activeAccounts()
        let activeAlias = await store.activeAlias()
        let lookback = SmartSwitchPolicy.dynamicLookbackSeconds(
            forPollInterval: TimeInterval(max(0, settings.usagePollSeconds))
        )
        var assessments: [DrainAssessment] = []
        var refreshedAccounts: [Account] = []
        for storedAccount in accounts {
            guard !Task.isCancelled else { break }
            let selected = (!activeOnly || storedAccount.alias == activeAlias)
                && (aliases?.contains(storedAccount.alias) ?? true)
            let elapsed = storedAccount.usage.contains { ($0.resetAt.map { $0 <= now }) ?? false }
            let elapsedPollDue = elapsed
                && now.timeIntervalSince(elapsedUsagePolledAt[storedAccount.alias] ?? .distantPast) >= 300
            guard selected || (aliases == nil && storedAccount.routingEnabled && elapsedPollDue) else { continue }
            guard !storedAccount.needsLogin else { continue }
            if elapsed { elapsedUsagePolledAt[storedAccount.alias] = now }
            var acc = storedAccount
            if acc.managedHomePath != nil || acc.credentialSource?.kind == .managedHome,
               let hydrated = await store.hydrateFromManagedHome(acc.alias) {
                acc = hydrated
            }
            if JWT.isStale(acc.accessToken, now: now) {
                guard case .renewed(let renewed) = await credentialRenewalCoordinator.renew(acc, leadTime: 30, now: now) else { continue }
                acc = renewed
            }
            // A needs-login account rejects every usage call; polling it wastes a request
            // per tick until the user signs in again.
            guard !acc.needsLogin else { continue }
            let operationID = UUID()
            let startedAt = Date()
            do {
                let windows: [UsageWindow]
                do {
                    windows = try await usage.fetch(accessToken: acc.accessToken, accountID: acc.accountID)
                } catch UsageClient.UsageError.unauthorized {
                    guard case .renewed(let renewed) = await credentialRenewalCoordinator.renew(acc, force: true, now: now) else {
                        throw UsageClient.UsageError.unauthorized
                    }
                    acc = renewed
                    windows = try await usage.fetch(accessToken: acc.accessToken, accountID: acc.accountID)
                }
                DiagnosticsLog.shared.record(component: .quota, operation: .usageFetch, outcome: .succeeded, level: .debug, correlationID: operationID, durationMilliseconds: Int(max(0, Date().timeIntervalSince(startedAt)) * 1_000), count: windows.count)
                if windows.isEmpty {
                    // AccountStore intentionally retains the dashboard's last non-empty
                    // reading, but warm-up reconciliation must still observe a successful
                    // empty response so stale reset lineage cannot remain verified.
                    var observation = acc
                    observation.usage = []
                    await warmupService.observeUsage(for: observation, now: now)
                    continue
                }
                await store.updateUsage(acc.alias, windows: windows)
                guard let updated = await store.account(acc.alias) else { continue }
                refreshedAccounts.append(updated)
                // The warm-up ledger is reconciled from the same fresh reading that backs
                // the dashboard. This keeps due selection from trusting stale deadlines.
                await warmupService.observeUsage(for: updated, now: now)
                if settings.smartSwitchEnabled,
                   SmartSwitchPolicy.assess(
                       account: updated,
                       previousHistory: updated.usageHistory ?? [],
                       now: now,
                       lookbackSeconds: lookback
                    ).isDraining {
                    assessments.append(DrainAssessment(alias: acc.alias, isDraining: true))
                } else if settings.smartSwitchEnabled {
                    assessments.append(DrainAssessment(alias: acc.alias, isDraining: false))
                }
            } catch {
                DiagnosticsLog.shared.record(component: .quota, operation: .usageFetch, outcome: error is CancellationError ? .cancelled : .failed, level: .warning, code: DiagnosticCode.classify(error), correlationID: operationID, durationMilliseconds: Int(max(0, Date().timeIntervalSince(startedAt)) * 1_000))
            }
        }
        if settings.smartSwitchEnabled {
            let assessedAt = now
            await store.mergeDrainingAssessments(
                assessments,
                assessedAt: assessedAt,
                lookbackSeconds: lookback
            )
            await store.expireDrainingObservations(now: assessedAt, lookbackSeconds: lookback)
        } else if !(await store.currentDrainingAliases()).isEmpty {
            await store.setDrainingAliases([])
        }
        return refreshedAccounts
    }

}

struct EngineSink: ProxyEventSink {
    let engine: AppEngine
    func handle(_ event: ProxyEvent) async { await engine.forwardProxyEvent(event) }
}
