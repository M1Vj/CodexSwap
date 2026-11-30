import Foundation

struct CutoverJournal: Codable, Sendable {
    var schemaVersion = 1
    var id = UUID()
    var status: CutoverPlan.Status = .applying
    let configuration: CutoverConfiguration
    let originalGateway: EmbeddedGatewaySettings
    let proxyPort: Int
    let localProxyPort: Int?
    let loadedServices: [String]
    let imports: [GatewayAccountImporter.CutoverEntry]
    let accounts: CutoverPlan.Counts
    var completed: [CutoverStep] = []
    var pending: CutoverStep?
    var importWriteStarted = false
    var credentialsPublished = false
    var failureStep: CutoverStep?
    var failureCode: String?

    var steps: [CutoverStep] {
        CutoverStep.allCases.filter { $0 != .localProxy || localProxyPort != nil }
    }

    static func read(in directory: URL) throws -> Self? {
        guard let data = try CutoverFiles.read(url(in: directory)) else { return nil }
        let journal = try JSONDecoder().decode(Self.self, from: data)
        guard journal.schemaVersion == 1, journal.status != .planned,
              journal.completed == Array(journal.steps.prefix(journal.completed.count)),
              journal.pending == nil || journal.pending == journal.steps.dropFirst(journal.completed.count).first,
              journal.imports.allSatisfy({ GatewayAccountManagement.safeCredentialName($0.name) == $0.name }) else {
            throw CutoverError.unsafeJournal
        }
        return journal
    }

    static func url(in directory: URL) -> URL { directory.appendingPathComponent("journal.json") }
}

public actor CutoverOrchestrator {
    struct Actions: Sendable {
        let gatewaySettings: @Sendable () throws -> EmbeddedGatewaySettings
        let saveGatewaySettings: @Sendable (EmbeddedGatewaySettings) throws -> Void
        let startGateway: @Sendable (EmbeddedGatewaySettings) async throws -> Void
        let stopGateway: @Sendable () async throws -> Void
        let gatewayCredentials: @Sendable () async throws -> Set<String>
        let setEngine: @Sendable (CodexRoutingEngine) async throws -> Void
        let catalogHealthy: @Sendable (Int, CodexRoutingEngine) async -> Bool
        let proxyPort: @Sendable () async throws -> Int
        let localProxyPort: Int?
        let validateLocalProxy: @Sendable (URL?) throws -> Void
        let startLocalProxy: @Sendable (Int, URL?) async throws -> Void
        let stopLocalProxy: @Sendable () async throws -> Void
        let localProxyReady: @Sendable () async -> Bool
        let serviceController: any CutoverServiceControlling
        let portIsFree: @Sendable (Int) -> Bool
        let portIsListening: @Sendable (Int) -> Bool
    }

    let directory: URL
    private let configurationURL: URL
    private let importer: GatewayAccountImporter
    private let actions: Actions
    private let deadline: Duration

    init(supportDirectory: URL, configurationURL: URL? = nil, importer: GatewayAccountImporter,
         actions: Actions, healthDeadline: Duration = .seconds(20)) {
        directory = CutoverFiles.directory(in: supportDirectory)
        self.configurationURL = configurationURL ?? supportDirectory.appendingPathComponent("cutover.local.json")
        self.importer = importer
        self.actions = actions
        self.deadline = healthDeadline
    }

    public func run(_ operation: CutoverOperation) async -> CutoverPlan {
        do {
            if operation == .plan {
                if let journal = try read(), journal.status != .rolledBack { return report(journal, for: .plan) }
                let input = try await prepare()
                return .init(schemaVersion: 1, operation: .plan, status: .planned, steps: input.steps,
                             completedSteps: [], accounts: input.accounts, failureStep: nil, failureCode: nil)
            }
            let lock = try CutoverLock(directory: directory, exclusive: true)
            defer { withExtendedLifetime(lock) {} }
            let existing = try read()
            if operation == .rollback {
                guard var journal = existing else { throw CutoverError.invalidState }
                if journal.status != .rolledBack { await rollback(&journal) }
                return report(journal, for: operation)
            }
            var journal: CutoverJournal
            switch existing?.status {
            case .applied:
                return report(existing!, for: operation)
            case .applying:
                journal = existing!
                guard try CutoverConfiguration.load(configurationURL) == journal.configuration else {
                    throw CutoverError.configChanged
                }
            case .rollingBack, .rollbackFailed:
                throw CutoverError.invalidState
            default:
                journal = try await prepare()
                guard journal.accounts.conflict == 0, journal.accounts.alreadyPresent == 0,
                      !journal.imports.isEmpty else { throw CutoverError.accountConflict }
                try save(journal)
            }
            for step in journal.steps.dropFirst(journal.completed.count) {
                do {
                    journal.pending = step
                    try save(journal)
                    try await apply(step, journal: &journal)
                    journal.completed.append(step)
                    journal.pending = nil
                    if step == .finalize { journal.status = .applied }
                    try save(journal)
                } catch {
                    journal.failureStep = step
                    journal.failureCode = (error as? CutoverError ?? .unavailable).rawValue
                    await rollback(&journal)
                    break
                }
            }
            return report(journal, for: operation)
        } catch {
            return .init(schemaVersion: 1, operation: operation, status: .planned, steps: [], completedSteps: [],
                         accounts: .init(), failureStep: nil, failureCode: (error as? CutoverError ?? .unavailable).rawValue)
        }
    }

    /// A completed cutover is the durable owner of the optional bundled proxy after app restart.
    public func restoreAppliedLocalProxy() async throws {
        guard try read()?.status == .applied else { return }
        let lock = try CutoverLock(directory: directory, exclusive: true)
        defer { withExtendedLifetime(lock) {} }
        guard let journal = try read(), journal.status == .applied, let port = journal.localProxyPort else { return }
        guard actions.localProxyPort == port else { throw CutoverError.localProxyUnhealthy }
        try await startLocalProxy(port, journal: journal)
    }

    public func shutdownLocalProxy() async { try? await actions.stopLocalProxy() }

    public nonisolated func allowsGatewayStartup() -> Bool {
        do {
            guard let journal = try CutoverJournal.read(in: directory) else { return true }
            return journal.status == .applied || journal.status == .rolledBack
        } catch { return false }
    }

    private func read() throws -> CutoverJournal? { try CutoverJournal.read(in: directory) }

    private func save(_ journal: CutoverJournal) throws {
        do { try CutoverFiles.write(journal, to: CutoverJournal.url(in: directory)) }
        catch { throw CutoverError.journalWrite }
    }

    private func report(_ journal: CutoverJournal, for operation: CutoverOperation) -> CutoverPlan {
        .init(schemaVersion: 1, operation: operation, status: journal.status, steps: journal.steps,
              completedSteps: journal.completed, accounts: journal.accounts, failureStep: journal.failureStep,
              failureCode: journal.failureCode)
    }

    private func sourcePlans(_ config: CutoverConfiguration) throws -> [GatewayAccountImporter.Plan] {
        var sources: [GatewayAccountImporter.Source] = [.codexswap]
        if let path = config.externalGatewayAuthDir { sources.append(.external(URL(fileURLWithPath: path, isDirectory: true))) }
        return try sources.map(importer.plan)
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

    private func apply(_ step: CutoverStep, journal: inout CutoverJournal) async throws {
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
                try await stopServices(externalServices(journal), journal: journal)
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
            try await actions.setEngine(.gateway)
            try await verifyCatalog(journal.proxyPort, engine: .gateway)
            _ = try await actions.gatewayCredentials()
        case .localProxy:
            guard let port = journal.localProxyPort else { throw CutoverError.invalidConfig }
            try await actions.startGateway(gateway)
            try await stopServices(localServices(journal), journal: journal, verifyPort: false)
            try await startLocalProxy(port, journal: journal)
        case .finalize:
            try await actions.startGateway(gateway)
            try await verifyCatalog(journal.proxyPort, engine: .gateway)
        }
    }

    private func rollback(_ journal: inout CutoverJournal) async {
        journal.status = .rollingBack
        do {
            try save(journal)
            while let step = journal.pending ?? journal.completed.last {
                try await undo(step, journal: journal)
                if journal.pending == nil { journal.completed.removeLast() }
                journal.pending = nil
                try save(journal)
            }
            try actions.saveGatewaySettings(journal.originalGateway)
            if journal.originalGateway.embeddedGatewayEnabled { try await actions.startGateway(journal.originalGateway) }
            journal.status = .rolledBack
            try save(journal)
        } catch {
            journal.status = .rollbackFailed
            journal.failureCode = (error as? CutoverError ?? .unavailable).rawValue
            try? save(journal)
        }
    }

    private func undo(_ step: CutoverStep, journal: CutoverJournal) async throws {
        switch step {
        case .localProxy:
            try await actions.stopLocalProxy()
            try await restoreServices(localServices(journal), journal: journal)
        case .engine:
            try actions.saveGatewaySettings(journal.originalGateway)
            try await actions.setEngine(.legacy)
            try await verifyCatalog(journal.proxyPort, engine: .legacy)
        case .gatewayAccounts:
            try await actions.stopGateway()
            if journal.importWriteStarted {
                let archive = directory.appendingPathComponent("retired-\(journal.id.uuidString)", isDirectory: true)
                try importer.retireCutoverImports(journal.imports, mayHaveRefreshed: journal.credentialsPublished, archive: archive)
            }
            try await restoreServices(externalServices(journal), journal: journal)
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

    private func stopServices(_ services: [CutoverConfiguration.Service], journal: CutoverJournal,
                              verifyPort: Bool = true) async throws {
        for service in services {
            if try await actions.serviceController.isLoaded(service.label) {
                guard journal.loadedServices.contains(service.label) else { throw CutoverError.serviceUnavailable }
                try await actions.serviceController.bootout(service.label)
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

    private func restoreServices(_ services: [CutoverConfiguration.Service], journal: CutoverJournal) async throws {
        for service in services.reversed() where journal.loadedServices.contains(service.label) {
            if try await !actions.serviceController.isLoaded(service.label) {
                try service.validatePlist()
                if let port = servicePort(service, localPort: journal.localProxyPort) {
                    try await wait(.portUnavailable) { self.actions.portIsFree(port) }
                }
                try await actions.serviceController.bootstrap(service.plistPath)
            }
            guard try await actions.serviceController.isLoaded(service.label) else { throw CutoverError.serviceUnavailable }
            if let port = servicePort(service, localPort: journal.localProxyPort) {
                try await wait(.portUnavailable) { self.actions.portIsListening(port) }
            }
        }
    }

    private func startLocalProxy(_ port: Int, journal: CutoverJournal) async throws {
        try await verifyStopped(localServices(journal), journal: journal, verifyPort: false)
        if await actions.localProxyReady(), actions.portIsListening(port) { return }
        try await wait(.portUnavailable) { self.actions.portIsFree(port) }
        let state = journal.configuration.localProxyStateDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
        try await actions.startLocalProxy(port, state)
        try await wait(.localProxyUnhealthy) {
            guard await self.actions.localProxyReady() else { return false }
            return self.actions.portIsListening(port)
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
