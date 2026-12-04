import Foundation

struct CutoverJournal: Codable, Equatable, Sendable {
    struct Phase1Baseline: Codable, Equatable, Sendable {
        let configuration: CutoverConfiguration
        let loadedServices: [String]
        let disabledServices: [String]
        let stoppedServices: [String]
        let proxyPort: Int?

        init(
            configuration: CutoverConfiguration,
            loadedServices: [String],
            disabledServices: [String],
            stoppedServices: [String],
            proxyPort: Int? = nil
        ) {
            self.configuration = configuration
            self.loadedServices = loadedServices
            self.disabledServices = disabledServices
            self.stoppedServices = stoppedServices
            self.proxyPort = proxyPort
        }

        private enum CodingKeys: String, CodingKey {
            case configuration, loadedServices, disabledServices, stoppedServices, proxyPort
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            configuration = try c.decode(CutoverConfiguration.self, forKey: .configuration)
            loadedServices = try c.decode([String].self, forKey: .loadedServices)
            disabledServices = try c.decode([String].self, forKey: .disabledServices)
            stoppedServices = try c.decode([String].self, forKey: .stoppedServices)
            proxyPort = try c.decodeIfPresent(Int.self, forKey: .proxyPort)
        }
    }

    var schemaVersion = 1
    var id = UUID()
    var status: CutoverPlan.Status = .applying
    var configuration: CutoverConfiguration
    let originalGateway: EmbeddedGatewaySettings
    var proxyPort: Int
    var localProxyPort: Int?
    var loadedServices: [String]
    var disabledServices: [String] = []
    var stoppedServices: [String] = []
    let imports: [GatewayAccountImporter.CutoverEntry]
    let accounts: CutoverPlan.Counts
    var completed: [CutoverStep] = []
    var pending: CutoverStep?
    var importWriteStarted = false
    var credentialsPublished = false
    var failureStep: CutoverStep?
    var failureCode: String?
    var phase2Baseline: Phase1Baseline?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, status, configuration, originalGateway, proxyPort, localProxyPort
        case loadedServices, disabledServices, stoppedServices, imports, accounts, completed, pending
        case importWriteStarted, credentialsPublished, failureStep, failureCode, phase2Baseline
    }

    init(
        schemaVersion: Int = 1,
        id: UUID = UUID(),
        status: CutoverPlan.Status = .applying,
        configuration: CutoverConfiguration,
        originalGateway: EmbeddedGatewaySettings,
        proxyPort: Int,
        localProxyPort: Int?,
        loadedServices: [String],
        disabledServices: [String] = [],
        stoppedServices: [String] = [],
        imports: [GatewayAccountImporter.CutoverEntry],
        accounts: CutoverPlan.Counts,
        completed: [CutoverStep] = [],
        pending: CutoverStep? = nil,
        importWriteStarted: Bool = false,
        credentialsPublished: Bool = false,
        failureStep: CutoverStep? = nil,
        failureCode: String? = nil,
        phase2Baseline: Phase1Baseline? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.status = status
        self.configuration = configuration
        self.originalGateway = originalGateway
        self.proxyPort = proxyPort
        self.localProxyPort = localProxyPort
        self.loadedServices = loadedServices
        self.disabledServices = disabledServices
        self.stoppedServices = stoppedServices
        self.imports = imports
        self.accounts = accounts
        self.completed = completed
        self.pending = pending
        self.importWriteStarted = importWriteStarted
        self.credentialsPublished = credentialsPublished
        self.failureStep = failureStep
        self.failureCode = failureCode
        self.phase2Baseline = phase2Baseline
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        id = try c.decode(UUID.self, forKey: .id)
        status = try c.decode(CutoverPlan.Status.self, forKey: .status)
        configuration = try c.decode(CutoverConfiguration.self, forKey: .configuration)
        originalGateway = try c.decode(EmbeddedGatewaySettings.self, forKey: .originalGateway)
        proxyPort = try c.decode(Int.self, forKey: .proxyPort)
        localProxyPort = try c.decodeIfPresent(Int.self, forKey: .localProxyPort)
        loadedServices = try c.decode([String].self, forKey: .loadedServices)
        disabledServices = try c.decodeIfPresent([String].self, forKey: .disabledServices) ?? []
        stoppedServices = try c.decodeIfPresent([String].self, forKey: .stoppedServices) ?? []
        imports = try c.decode([GatewayAccountImporter.CutoverEntry].self, forKey: .imports)
        accounts = try c.decode(CutoverPlan.Counts.self, forKey: .accounts)
        completed = try c.decode([CutoverStep].self, forKey: .completed)
        pending = try c.decodeIfPresent(CutoverStep.self, forKey: .pending)
        importWriteStarted = try c.decode(Bool.self, forKey: .importWriteStarted)
        credentialsPublished = try c.decode(Bool.self, forKey: .credentialsPublished)
        failureStep = try c.decodeIfPresent(CutoverStep.self, forKey: .failureStep)
        failureCode = try c.decodeIfPresent(String.self, forKey: .failureCode)
        phase2Baseline = try c.decodeIfPresent(Phase1Baseline.self, forKey: .phase2Baseline)
    }

    var steps: [CutoverStep] {
        CutoverStep.allCases.filter { $0 != .localProxy || localProxyPort != nil }
    }

    static func read(in directory: URL) throws -> Self? {
        guard let data = try CutoverFiles.read(url(in: directory)) else { return nil }
        let journal: Self
        do {
            journal = try JSONDecoder().decode(Self.self, from: data)
        } catch {
            throw CutoverError.unsafeJournal
        }
        let validPhase2 = journal.phase2Baseline == nil
            || ((journal.status == .applying || journal.status == .rollingBack || journal.status == .rollbackFailed)
                && journal.localProxyPort != nil
                && journal.completed.starts(with: [.preflight, .gatewayAccounts, .retireExternalGateway, .engine]))
        guard journal.schemaVersion == 1, journal.status != .planned,
              journal.completed == Array(journal.steps.prefix(journal.completed.count)),
              journal.pending == nil || journal.pending == journal.steps.dropFirst(journal.completed.count).first,
              journal.imports.allSatisfy({ GatewayAccountManagement.safeCredentialName($0.name) == $0.name }),
              validPhase2 else {
            throw CutoverError.unsafeJournal
        }
        return journal
    }

    static func url(in directory: URL) -> URL { directory.appendingPathComponent("journal.json") }
}

public actor CutoverOrchestrator {
    /// An in-memory snapshot, never written to the journal or included in CLI JSON.
    public struct ApplyConfirmation: Sendable, CustomReflectable {
        fileprivate let baseline: CutoverJournal?
        fileprivate let candidate: CutoverJournal
        fileprivate let phase2Gateway: EmbeddedGatewaySettings?

        public var customMirror: Mirror { Mirror(self, children: [Mirror.Child]()) }

        fileprivate func matches(_ candidate: CutoverJournal) -> Bool {
            var comparable = candidate
            // Full preparation allocates an ID that is not part of the confirmed destination.
            comparable.id = self.candidate.id
            return comparable == self.candidate
        }
    }

    struct Actions: Sendable {
        let gatewaySettings: @Sendable () throws -> EmbeddedGatewaySettings
        let saveGatewaySettings: @Sendable (EmbeddedGatewaySettings) throws -> Void
        let startGateway: @Sendable (EmbeddedGatewaySettings) async throws -> Void
        let stopGateway: @Sendable () async throws -> Void
        let gatewayCredentials: @Sendable () async throws -> Set<String>
        let setEngine: @Sendable (CodexRoutingEngine, Int?) async throws -> Void
        let catalogHealthy: @Sendable (Int, CodexRoutingEngine) async -> Bool
        let proxyPort: @Sendable () async throws -> Int
        let configuredProxyPort: @Sendable () async -> Int
        let localProxyPort: Int?
        let validateLocalProxy: @Sendable (URL?) throws -> Void
        let startLocalProxy: @Sendable (Int, URL?) async throws -> Void
        let stopLocalProxy: @Sendable () async throws -> Void
        let shutdownLocalProxyForTermination: @Sendable () async -> Void
        let localProxyReady: @Sendable () async -> Bool
        let serviceController: any CutoverServiceControlling
        let portIsFree: @Sendable (Int) -> Bool
        let portIsListening: @Sendable (Int) -> Bool

        init(
            gatewaySettings: @escaping @Sendable () throws -> EmbeddedGatewaySettings,
            saveGatewaySettings: @escaping @Sendable (EmbeddedGatewaySettings) throws -> Void,
            startGateway: @escaping @Sendable (EmbeddedGatewaySettings) async throws -> Void,
            stopGateway: @escaping @Sendable () async throws -> Void,
            gatewayCredentials: @escaping @Sendable () async throws -> Set<String>,
            setEngine: @escaping @Sendable (CodexRoutingEngine, Int?) async throws -> Void,
            catalogHealthy: @escaping @Sendable (Int, CodexRoutingEngine) async -> Bool,
            proxyPort: @escaping @Sendable () async throws -> Int,
            configuredProxyPort: @escaping @Sendable () async -> Int,
            localProxyPort: Int?,
            validateLocalProxy: @escaping @Sendable (URL?) throws -> Void,
            startLocalProxy: @escaping @Sendable (Int, URL?) async throws -> Void,
            stopLocalProxy: @escaping @Sendable () async throws -> Void,
            shutdownLocalProxyForTermination: (@Sendable () async -> Void)? = nil,
            localProxyReady: @escaping @Sendable () async -> Bool,
            serviceController: any CutoverServiceControlling,
            portIsFree: @escaping @Sendable (Int) -> Bool,
            portIsListening: @escaping @Sendable (Int) -> Bool
        ) {
            self.gatewaySettings = gatewaySettings
            self.saveGatewaySettings = saveGatewaySettings
            self.startGateway = startGateway
            self.stopGateway = stopGateway
            self.gatewayCredentials = gatewayCredentials
            self.setEngine = setEngine
            self.catalogHealthy = catalogHealthy
            self.proxyPort = proxyPort
            self.configuredProxyPort = configuredProxyPort
            self.localProxyPort = localProxyPort
            self.validateLocalProxy = validateLocalProxy
            self.startLocalProxy = startLocalProxy
            self.stopLocalProxy = stopLocalProxy
            self.shutdownLocalProxyForTermination = shutdownLocalProxyForTermination ?? { try? await stopLocalProxy() }
            self.localProxyReady = localProxyReady
            self.serviceController = serviceController
            self.portIsFree = portIsFree
            self.portIsListening = portIsListening
        }
    }

    let directory: URL
    private let configurationURL: URL
    private let importer: GatewayAccountImporter
    private let actions: Actions
    private let deadline: Duration
    private let diagnosticsLog: DiagnosticsLog
    private let writeJournal: @Sendable (CutoverJournal, URL) throws -> Void
    private var shuttingDownForTermination = false

    init(supportDirectory: URL, configurationURL: URL? = nil, importer: GatewayAccountImporter,
         actions: Actions, healthDeadline: Duration = .seconds(20),
         diagnosticsLog: DiagnosticsLog = .shared,
         writeJournal: @escaping @Sendable (CutoverJournal, URL) throws -> Void = { try CutoverFiles.write($0, to: $1) }) {
        directory = CutoverFiles.directory(in: supportDirectory)
        self.configurationURL = configurationURL ?? supportDirectory.appendingPathComponent("cutover.local.json")
        self.importer = importer
        self.actions = actions
        self.deadline = healthDeadline
        self.diagnosticsLog = diagnosticsLog
        self.writeJournal = writeJournal
    }

    public func run(
        _ operation: CutoverOperation,
        expectingLocalProxyAdoptionOnly: Bool = false,
        expectedApplyLocalProxyAdoption: Bool? = nil,
        expectedApplyConfirmation: ApplyConfirmation? = nil
    ) async -> CutoverPlan {
        let startedAt = ContinuousClock.now
        let runCorrelationID = UUID()
        do {
            if operation == .plan {
                return try await previewApply(startedAt: startedAt).plan
            }
            let lock = try CutoverLock(directory: directory, exclusive: true)
            defer { withExtendedLifetime(lock) {} }
            let existing = try read()
            if operation == .rollback {
                guard var journal = existing else { throw CutoverError.invalidState }
                if let baseline = journal.phase2Baseline {
                    return await rollbackPhase2(&journal, baseline: baseline, operation: operation, startedAt: startedAt)
                }
                if expectingLocalProxyAdoptionOnly {
                    logLifecycle(outcome: .failed, level: .warning,
                                 code: CutoverError.invalidState.diagnosticCode,
                                 correlationID: journal.id,
                                 durationMilliseconds: Self.elapsedMilliseconds(since: startedAt))
                    var rejected = journal
                    rejected.failureCode = CutoverError.invalidState.rawValue
                    return report(rejected, for: operation)
                }
                if journal.status != .rolledBack { await rollback(&journal) }
                return report(journal, for: operation)
            }
            if let expectedApplyConfirmation, expectedApplyConfirmation.baseline != existing {
                throw CutoverError.configChanged
            }
            var journal: CutoverJournal
            var adoptedPhase2 = false
            switch existing?.status {
            case .applied:
                if let adopted = try await phase2Candidate(from: existing!) {
                    guard expectedApplyLocalProxyAdoption != false else { throw CutoverError.invalidState }
                    if let expectedApplyConfirmation {
                        guard expectedApplyConfirmation.matches(adopted.journal),
                              expectedApplyConfirmation.phase2Gateway == adopted.gateway else {
                            throw CutoverError.configChanged
                        }
                        _ = try targetGatewaySettings(for: adopted.journal,
                                                      confirmedPhase2Gateway: expectedApplyConfirmation.phase2Gateway)
                    }
                    journal = adopted.journal
                    adoptedPhase2 = true
                    try save(journal)
                } else {
                    guard expectedApplyLocalProxyAdoption != true else { throw CutoverError.invalidState }
                    if expectedApplyConfirmation != nil { throw CutoverError.configChanged }
                    return report(existing!, for: operation)
                }
            case .applying:
                journal = existing!
                if let expectedApplyLocalProxyAdoption,
                   expectedApplyLocalProxyAdoption != (journal.phase2Baseline != nil) {
                    throw CutoverError.invalidState
                }
                if let baseline = journal.phase2Baseline {
                    adoptedPhase2 = true
                    if let expectedApplyConfirmation {
                        _ = try targetGatewaySettings(for: journal,
                                                      confirmedPhase2Gateway: expectedApplyConfirmation.phase2Gateway)
                    }
                    guard let loaded = try CutoverConfiguration.loadLocalProxyAdoption(configurationURL),
                          try Self.mergePhase2Configuration(existing: baseline.configuration, loaded: loaded) == journal.configuration else {
                        throw CutoverError.configChanged
                    }
                } else {
                    guard try CutoverConfiguration.load(configurationURL) == journal.configuration else {
                        throw CutoverError.configChanged
                    }
                }
                if expectedApplyConfirmation != nil,
                   await actions.configuredProxyPort() != journal.proxyPort {
                    throw CutoverError.configChanged
                }
            case .rollingBack, .rollbackFailed:
                throw CutoverError.invalidState
            default:
                // A confirmation for local-proxy adoption never permits full cutover.
                guard expectedApplyLocalProxyAdoption != true else { throw CutoverError.invalidState }
                journal = try await prepare()
                if let expectedApplyConfirmation, !expectedApplyConfirmation.matches(journal) {
                    throw CutoverError.configChanged
                }
                if journal.accounts.conflict > 0 {
                    return failedPlan(operation: operation, error: .accountConflict,
                                      accounts: journal.accounts, correlationID: journal.id, startedAt: startedAt)
                }
                if journal.accounts.alreadyPresent > 0 {
                    return failedPlan(operation: operation, error: .accountsAlreadyPresent,
                                      accounts: journal.accounts, correlationID: journal.id, startedAt: startedAt)
                }
                if journal.accounts.ready == 0 || journal.imports.isEmpty {
                    return failedPlan(operation: operation, error: .noAccountsReady,
                                      accounts: journal.accounts, correlationID: journal.id, startedAt: startedAt)
                }
                try save(journal)
            }
            logLifecycle(outcome: .started, correlationID: journal.id, count: journal.steps.count)
            let expectedEnginePort = expectedApplyConfirmation != nil ? journal.proxyPort : nil
            for step in journal.steps.dropFirst(journal.completed.count) {
                // A confirmation invalidated between steps must not mark an unattempted
                // step pending or trigger rollback as though it already ran.
                if let expectedEnginePort, await actions.configuredProxyPort() != expectedEnginePort {
                    throw CutoverError.configChanged
                }
                do {
                    journal.pending = step
                    try save(journal)
                    try await apply(step, journal: &journal,
                                    confirmedPhase2Gateway: expectedApplyConfirmation?.phase2Gateway,
                                    expectedEnginePort: expectedEnginePort)
                    var finalized = journal
                    finalized.completed.append(step)
                    finalized.pending = nil
                    if step == .finalize {
                        finalized.status = .applied
                        finalized.phase2Baseline = nil
                    }
                    try save(finalized)
                    journal = finalized
                } catch {
                    let cutoverError = CutoverError.classify(error)
                    // If the listener destination changed during this step, preserve
                    // its durable pending marker for explicitly authorized recovery.
                    // Implicit rollback must not restart at an unconfirmed destination.
                    if let expectedEnginePort, await actions.configuredProxyPort() != expectedEnginePort {
                        throw CutoverError.configChanged
                    }
                    journal.failureStep = step
                    journal.failureCode = cutoverError.rawValue
                    logLifecycle(outcome: .failed, level: .error, code: cutoverError.diagnosticCode,
                                 correlationID: journal.id,
                                 durationMilliseconds: Self.elapsedMilliseconds(since: startedAt),
                                 count: CutoverStep.allCases.firstIndex(of: step))
                    if let baseline = journal.phase2Baseline {
                        return await rollbackPhase2(&journal, baseline: baseline, operation: operation, startedAt: startedAt)
                    }
                    await rollback(&journal, expectedEnginePort: expectedEnginePort)
                    break
                }
            }
            if journal.status == .applied {
                logLifecycle(outcome: .succeeded, correlationID: journal.id,
                             durationMilliseconds: Self.elapsedMilliseconds(since: startedAt),
                             count: journal.completed.count)
            }
            return report(journal, for: operation, localProxyAdoption: adoptedPhase2 && journal.status == .applied)
        } catch {
            let cutoverError = CutoverError.classify(error)
            return failedPlan(operation: operation, error: cutoverError, accounts: .init(),
                              correlationID: runCorrelationID, startedAt: startedAt)
        }
    }

    /// Preview the exact candidate that will be revalidated under the apply lock.
    public func planApplyConfirmation() async -> (plan: CutoverPlan, confirmation: ApplyConfirmation?) {
        let startedAt = ContinuousClock.now
        do {
            return try await previewApply(startedAt: startedAt)
        } catch {
            return (failedPlan(operation: .plan, error: CutoverError.classify(error), accounts: .init(),
                               correlationID: UUID(), startedAt: startedAt), nil)
        }
    }

    private func previewApply(startedAt: ContinuousClock.Instant) async throws
        -> (plan: CutoverPlan, confirmation: ApplyConfirmation?) {
        let existing = try read()
        if let journal = existing, journal.status != .rolledBack {
            if let adopted = try await phase2Candidate(from: journal) {
                logLifecycle(outcome: .succeeded, correlationID: adopted.journal.id,
                             durationMilliseconds: Self.elapsedMilliseconds(since: startedAt), count: 2)
                let plan = CutoverPlan(schemaVersion: 1, operation: .plan, status: .planned,
                                       steps: [.localProxy, .finalize], completedSteps: [],
                                       accounts: journal.accounts, failureStep: nil, failureCode: nil)
                return (plan, ApplyConfirmation(baseline: existing, candidate: adopted.journal,
                                                 phase2Gateway: adopted.gateway))
            }
            logLifecycle(outcome: .succeeded, correlationID: journal.id,
                         durationMilliseconds: Self.elapsedMilliseconds(since: startedAt),
                         count: journal.completed.count)
            guard journal.status == .applying else { return (report(journal, for: .plan), nil) }
            let phase2Gateway = journal.phase2Baseline != nil ? try targetGatewaySettings(for: journal) : nil
            return (report(journal, for: .plan),
                    ApplyConfirmation(baseline: existing, candidate: journal, phase2Gateway: phase2Gateway))
        }
        let input = try await prepare()
        logLifecycle(outcome: .succeeded, correlationID: input.id,
                     durationMilliseconds: Self.elapsedMilliseconds(since: startedAt), count: input.steps.count)
        let plan = CutoverPlan(schemaVersion: 1, operation: .plan, status: .planned, steps: input.steps,
                               completedSteps: [], accounts: input.accounts, failureStep: nil, failureCode: nil)
        return (plan, ApplyConfirmation(baseline: existing, candidate: input, phase2Gateway: nil))
    }

    /// A completed cutover is the durable owner of the optional bundled proxy after app restart.
    public func restoreAppliedLocalProxy() async throws {
        guard !shuttingDownForTermination else { throw CutoverError.unavailable }
        guard try read()?.status == .applied else { return }
        let lock = try CutoverLock(directory: directory, exclusive: true)
        defer { withExtendedLifetime(lock) {} }
        guard !shuttingDownForTermination else { throw CutoverError.unavailable }
        guard let journal = try read(), journal.status == .applied, let port = journal.localProxyPort else { return }
        guard actions.localProxyPort == port else {
            throw actions.localProxyPort == nil ? CutoverError.localProxyUnavailable : CutoverError.localProxyUnhealthy
        }
        try await startLocalProxy(port, journal: journal)
    }

    public func shutdownLocalProxy() async { try? await actions.stopLocalProxy() }

    public func shutdownLocalProxyForTermination() async {
        shuttingDownForTermination = true
        await actions.shutdownLocalProxyForTermination()
    }

    public nonisolated func activeProgress() -> CutoverPlan? {
        guard let journal = try? CutoverJournal.read(in: directory),
              journal.status == .applying || journal.status == .rollingBack else { return nil }
        return Self.report(journal, for: .plan)
    }

    public nonisolated func allowsGatewayStartup() -> Bool {
        do {
            guard let journal = try CutoverJournal.read(in: directory) else { return true }
            return journal.status == .applied || journal.status == .rolledBack
        } catch { return false }
    }

    private func read() throws -> CutoverJournal? { try CutoverJournal.read(in: directory) }

    private func save(_ journal: CutoverJournal) throws {
        do { try writeJournal(journal, CutoverJournal.url(in: directory)) }
        catch { throw CutoverError.journalWrite }
    }

    private func report(
        _ journal: CutoverJournal,
        for operation: CutoverOperation,
        localProxyAdoption: Bool = false
    ) -> CutoverPlan {
        Self.report(journal, for: operation, localProxyAdoption: localProxyAdoption)
    }

    private static func report(
        _ journal: CutoverJournal,
        for operation: CutoverOperation,
        localProxyAdoption: Bool = false
    ) -> CutoverPlan {
        let phase2 = localProxyAdoption || journal.phase2Baseline != nil
        let steps: [CutoverStep] = phase2 ? [.localProxy, .finalize] : journal.steps
        let completedSteps = phase2
            ? journal.completed.filter { $0 == .localProxy || $0 == .finalize }
            : journal.completed
        return .init(schemaVersion: 1, operation: operation, status: journal.status, steps: steps,
                     completedSteps: completedSteps, accounts: journal.accounts, failureStep: journal.failureStep,
                     failureCode: journal.failureCode)
    }

    private func failedPlan(
        operation: CutoverOperation,
        error: CutoverError,
        accounts: CutoverPlan.Counts,
        correlationID: UUID,
        startedAt: ContinuousClock.Instant
    ) -> CutoverPlan {
        logLifecycle(outcome: .failed, level: operation == .plan ? .warning : .error,
                     code: error.diagnosticCode, correlationID: correlationID,
                     durationMilliseconds: Self.elapsedMilliseconds(since: startedAt))
        return .init(schemaVersion: 1, operation: operation, status: .planned, steps: [], completedSteps: [],
                     accounts: accounts, failureStep: nil, failureCode: error.rawValue)
    }

    private func logLifecycle(
        outcome: DiagnosticOutcome,
        level: DiagnosticLevel = .info,
        code: DiagnosticCode = .none,
        correlationID: UUID,
        durationMilliseconds: Int? = nil,
        count: Int? = nil
    ) {
        diagnosticsLog.record(
            component: .app,
            operation: .lifecycle,
            outcome: outcome,
            level: level,
            code: code,
            correlationID: correlationID,
            durationMilliseconds: durationMilliseconds,
            count: count
        )
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now)
        return max(0, Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
    }

    private func sourcePlans(_ config: CutoverConfiguration) throws -> [GatewayAccountImporter.Plan] {
        var sources: [GatewayAccountImporter.Source] = [.codexswap]
        if let path = config.externalGatewayAuthDir { sources.append(.external(URL(fileURLWithPath: path, isDirectory: true))) }
        return try sources.map(importer.plan)
    }

    static func mergePhase2Configuration(
        existing: CutoverConfiguration,
        loaded: CutoverConfiguration
    ) throws -> CutoverConfiguration {
        let externalServices = existing.externalServices.filter { $0.role == .externalGateway }
        let localServices = loaded.externalServices.filter { $0.role != .externalGateway }
        let combined = externalServices + localServices
        guard combined.count <= 32, Set(combined.map(\.label)).count == combined.count else {
            throw CutoverError.invalidConfig
        }
        return CutoverConfiguration(
            externalGatewayAuthDir: existing.externalGatewayAuthDir,
            externalServices: combined,
            localProxyStateDirectory: loaded.localProxyStateDirectory
        )
    }

    private func phase2Candidate(from existing: CutoverJournal) async throws
        -> (journal: CutoverJournal, gateway: EmbeddedGatewaySettings)? {
        guard existing.status == .applied, existing.localProxyPort == nil,
              let localPort = actions.localProxyPort else { return nil }
        guard let loaded = try CutoverConfiguration.loadLocalProxyAdoption(configurationURL) else { return nil }
        let merged = try Self.mergePhase2Configuration(existing: existing.configuration, loaded: loaded)
        let localServices = merged.externalServices.filter { $0.role != .externalGateway }
        guard localServices.filter({ $0.role == .localProxy }).count <= 1,
              localServices.allSatisfy({ $0.port == nil || $0.port == localPort }) else {
            throw CutoverError.invalidConfig
        }
        let gateway = try actions.gatewaySettings()
        guard gateway.engine == .gateway, gateway.embeddedGatewayEnabled else { throw CutoverError.invalidState }
        let proxyPort = try await actions.proxyPort()
        try actions.validateLocalProxy(merged.localProxyStateDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) })
        if !localServices.contains(where: { $0.role == .localProxy }), !actions.portIsFree(localPort) {
            throw CutoverError.portUnavailable
        }
        let externalPorts = merged.externalServices.filter { $0.role == .externalGateway }.compactMap(\.port)
        let ports = [proxyPort, gateway.port] + externalPorts + [localPort]
        guard ports.allSatisfy(EmbeddedGatewaySettings.portRange.contains), Set(ports).count == ports.count else {
            throw CutoverError.invalidConfig
        }
        var loadedLocal: [String] = []
        for service in localServices {
            if try await actions.serviceController.isLoaded(service.label) { loadedLocal.append(service.label) }
            if let port = servicePort(service, localPort: localPort) {
                let expected = loadedLocal.contains(service.label) ? actions.portIsListening(port) : actions.portIsFree(port)
                guard expected else { throw CutoverError.portUnavailable }
            }
        }
        var adopted = existing
        adopted.status = .applying
        adopted.configuration = merged
        adopted.proxyPort = proxyPort
        adopted.localProxyPort = localPort
        adopted.loadedServices = existing.loadedServices + loadedLocal.filter { !existing.loadedServices.contains($0) }
        adopted.completed = [.preflight, .gatewayAccounts, .retireExternalGateway, .engine]
        adopted.pending = nil
        adopted.failureStep = nil
        adopted.failureCode = nil
        adopted.phase2Baseline = .init(
            configuration: existing.configuration,
            loadedServices: existing.loadedServices,
            disabledServices: existing.disabledServices,
            stoppedServices: existing.stoppedServices,
            proxyPort: existing.proxyPort
        )
        return (adopted, gateway)
    }

    private func prepare() async throws -> CutoverJournal {
        let config = try CutoverConfiguration.load(configurationURL)
        let gateway = try actions.gatewaySettings()
        guard gateway.engine == .legacy else { throw CutoverError.invalidState }
        let proxyPort = try await actions.proxyPort()
        let localServices = config.externalServices.filter { $0.role != .externalGateway }
        let localRequested = !localServices.isEmpty || config.localProxyStateDirectory != nil
        let localPort = localRequested ? actions.localProxyPort : nil
        if let localPort {
            guard localServices.filter({ $0.role == .localProxy }).count <= 1,
                  localServices.allSatisfy({ $0.port == nil || $0.port == localPort }) else { throw CutoverError.invalidConfig }
            try actions.validateLocalProxy(config.localProxyStateDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) })
            if !localServices.contains(where: { $0.role == .localProxy }), !actions.portIsFree(localPort) {
                throw CutoverError.portUnavailable
            }
        }
        let externalPorts = config.externalServices.filter { $0.role == .externalGateway }.compactMap(\.port)
        let ports = [proxyPort, gateway.port] + externalPorts + [localPort].compactMap { $0 }
        guard ports.allSatisfy(EmbeddedGatewaySettings.portRange.contains), Set(ports).count == ports.count else {
            throw CutoverError.invalidConfig
        }
        var loaded: [String] = []
        for service in config.externalServices where service.role == .externalGateway || localPort != nil {
            if try await actions.serviceController.isLoaded(service.label) { loaded.append(service.label) }
            if let port = servicePort(service, localPort: localPort) {
                let expected = loaded.contains(service.label) ? actions.portIsListening(port) : actions.portIsFree(port)
                guard expected else { throw CutoverError.portUnavailable }
            }
        }
        let plans = try sourcePlans(config)
        let imports = plans.flatMap(\.cutoverEntries)
        let names = imports.map { $0.name.lowercased() }
        let identities = imports.compactMap(\.identity)
        let codexIDs = imports.compactMap(\.codexID)
        var counts = CutoverPlan.Counts()
        for row in plans.flatMap(\.report.accounts) {
            switch row.disposition {
            case .ready: counts.ready += 1
            case .alreadyPresent: counts.alreadyPresent += 1
            case .conflict: counts.conflict += 1
            case .skipped: counts.skipped += 1
            }
        }
        counts.conflict += names.count - Set(names).count + identities.count - Set(identities).count
        counts.conflict += codexIDs.count - Set(codexIDs).count
        return .init(configuration: config, originalGateway: gateway, proxyPort: proxyPort,
                     localProxyPort: localPort, loadedServices: loaded, imports: imports, accounts: counts)
    }

    private func apply(_ step: CutoverStep, journal: inout CutoverJournal,
                       confirmedPhase2Gateway: EmbeddedGatewaySettings?,
                       expectedEnginePort: Int?) async throws {
        var gateway = journal.originalGateway
        gateway.embeddedGatewayEnabled = true
        switch step {
        case .preflight:
            guard actions.portIsListening(journal.proxyPort) else { throw CutoverError.portUnavailable }
            try await actions.startGateway(gateway)
            _ = try await actions.gatewayCredentials()
        case .gatewayAccounts:
            if !journal.credentialsPublished {
                try await actions.stopGateway()
                // The importer needs both writers stopped before the first destination write.
                try await stopServices(externalServices(journal), journal: &journal)
                let plans = try sourcePlans(journal.configuration)
                guard plans.flatMap(\.cutoverEntries) == journal.imports,
                      !plans.flatMap(\.report.accounts).contains(where: {
                          $0.disposition == .conflict || ($0.disposition == .alreadyPresent && !journal.importWriteStarted)
                      }) else {
                    throw CutoverError.sourceChanged
                }
                journal.importWriteStarted = true
                try save(journal)
                for plan in plans { try importer.applyForCutover(plan) }
                journal.credentialsPublished = true
                try save(journal)
            }
            try await actions.startGateway(gateway)
            let actual = try await actions.gatewayCredentials()
            guard Set(journal.imports.map(\.name)).isSubset(of: actual) else { throw CutoverError.credentialHealth }
        case .retireExternalGateway:
            try await verifyStopped(externalServices(journal), journal: journal)
        case .engine:
            gateway.engine = .gateway
            try await actions.startGateway(gateway)
            try actions.saveGatewaySettings(gateway)
            try await actions.setEngine(.gateway, expectedEnginePort)
            try await verifyCatalog(journal.proxyPort, engine: .gateway)
            _ = try await actions.gatewayCredentials()
        case .localProxy:
            guard let port = journal.localProxyPort else { throw CutoverError.invalidConfig }
            try await actions.startGateway(try targetGatewaySettings(for: journal, confirmedPhase2Gateway: confirmedPhase2Gateway))
            try await stopServices(localServices(journal), journal: &journal, verifyPort: false)
            try await startLocalProxy(port, journal: journal)
        case .finalize:
            try await actions.startGateway(try targetGatewaySettings(for: journal, confirmedPhase2Gateway: confirmedPhase2Gateway))
            try await verifyCatalog(journal.proxyPort, engine: .gateway)
        }
    }

    private func targetGatewaySettings(for journal: CutoverJournal,
                                       confirmedPhase2Gateway: EmbeddedGatewaySettings? = nil) throws -> EmbeddedGatewaySettings {
        if journal.phase2Baseline != nil {
            let live = try actions.gatewaySettings()
            guard live.engine == .gateway, live.embeddedGatewayEnabled else { throw CutoverError.invalidState }
            if let confirmedPhase2Gateway, live != confirmedPhase2Gateway {
                throw CutoverError.configChanged
            }
            return live
        }
        var gateway = journal.originalGateway
        gateway.embeddedGatewayEnabled = true
        gateway.engine = .gateway
        return gateway
    }

    private func rollbackPhase2(
        _ journal: inout CutoverJournal,
        baseline: CutoverJournal.Phase1Baseline,
        operation: CutoverOperation,
        startedAt: ContinuousClock.Instant
    ) async -> CutoverPlan {
        let failedStep = journal.failureStep
        let failedCode = journal.failureCode
        let correlationID = journal.id
        journal.status = .rollingBack
        logLifecycle(outcome: .retrying, level: .warning,
                     code: failedCode.flatMap(CutoverError.init(rawValue:))?.diagnosticCode ?? .none,
                     correlationID: correlationID)
        do {
            try save(journal)
            while let step = journal.pending ?? journal.completed.last,
                  step == .localProxy || step == .finalize {
                try await undo(step, journal: &journal)
                if journal.pending == nil { journal.completed.removeLast() }
                journal.pending = nil
                try save(journal)
            }
            var restored = journal
            restored.configuration = baseline.configuration
            if let baselineProxyPort = baseline.proxyPort {
                restored.proxyPort = baselineProxyPort
            }
            restored.localProxyPort = nil
            restored.loadedServices = baseline.loadedServices
            restored.disabledServices = baseline.disabledServices
            restored.stoppedServices = baseline.stoppedServices
            restored.completed = [.preflight, .gatewayAccounts, .retireExternalGateway, .engine, .finalize]
            restored.pending = nil
            restored.failureStep = nil
            restored.failureCode = nil
            restored.phase2Baseline = nil
            restored.status = .applied
            try save(restored)
            journal = restored
            logLifecycle(outcome: .changed, level: .warning, correlationID: correlationID,
                         durationMilliseconds: Self.elapsedMilliseconds(since: startedAt))
            return .init(schemaVersion: 1, operation: operation, status: .rolledBack,
                         steps: [.localProxy, .finalize], completedSteps: [],
                         accounts: journal.accounts, failureStep: failedStep, failureCode: failedCode)
        } catch {
            let rollbackError = CutoverError.classify(error)
            journal.status = .rollbackFailed
            journal.failureCode = rollbackError.rawValue
            try? save(journal)
            logLifecycle(outcome: .failed, level: .error, code: rollbackError.diagnosticCode,
                         correlationID: correlationID,
                         durationMilliseconds: Self.elapsedMilliseconds(since: startedAt))
            return report(journal, for: operation)
        }
    }

    private func rollback(_ journal: inout CutoverJournal, expectedEnginePort: Int? = nil) async {
        let startedAt = ContinuousClock.now
        journal.status = .rollingBack
        logLifecycle(outcome: .retrying, level: .warning,
                     code: journal.failureCode.flatMap(CutoverError.init(rawValue:))?.diagnosticCode ?? .none,
                     correlationID: journal.id)
        do {
            try save(journal)
            while let step = journal.pending ?? journal.completed.last {
                try await undo(step, journal: &journal, expectedEnginePort: expectedEnginePort)
                if journal.pending == nil { journal.completed.removeLast() }
                journal.pending = nil
                try save(journal)
            }
            try actions.saveGatewaySettings(journal.originalGateway)
            if journal.originalGateway.embeddedGatewayEnabled { try await actions.startGateway(journal.originalGateway) }
            journal.status = .rolledBack
            try save(journal)
            logLifecycle(outcome: .changed, level: .info, correlationID: journal.id,
                         durationMilliseconds: Self.elapsedMilliseconds(since: startedAt))
        } catch {
            let rollbackError = CutoverError.classify(error)
            journal.status = .rollbackFailed
            journal.failureCode = rollbackError.rawValue
            try? save(journal)
            logLifecycle(outcome: .failed, level: .error, code: rollbackError.diagnosticCode,
                         correlationID: journal.id,
                         durationMilliseconds: Self.elapsedMilliseconds(since: startedAt))
        }
    }

    private func undo(_ step: CutoverStep, journal: inout CutoverJournal,
                      expectedEnginePort: Int? = nil) async throws {
        switch step {
        case .localProxy:
            try await actions.stopLocalProxy()
            try await restoreServices(localServices(journal), journal: &journal)
        case .engine:
            if let expectedEnginePort, await actions.configuredProxyPort() != expectedEnginePort {
                throw CutoverError.configChanged
            }
            try actions.saveGatewaySettings(journal.originalGateway)
            try await actions.setEngine(.legacy, expectedEnginePort)
            try await verifyCatalog(journal.proxyPort, engine: .legacy)
        case .gatewayAccounts:
            try await actions.stopGateway()
            if journal.importWriteStarted {
                let archive = directory.appendingPathComponent("retired-\(journal.id.uuidString)", isDirectory: true)
                try importer.retireCutoverImports(journal.imports, mayHaveRefreshed: journal.credentialsPublished, archive: archive)
            }
            try await restoreServices(externalServices(journal), journal: &journal)
        case .preflight:
            try await actions.stopGateway()
        case .retireExternalGateway, .finalize:
            break
        }
    }

    private func verifyCatalog(_ port: Int, engine: CodexRoutingEngine) async throws {
        try await wait(.catalogUnhealthy) { await self.actions.catalogHealthy(port, engine) }
    }

    private func externalServices(_ journal: CutoverJournal) -> [CutoverConfiguration.Service] {
        journal.configuration.externalServices.filter { $0.role == .externalGateway }
    }

    private func localServices(_ journal: CutoverJournal) -> [CutoverConfiguration.Service] {
        let services = journal.configuration.externalServices
        return services.filter { $0.role == .localProxyMonitor } + services.filter { $0.role == .localProxy }
    }

    private func servicePort(_ service: CutoverConfiguration.Service, localPort: Int?) -> Int? {
        switch service.role {
        case .externalGateway: service.port
        case .localProxy: localPort
        case .localProxyMonitor: nil
        }
    }

    private func stopServices(_ services: [CutoverConfiguration.Service], journal: inout CutoverJournal,
                              verifyPort: Bool = true) async throws {
        var states: [(service: CutoverConfiguration.Service, loaded: Bool, alreadyDisabled: Bool)] = []
        states.reserveCapacity(services.count)
        for service in services {
            let loaded = try await actions.serviceController.isLoaded(service.label)
            if loaded {
                guard journal.loadedServices.contains(service.label) else { throw CutoverError.serviceUnavailable }
            }
            let alreadyDisabled = try await actions.serviceController.isDisabled(service.label)
            states.append((service, loaded, alreadyDisabled))
        }
        for (service, loaded, alreadyDisabled) in states {
            if !alreadyDisabled {
                if !journal.disabledServices.contains(service.label) {
                    journal.disabledServices.append(service.label)
                    try save(journal)
                }
                try await actions.serviceController.disable(service.label)
            }
            if loaded {
                try await actions.serviceController.bootout(service.label)
                if !journal.stoppedServices.contains(service.label) {
                    journal.stoppedServices.append(service.label)
                    try save(journal)
                }
            }
        }
        try await verifyStopped(services, journal: journal, verifyPort: verifyPort)
    }

    private func verifyStopped(_ services: [CutoverConfiguration.Service], journal: CutoverJournal,
                               verifyPort: Bool = true) async throws {
        for service in services {
            guard try await !actions.serviceController.isLoaded(service.label) else { throw CutoverError.serviceUnavailable }
            if verifyPort, let port = servicePort(service, localPort: journal.localProxyPort) {
                try await wait(.portUnavailable) { self.actions.portIsFree(port) }
            }
        }
    }

    private func restoreServices(_ services: [CutoverConfiguration.Service], journal: inout CutoverJournal) async throws {
        for service in services.reversed() {
            let shouldEnable = journal.disabledServices.contains(service.label)
            let shouldBootstrap = journal.loadedServices.contains(service.label)
            guard shouldEnable || shouldBootstrap else { continue }
            if shouldEnable {
                try await actions.serviceController.enable(service.label)
                journal.disabledServices.removeAll { $0 == service.label }
                try save(journal)
            }
            guard shouldBootstrap else { continue }
            if try await !actions.serviceController.isLoaded(service.label) {
                try service.validatePlist()
                if let port = servicePort(service, localPort: journal.localProxyPort) {
                    try await wait(.portUnavailable) { self.actions.portIsFree(port) }
                }
                try await actions.serviceController.bootstrap(service.plistPath)
                journal.stoppedServices.removeAll { $0 == service.label }
                try save(journal)
            }
            guard try await actions.serviceController.isLoaded(service.label) else { throw CutoverError.serviceUnavailable }
            if let port = servicePort(service, localPort: journal.localProxyPort) {
                try await wait(.portUnavailable) { self.actions.portIsListening(port) }
            }
        }
    }

    private func startLocalProxy(_ port: Int, journal: CutoverJournal) async throws {
        guard !shuttingDownForTermination else { throw CutoverError.unavailable }
        try await verifyStopped(localServices(journal), journal: journal, verifyPort: false)
        guard !shuttingDownForTermination else { throw CutoverError.unavailable }
        if await actions.localProxyReady(), actions.portIsListening(port) { return }
        try await wait(.portUnavailable) { self.shuttingDownForTermination || self.actions.portIsFree(port) }
        guard !shuttingDownForTermination else { throw CutoverError.unavailable }
        let state = journal.configuration.localProxyStateDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
        try await actions.startLocalProxy(port, state)
        if shuttingDownForTermination {
            await actions.shutdownLocalProxyForTermination()
            throw CutoverError.unavailable
        }
        try await wait(.localProxyUnhealthy) {
            if self.shuttingDownForTermination { return true }
            guard await self.actions.localProxyReady() else { return false }
            return self.actions.portIsListening(port)
        }
        if shuttingDownForTermination {
            await actions.shutdownLocalProxyForTermination()
            throw CutoverError.unavailable
        }
    }

    private func wait(_ error: CutoverError, until predicate: () async -> Bool) async throws {
        let end = ContinuousClock.now + deadline
        repeat {
            if await predicate() { return }
            try await Task.sleep(until: min(end, .now + .milliseconds(100)), clock: .continuous)
        } while .now < end
        throw error
    }
}
