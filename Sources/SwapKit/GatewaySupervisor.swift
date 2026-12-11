import Darwin
import Foundation

public struct GatewayRuntime: Equatable, Sendable {
    public enum Phase: String, Sendable {
        case stopped, starting, running, crashed
    }

    public let phase: Phase
    public let connection: GatewaySnapshot
    public let lastError: String?

    public init(_ phase: Phase = .stopped, connection: GatewaySnapshot = .init(status: .notConfigured),
                lastError: String? = nil) {
        self.phase = phase
        self.connection = connection
        self.lastError = lastError
    }
}

public struct GatewayModelDescriptor: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let ownedBy: String?

    public init(id: String, ownedBy: String? = nil) {
        self.id = id
        self.ownedBy = ownedBy
    }
}

public struct GatewayClientAccess: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let baseURL: String
    public let openAIBaseURL: String
    public let anthropicBaseURL: String
    public let geminiBaseURL: String
    public let apiKey: String

    public init(baseURL: String, openAIBaseURL: String, anthropicBaseURL: String, geminiBaseURL: String, apiKey: String) {
        self.baseURL = baseURL
        self.openAIBaseURL = openAIBaseURL
        self.anthropicBaseURL = anthropicBaseURL
        self.geminiBaseURL = geminiBaseURL
        self.apiKey = apiKey
    }

    public var description: String {
        "GatewayClientAccess(baseURL: \(baseURL), openAIBaseURL: \(openAIBaseURL), anthropicBaseURL: \(anthropicBaseURL), geminiBaseURL: \(geminiBaseURL), apiKey: [redacted])"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: [
            "baseURL": baseURL,
            "openAIBaseURL": openAIBaseURL,
            "anthropicBaseURL": anthropicBaseURL,
            "geminiBaseURL": geminiBaseURL,
            "apiKey": "[redacted]",
        ])
    }
}

struct GatewayInstance: Codable {
    let secret: String
    let port: Int

    static func file(in directory: URL) -> URL {
        directory.appendingPathComponent("instance.json")
    }
}

public actor GatewaySupervisor {
    typealias Hash = @Sendable (String, URL, URL) async throws -> String
    typealias Probe = @Sendable (CLIProxyAPIClient) async -> GatewaySnapshot
    static let instanceSecretEnvironmentVariable = "CODEXSWAP_GATEWAY_INSTANCE_SECRET"
    static let managementKeyEnvironmentVariable = "CODEXSWAP_GATEWAY_MANAGEMENT_KEY"

    public static var defaultDataDirectory: URL {
        AppPaths.supportDir().appendingPathComponent("Gateway", isDirectory: true)
    }

    public nonisolated let dataDirectory: URL
    public nonisolated let updates: AsyncStream<GatewayRuntime>
    public private(set) var runtime = GatewayRuntime()
    var processIdentifier: Int32? { process?.processIdentifier }

    private let continuation: AsyncStream<GatewayRuntime>.Continuation
    private let binary: URL
    private let keys: any EmbeddedGatewayKeyStore
    private let hash: Hash
    private let probe: Probe
    private let initialBackoff: Duration
    private let probeDelayOverride: Duration?
    private let unhealthyProbeThreshold: Int
    private let backoffResetWindow: Duration
    private let diagnosticsLog: DiagnosticsLog
    private var lifecycle: Task<Void, Never>?
    private var process: Process?
    private var managedInstance: (GatewayInstance, CLIProxyAPIClient)?
    private var configuredSettings: EmbeddedGatewaySettings?
    private var probeGeneration: UInt64 = 0
    private var publishedProbeGeneration: UInt64 = 0
    private var manualUnreachableNeedsConfirmation = false

    static let unhealthyConfirmationDelay: Duration = .seconds(2)

    private enum MonitorExit {
        case cancelled
        case crashed(message: String, code: DiagnosticCode, lastHealthyAt: ContinuousClock.Instant)
        case unhealthy(message: String, consecutiveFailures: Int, lastHealthyAt: ContinuousClock.Instant)
    }

    public init(dataDirectory: URL = GatewaySupervisor.defaultDataDirectory, binary: URL? = nil) {
        self.init(dataDirectory: dataDirectory, binary: binary ?? Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/codexswap-gateway"), keys: GatewayKeychain())
    }

    init(dataDirectory: URL, binary: URL, keys: any EmbeddedGatewayKeyStore,
         hash: @escaping Hash = GatewaySupervisor.hashKey,
         probe: @escaping Probe = { await $0.snapshot(includePlugins: true) },
         initialBackoff: Duration = .seconds(1),
         probeDelayOverride: Duration? = nil,
         unhealthyProbeThreshold: Int = 3,
         backoffResetWindow: Duration = .seconds(30),
         diagnosticsLog: DiagnosticsLog = .shared) {
        self.dataDirectory = dataDirectory
        self.binary = binary
        self.keys = keys
        self.hash = hash
        self.probe = probe
        self.initialBackoff = initialBackoff
        self.probeDelayOverride = probeDelayOverride
        self.unhealthyProbeThreshold = max(1, unhealthyProbeThreshold)
        self.backoffResetWindow = backoffResetWindow
        self.diagnosticsLog = diagnosticsLog
        (updates, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    public func configure(_ settings: EmbeddedGatewaySettings, proxyPort: Int? = nil) {
        guard !Task.isCancelled else { return }
        configuredSettings = settings
        _ = transition(settings.embeddedGatewayEnabled ? settings : nil, proxyPort: proxyPort)
    }

    public func stop() async {
        await transition(nil).value
    }

    /// The managed inference credential for configuring local harness clients.
    public func embeddedClientAPIKey() throws -> String {
        if let existing = try keys.readEmbeddedClient() { return existing }
        return try keys.saveEmbeddedClient(GatewaySecret.generate())
    }

    /// Returns loopback inference base URLs and the managed client key for local client setup.
    public func clientAccess() throws -> GatewayClientAccess {
        let port = managedInstance?.0.port ?? configuredSettings?.port ?? EmbeddedGatewaySettings.defaultPort
        guard EmbeddedGatewaySettings.portRange.contains(port) else {
            throw GatewayError.invalidEndpoint
        }
        let apiKey = try embeddedClientAPIKey()
        let baseURL = "http://127.0.0.1:\(port)"
        return GatewayClientAccess(
            baseURL: baseURL,
            openAIBaseURL: "\(baseURL)/v1",
            anthropicBaseURL: baseURL,
            geminiBaseURL: "\(baseURL)/v1beta",
            apiKey: apiKey
        )
    }

    /// Lists live inference models served by the running embedded gateway via `/v1/models`.
    public func listModels() async throws -> [GatewayModelDescriptor] {
        try Task.checkCancellation()
        guard let (instance, _) = managedInstance, process?.isRunning == true else {
            throw GatewayError.unavailable
        }
        let clientKey = try embeddedClientAPIKey()
        return try await Self.fetchModels(port: instance.port, clientKey: clientKey)
    }

    func proxyTarget(port: Int) throws -> GatewayProxyTarget {
        guard let (instance, _) = managedInstance, instance.port == port,
              process?.isRunning == true,
              runtime.phase == .running,
              runtime.connection.status == .reachable else { throw GatewayError.unavailable }
        return GatewayProxyTarget(port: port, clientAPIKey: try embeddedClientAPIKey())
    }

    private func transition(_ settings: EmbeddedGatewaySettings?, proxyPort: Int? = nil) -> Task<Void, Never> {
        managedInstance = nil
        invalidateProbeGeneration()
        let previous = lifecycle
        previous?.cancel()
        let next = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            if let settings {
                await supervise(settings, proxyPort: proxyPort)
            } else {
                publish(GatewayRuntime())
            }
        }
        lifecycle = next
        return next
    }

    public func accountManagement() throws -> GatewayAccountManagement {
        guard let (_, client) = managedInstance, process?.isRunning == true else {
            throw GatewayError.unavailable
        }
        return try client.accountManagement()
    }

    public func refreshModelDefinitions() async throws {
        try Task.checkCancellation()
        try await accountManagement().refreshModelDefinitions()
    }

    func managementSession() async throws -> (GatewaySnapshot, GatewayAccountManagement) {
        guard let (instance, client) = managedInstance, process?.isRunning == true else { throw GatewayError.unavailable }
        let snapshot = await probe(client)
        try Task.checkCancellation()
        guard managedInstance?.0.secret == instance.secret, process?.isRunning == true,
              snapshot.status == .reachable else { throw GatewayError.unavailable }
        return (snapshot, try client.accountManagement())
    }

    public func refreshAccounts() async {
        _ = await performAccountRefresh()
    }

    /// Runs an awaited live gateway probe against the active managed instance and returns
    /// `true` only when the probe completes uncancelled with `.reachable` status.
    public func refreshAccountsAuthoritatively() async -> Bool {
        await performAccountRefresh()
    }

    private func performAccountRefresh() async -> Bool {
        guard let (instance, client) = managedInstance, process?.isRunning == true else { return false }
        let probeGen = nextProbeGeneration()
        let snapshot = await probe(client)
        guard !Task.isCancelled, managedInstance?.0.secret == instance.secret,
              process?.isRunning == true else { return false }
        let wasUnreachable = runtime.connection.status == .unreachable
        if publishProbeSnapshot(snapshot, generation: probeGen),
           snapshot.status == .unreachable, !wasUnreachable {
            manualUnreachableNeedsConfirmation = true
        }
        return snapshot.status == .reachable
    }

    private func nextProbeGeneration() -> UInt64 {
        probeGeneration += 1
        return probeGeneration
    }

    private func invalidateProbeGeneration() {
        probeGeneration += 1
        publishedProbeGeneration = probeGeneration
        manualUnreachableNeedsConfirmation = false
    }

    @discardableResult
    private func publishProbeSnapshot(_ snapshot: GatewaySnapshot, generation probeGen: UInt64) -> Bool {
        guard probeGen >= publishedProbeGeneration else { return false }
        publishedProbeGeneration = probeGen
        if snapshot.status != .unreachable {
            manualUnreachableNeedsConfirmation = false
        }
        publish(GatewayRuntime(.running, connection: snapshot, lastError: connectionError(snapshot)))
        return true
    }

    private func connectionError(_ snapshot: GatewaySnapshot) -> String? {
        snapshot.status == .reachable ? nil : snapshot.status.message
    }

    public func writeModelCatalog(_ data: Data, knownDispatcherSlugs: Set<String> = []) throws {
        try Task.checkCancellation()
        guard data.count <= CodexModelCatalogService.maximumOutputBytes,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["models"] is [Any] else { throw GatewayError.invalidResponse }
        let sanitized = DispatcherUpstream.strippingClonedDispatcherEntries(
            from: data,
            knownDispatcherSlugs: knownDispatcherSlugs
        ) ?? data
        try Self.createPrivateDirectory(dataDirectory)
        try Self.writePrivate(sanitized, to: catalogFile)
    }

    @discardableResult
    func sanitizeExistingModelCatalogIfNeeded(knownDispatcherSlugs: Set<String> = []) throws -> Bool {
        let dirFD = open(dataDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { return false }
        defer { _ = close(dirFD) }

        let fileFD = openat(dirFD, "models.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fileFD >= 0 else { return false }
        defer { _ = close(fileFD) }

        var st = stat()
        guard fstat(fileFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0,
              st.st_size <= off_t(CodexModelCatalogService.maximumOutputBytes) else {
            return false
        }

        let handle = FileHandle(fileDescriptor: fileFD, closeOnDealloc: false)
        guard let original = try? handle.read(upToCount: CodexModelCatalogService.maximumOutputBytes + 1),
              !original.isEmpty,
              original.count <= CodexModelCatalogService.maximumOutputBytes,
              let sanitized = DispatcherUpstream.strippingClonedDispatcherEntries(
                  from: original,
                  knownDispatcherSlugs: knownDispatcherSlugs
              ),
              sanitized != original else {
            return false
        }
        try Self.writePrivate(sanitized, to: catalogFile)
        return true
    }

    private var configFile: URL { dataDirectory.appendingPathComponent("config.yaml") }
    private var catalogFile: URL { dataDirectory.appendingPathComponent("models.json") }

    private func publish(_ value: GatewayRuntime) {
        guard runtime != value else { return }
        runtime = value
        continuation.yield(value)
    }

    private func reportLaunchBlock(_ settings: EmbeddedGatewaySettings, proxyPort: Int?) -> Bool {
        let supportDirectory = dataDirectory.deletingLastPathComponent()
        let status = LocalProxyLifecycle.legacyJournalStatus(in: supportDirectory)
        if !status.allowsGatewayStartup {
            let error: LocalProxyLifecycleError = status == .unreadable ? .journalUnavailable : .journalRequiresRecovery
            diagnosticsLog.record(component: .proxy, operation: .configuration, outcome: .failed,
                                  level: .error, code: status == .unreadable ? .io : .unavailable)
            publish(GatewayRuntime(.stopped, lastError: error.localizedDescription))
            return true
        }
        let frontDoorPort = proxyPort ?? GatewaySettingsStore.configuredProxyPort(in: supportDirectory)
        if settings.conflictsWithProxyPort(frontDoorPort) {
            diagnosticsLog.record(component: .proxy, operation: .configuration, outcome: .failed,
                                  level: .error, code: .invalidInput)
            publish(GatewayRuntime(.crashed, lastError: "The gateway port must differ from the CodexSwap front-door proxy port."))
            return true
        }
        return false
    }

    private func supervise(_ settings: EmbeddedGatewaySettings, proxyPort: Int?) async {
        guard !reportLaunchBlock(settings, proxyPort: proxyPort) else { return }
        guard FileManager.default.isExecutableFile(atPath: binary.path) else {
            diagnosticsLog.record(component: .proxy, operation: .configuration, outcome: .failed,
                                  level: .error, code: .notFound)
            publish(GatewayRuntime(.crashed, lastError: "The bundled gateway executable is missing or unavailable."))
            return
        }
        guard EmbeddedGatewaySettings.portRange.contains(settings.port) else {
            diagnosticsLog.record(component: .proxy, operation: .configuration, outcome: .failed,
                                  level: .error, code: .invalidInput)
            publish(GatewayRuntime(.crashed, lastError: "The gateway port is invalid."))
            return
        }
        publish(GatewayRuntime(.starting))
        let key: String
        let hashed: String
        let clientKey: String
        do {
            try Self.createPrivateDirectory(dataDirectory)
            let auth = dataDirectory.appendingPathComponent("auth", isDirectory: true)
            try Self.createPrivateDirectory(auth)
            if let existing = try keys.readEmbedded() {
                key = existing
            } else {
                key = try GatewaySecret.generate()
                try keys.saveEmbedded(key)
            }
            clientKey = try embeddedClientAPIKey()
            hashed = try await hash(key, binary, dataDirectory)
            try Task.checkCancellation()
            let yaml = try Self.yaml(
                port: settings.port,
                auth: auth,
                hashedKey: hashed,
                clientKey: clientKey,
                routing: settings.routing,
                network: settings.network,
                providers: settings.providers,
                modelRules: settings.modelRules
            )
            try Self.writePrivate(Data(yaml.utf8), to: configFile)
        } catch is CancellationError {
            return
        } catch GatewayError.keychainUnavailable {
            diagnosticsLog.record(component: .proxy, operation: .configuration, outcome: .failed,
                                  level: .error, code: .unauthorized)
            publish(GatewayRuntime(.crashed, lastError: GatewayError.keychainUnavailable.localizedDescription))
            return
        } catch {
            diagnosticsLog.record(component: .proxy, operation: .configuration, outcome: .failed,
                                  level: .error, code: Self.diagnosticCode(for: error))
            publish(GatewayRuntime(.crashed, lastError: "The gateway configuration could not be prepared."))
            return
        }

        var delay = initialBackoff
        var lastError: String?
        while !Task.isCancelled {
            // Fetch the cached catalog before checking the journal so no suspension can intervene before launch.
            let knownSlugs = await DispatcherCatalogCache.shared.cachedKnownDispatcherSlugs()
            guard !Task.isCancelled, !reportLaunchBlock(settings, proxyPort: proxyPort) else { return }
            invalidateProbeGeneration()
            publish(GatewayRuntime(.starting, lastError: lastError))
            let started = ContinuousClock.now
            let attemptID = UUID()
            var healthyEnd = started
            diagnosticsLog.record(component: .proxy, operation: .lifecycle, outcome: .started,
                                  level: .info, correlationID: attemptID)
            do {
                let instance = GatewayInstance(secret: try GatewaySecret.generate(), port: settings.port)
                let client = try CLIProxyAPIClient(
                    configuration: settings.connection, managementKey: key, embeddedInstanceSecret: instance.secret
                )
                _ = try? sanitizeExistingModelCatalogIfNeeded(knownDispatcherSlugs: knownSlugs)
                let child = try launch(instance, managementKey: key, secrets: [key, hashed, clientKey, instance.secret])
                process = child
                let exit = await monitor(child, settings: settings, client: client, instance: instance,
                                         started: started, attemptID: attemptID)
                managedInstance = nil
                invalidateProbeGeneration()
                await Self.terminate(child)
                process = nil
                try? FileManager.default.removeItem(at: GatewayInstance.file(in: dataDirectory))
                let durationMs = Self.durationMilliseconds(since: started)
                switch exit {
                case .cancelled:
                    return
                case .crashed(let message, let code, let lastHealthyAt):
                    lastError = message
                    healthyEnd = lastHealthyAt
                    diagnosticsLog.record(component: .proxy, operation: .lifecycle, outcome: .failed,
                                          level: .error, code: code, correlationID: attemptID,
                                          durationMilliseconds: durationMs)
                case .unhealthy(let message, let failures, let lastHealthyAt):
                    lastError = message
                    healthyEnd = lastHealthyAt
                    diagnosticsLog.record(component: .proxy, operation: .lifecycle, outcome: .retrying,
                                          level: .warning, code: .unavailable, correlationID: attemptID,
                                          durationMilliseconds: durationMs, count: failures)
                }
            } catch {
                managedInstance = nil
                invalidateProbeGeneration()
                process = nil
                lastError = "The bundled gateway could not be started."
                healthyEnd = started
                diagnosticsLog.record(component: .proxy, operation: .lifecycle, outcome: .failed,
                                      level: .error, code: Self.diagnosticCode(for: error),
                                      correlationID: attemptID,
                                      durationMilliseconds: Self.durationMilliseconds(since: started))
            }
            guard !Task.isCancelled else { return }
            publish(GatewayRuntime(.crashed, lastError: lastError))
            if started.duration(to: healthyEnd) >= backoffResetWindow { delay = initialBackoff }
            do { try await Task.sleep(for: delay) } catch { return }
            delay = min(delay * 2, .seconds(30))
        }
    }

    private func launch(_ instance: GatewayInstance, managementKey: String, secrets: [String]) throws -> Process {
        let child = Process()
        child.executableURL = binary
        child.arguments = ["-config", configFile.path, "-models-catalog", catalogFile.path]
        child.currentDirectoryURL = dataDirectory
        var environment = Self.environment(in: dataDirectory)
        environment[Self.instanceSecretEnvironmentVariable] = instance.secret
        environment[Self.managementKeyEnvironmentVariable] = managementKey
        child.environment = environment
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        let pipe = Pipe()
        let log = try GatewayProcessLog(url: dataDirectory.appendingPathComponent("stderr.log"), secrets: secrets)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let bytes = handle.availableData
            if bytes.isEmpty {
                handle.readabilityHandler = nil
                log.finish()
            } else {
                log.consume(bytes)
            }
        }
        child.standardError = pipe
        do {
            try child.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            throw error
        }
        return child
    }

    static func nextProbeDelay(
        identified: Bool,
        status: GatewayStatus,
        tick: Duration,
        probeDelayOverride: Duration?,
        schedule: inout GatewayPollSchedule
    ) -> Duration {
        guard identified else { return tick }
        if status == .unreachable {
            return probeDelayOverride ?? unhealthyConfirmationDelay
        }
        return probeDelayOverride ?? schedule.nextDelay(after: status)
    }

    private func monitor(_ child: Process, settings: EmbeddedGatewaySettings, client: CLIProxyAPIClient,
                         instance: GatewayInstance, started: ContinuousClock.Instant,
                         attemptID: UUID) async -> MonitorExit {
        let deadline = ContinuousClock.now + .seconds(12)
        var identified = false
        var consecutiveUnreachable = 0
        var lastHealthyAt = started
        var nextProbe = ContinuousClock.now
        var schedule = GatewayPollSchedule(interval: settings.connection.pollingInterval)
        let tick: Duration = probeDelayOverride.map {
            max(Duration.milliseconds(1), min($0, Duration.milliseconds(150)))
        } ?? .milliseconds(150)
        while child.isRunning && !Task.isCancelled {
            if identified && manualUnreachableNeedsConfirmation {
                // Manual probes may close routing before the healthy poll deadline.
                // Coalesce that transition into one immediate monitor confirmation.
                manualUnreachableNeedsConfirmation = false
                nextProbe = .now
            }
            if .now >= nextProbe {
                let probeGen = nextProbeGeneration()
                let snapshot = await probe(client)
                guard child.isRunning, !Task.isCancelled else { break }
                let statusForDelay: GatewayStatus
                if !identified {
                    if snapshot.status == .reachable {
                        consecutiveUnreachable = 0
                        do {
                            try Self.writePrivate(try JSONEncoder().encode(instance), to: GatewayInstance.file(in: dataDirectory))
                        } catch {
                            return .crashed(message: "The gateway status could not be saved.", code: .io,
                                            lastHealthyAt: lastHealthyAt)
                        }
                        identified = true
                        managedInstance = (instance, client)
                        diagnosticsLog.record(component: .proxy, operation: .lifecycle, outcome: .succeeded,
                                              level: .info, correlationID: attemptID,
                                              durationMilliseconds: Self.durationMilliseconds(since: started))
                        lastHealthyAt = .now
                        publishProbeSnapshot(snapshot, generation: probeGen)
                    }
                    statusForDelay = snapshot.status
                } else if probeGen >= publishedProbeGeneration {
                    if snapshot.status == .reachable {
                        consecutiveUnreachable = 0
                        lastHealthyAt = .now
                    } else if snapshot.status == .unreachable {
                        consecutiveUnreachable += 1
                    } else {
                        consecutiveUnreachable = 0
                    }
                    publishProbeSnapshot(snapshot, generation: probeGen)
                    statusForDelay = snapshot.status
                } else {
                    statusForDelay = runtime.connection.status
                }
                if identified && consecutiveUnreachable >= unhealthyProbeThreshold {
                    return .unhealthy(
                        message: "The gateway became unreachable after \(consecutiveUnreachable) consecutive health checks.",
                        consecutiveFailures: consecutiveUnreachable,
                        lastHealthyAt: lastHealthyAt
                    )
                }
                let delay = Self.nextProbeDelay(
                    identified: identified,
                    status: statusForDelay,
                    tick: tick,
                    probeDelayOverride: probeDelayOverride,
                    schedule: &schedule
                )
                nextProbe = .now + delay
            }
            if !identified && .now >= deadline {
                return .crashed(message: "The gateway did not pass its startup health check.", code: .timeout,
                                lastHealthyAt: lastHealthyAt)
            }
            do { try await Task.sleep(for: tick) } catch { return .cancelled }
        }
        if Task.isCancelled { return .cancelled }
        return .crashed(message: "The gateway exited (status \(child.terminationStatus)).", code: .unavailable,
                        lastHealthyAt: lastHealthyAt)
    }

    private static func durationMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now)
        let millis = elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000
        return Int(min(max(0, millis), 86_400_000))
    }

    private static func diagnosticCode(for error: Error) -> DiagnosticCode {
        if let error = error as? GatewayError {
            switch error {
            case .keychainUnavailable, .managementKeyRejected, .managementAccessDenied:
                return .unauthorized
            case .invalidEndpoint, .invalidManagementKey, .invalidResponse:
                return .invalidInput
            case .settingsUnavailable:
                return .io
            case .unavailable, .unsupported:
                return .unavailable
            case .accountNotFound:
                return .notFound
            case .accountConflict, .oauthCallbackUnavailable:
                return .busy
            case .oauthTimedOut:
                return .timeout
            case .oauthFailed:
                return .unknown
            }
        }
        return DiagnosticCode.classify(error)
    }

    private static func terminate(_ child: Process) async {
        guard child.isRunning else { return }
        let pid = child.processIdentifier
        child.terminate()
        // A cancelled supervisor still has to reap its child before a replacement can bind.
        // Poll `isRunning` asynchronously rather than blocking a cooperative thread in `waitUntilExit()`.
        await Task.detached {
            let gracefulDeadline = ContinuousClock.now + .seconds(1)
            while child.isRunning && .now < gracefulDeadline { try? await Task.sleep(for: .milliseconds(10)) }
            if child.isRunning, pid > 0 { _ = kill(pid, SIGKILL) }
            let killDeadline = ContinuousClock.now + .seconds(2)
            while child.isRunning && .now < killDeadline { try? await Task.sleep(for: .milliseconds(10)) }
        }.value
    }

    private static func environment(in directory: URL) -> [String: String] {
        ["HOME": directory.path, "TMPDIR": directory.path]
    }

    private static func hashKey(_ key: String, _ binary: URL, _ directory: URL) async throws -> String {
        let child = Process()
        let input = Pipe()
        let output = Pipe()
        child.executableURL = binary
        child.arguments = ["hash-management-key"]
        child.currentDirectoryURL = directory
        child.environment = environment(in: directory)
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
        do {
            try input.fileHandleForWriting.write(contentsOf: Data(key.utf8))
            try input.fileHandleForWriting.close()
            let deadline = ContinuousClock.now + .seconds(3)
            while child.isRunning && .now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            guard !child.isRunning, child.terminationStatus == 0,
                  let data = try output.fileHandleForReading.read(upToCount: 62),
                  let result = String(data: data, encoding: .utf8) else { throw GatewayError.invalidResponse }
            return result.trimmingCharacters(in: .newlines)
        } catch {
            try? input.fileHandleForWriting.close()
            await terminate(child)
            throw error
        }
    }

    private static func yamlString(_ value: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func yaml(
        port: Int,
        auth: URL,
        hashedKey: String,
        clientKey: String,
        routing: GatewayRoutingOptions = .init(),
        network: GatewayNetworkOptions = .init(),
        providers: GatewayProviderOptions = .init(),
        modelRules: GatewayModelRulesOptions = .init()
    ) throws -> String {
        guard hashedKey.range(of: #"^\$2[aby]\$[0-9]{2}\$[./a-zA-Z0-9]{53}$"#, options: .regularExpression) != nil else {
            throw GatewayError.invalidManagementKey
        }
        guard GatewaySecret.decodeHex(clientKey) != nil else { throw GatewayError.keychainUnavailable }
        let normalizedRouting = routing.normalized()
        let normalizedNetwork = network.normalized()
        let normalizedProviders = providers.normalized()
        let normalizedModelRules = modelRules.normalized()

        let authPath = try yamlString(auth.path)
        let proxyURLYAML = try yamlString(normalizedNetwork.proxyURL)

        var lines: [String] = [
            "config-version: 8",
            "server:",
            "  host: \"127.0.0.1\"",
            "  port: \(port)",
            "  commercial-mode: true",
            "  response-compression:",
            "    enabled: \(normalizedNetwork.responseCompressionEnabled)",
            "    min-bytes: \(normalizedNetwork.responseCompressionMinBytes)",
            "  kv-store:",
            "    disabled: \(normalizedNetwork.kvStoreDisabled)",
            "oauth:",
            "  auth-dir: \(authPath)",
        ]

        if !normalizedModelRules.aliases.isEmpty {
            let groupedAliases = Dictionary(grouping: normalizedModelRules.aliases, by: \.channel)
            lines.append("  model-alias:")
            for channel in GatewayOAuthChannel.allCases {
                guard let channelAliases = groupedAliases[channel], !channelAliases.isEmpty else { continue }
                lines.append("    \(channel.rawValue):")
                for rule in channelAliases {
                    lines.append("      - name: \(try yamlString(rule.name))")
                    lines.append("        alias: \(try yamlString(rule.alias))")
                    if let displayName = rule.displayName {
                        lines.append("        display-name: \(try yamlString(displayName))")
                    }
                    if rule.fork {
                        lines.append("        fork: true")
                    }
                    if rule.forceMapping {
                        lines.append("        force-mapping: true")
                    }
                }
            }
        }

        if !normalizedModelRules.excludedModels.isEmpty {
            let groupedExclusions = Dictionary(grouping: normalizedModelRules.excludedModels, by: \.channel)
            lines.append("  excluded-models:")
            for channel in GatewayOAuthChannel.allCases {
                guard let channelExclusions = groupedExclusions[channel], !channelExclusions.isEmpty else { continue }
                lines.append("    \(channel.rawValue):")
                for rule in channelExclusions {
                    lines.append("      - \(try yamlString(rule.pattern))")
                }
            }
        }

        lines.append(contentsOf: [
            "  providers:",
            "    aistudio:",
            "      ws-auth: true",
            "    claude:",
            "      oauth-include-create-api-key: \(normalizedProviders.claudeOAuthIncludeCreateAPIKey)",
            "    antigravity:",
            "      antigravity-credits: \(normalizedProviders.antigravityCredits)",
            "      aicode-endpoint-mode: \"\(normalizedProviders.antigravityEndpointMode.rawValue)\"",
            "      connection-pool:",
            "        enabled: \(normalizedProviders.antigravityConnectionPoolEnabled)",
            "      skip-refresh-on-tos-violation: \(normalizedProviders.antigravitySkipRefreshOnTOSViolation)",
            "      tos-pause-window: \"\(normalizedProviders.antigravityTOSPauseWindow.rawValue)\"",
            "      signature-cache-enabled: \(normalizedProviders.antigravitySignatureCacheEnabled)",
            "    devin:",
            "      model-level-cooling: \(normalizedProviders.devinModelLevelCooling)",
            "access:",
            "  api-keys:",
            "    - \"\(clientKey)\"",
            "routing:",
            "  strategy: \"\(normalizedRouting.strategy.rawValue)\"",
            "  session-affinity: \(normalizedRouting.sessionAffinity)",
            "  session-affinity-ttl: \"\(normalizedRouting.sessionAffinityTTL.rawValue)\"",
            "  session-affinity-subagents: \(normalizedRouting.sessionAffinitySubagents)",
            "  session-affinity-rebind-on: \"\(normalizedRouting.sessionAffinityRebindOn.rawValue)\"",
        ])

        if !normalizedRouting.sessionAffinityRebindOnModels.isEmpty {
            lines.append("  session-affinity-rebind-on-models:")
            for model in normalizedRouting.sessionAffinityRebindOnModels {
                lines.append("    - \(try yamlString(model))")
            }
        }

        lines.append(contentsOf: [
            "  force-model-prefix: \(normalizedRouting.forceModelPrefix)",
            "  retry:",
            "    request-retry: \(normalizedRouting.requestRetry)",
            "    max-retry-credentials: \(normalizedRouting.maxRetryCredentials)",
            "    max-retry-interval: \(normalizedRouting.maxRetryInterval)",
            "  cooldown:",
            "    disable-cooling: \(normalizedRouting.disableCooling)",
            "    save-cooldown-status: \(normalizedRouting.saveCooldownStatus)",
            "    transient-error-cooldown-seconds: \(normalizedRouting.transientErrorCooldownSeconds)",
            "requests:",
            "  proxy-url: \(proxyURLYAML)",
            "  tls-handshake-timeout-seconds: \(normalizedNetwork.tlsHandshakeTimeoutSeconds)",
            "  passthrough-headers: \(normalizedNetwork.passthroughHeaders)",
            "  nonstream-keepalive-interval: \(normalizedNetwork.nonstreamKeepaliveInterval)",
            "  streaming:",
            "    keepalive-seconds: \(normalizedNetwork.streamKeepaliveSeconds)",
            "    bootstrap-retries: \(normalizedNetwork.streamBootstrapRetries)",
            "    send-keepalive-before-ft: \(normalizedNetwork.sendKeepaliveBeforeFirstToken)",
            "client:",
            "  codex:",
            "    enable-apply-patch: \(normalizedProviders.codexEnableApplyPatch)",
            "    optimize-multi-agent-v2: \(normalizedProviders.codexOptimizeMultiAgentV2)",
            "    web-search-result-cache:",
            "      enabled: \(normalizedProviders.codexWebSearchCacheEnabled)",
            "      ttl: \"\(normalizedProviders.codexWebSearchCacheTTL.rawValue)\"",
            "      limit: \(normalizedProviders.codexWebSearchCacheLimit)",
            "  claude:",
            "    show-codex-commentary: \(normalizedProviders.claudeShowCodexCommentary)",
            "upstream:",
            "  codex:",
            "    response-steering: \(normalizedProviders.codexResponseSteering)",
            "    upstream-request-compression: \(normalizedProviders.codexUpstreamRequestCompression)",
            "    upstream-request-compression-min-bytes: \(normalizedProviders.codexUpstreamRequestCompressionMinBytes)",
            "    websocket-compression: \(normalizedProviders.codexWebsocketCompression)",
            "    disable-codex-cloaking: \(normalizedProviders.codexDisableCloaking)",
            "    stream-bootstrap-buffering: \(normalizedProviders.codexStreamBootstrapBuffering)",
            "    stream-bootstrap-timeout: \"\(normalizedProviders.codexStreamBootstrapTimeout.rawValue)\"",
            "    orphan-delegation-compatibility: \(normalizedProviders.codexOrphanDelegationCompatibility)",
            "    model-level-cooling: \(normalizedProviders.codexModelLevelCooling)",
            "  claude:",
            "    model-level-cooling: \(normalizedProviders.claudeModelLevelCooling)",
            "    tool-search: \(normalizedProviders.claudeToolSearch)",
            "    server-side-fallback: \(normalizedProviders.claudeServerSideFallback)",
            "    session-date-pin-days: \(normalizedProviders.claudeSessionDatePinDays)",
            "    disable-claude-cloak-mode: \(normalizedProviders.claudeDisableCloakMode)",
            "    disable-cloaking-model-list: \(normalizedProviders.claudeDisableCloakingModelList)",
            "  xai:",
            "    inject-x-search: \(normalizedProviders.xaiInjectXSearch)",
            "multimedia:",
            "  disable-image-generation: \(normalizedProviders.disableImageGeneration.yamlScalar)",
            "  video-result-auth-cache-ttl: \"\(normalizedProviders.videoResultAuthCacheTTL.rawValue)\"",
            "management:",
            "  allow-remote: false",
            "  secret-key: \"\(hashedKey)\"",
            "  disable-control-panel: true",
            "  disable-auto-update-panel: true",
            "observability:",
            "  logs:",
            "    debug: false",
            "    logging-to-file: false",
            "    request-log: false",
            "  usage:",
            "    usage-statistics-enabled: false",
            "",
        ])

        return lines.joined(separator: "\n")
    }

    static func fetchModels(port: Int, clientKey: String) async throws -> [GatewayModelDescriptor] {
        try Task.checkCancellation()
        guard EmbeddedGatewaySettings.portRange.contains(port),
              let url = URL(string: "http://127.0.0.1:\(port)/v1/models") else {
            throw GatewayError.invalidEndpoint
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(clientKey)", forHTTPHeaderField: "Authorization")

        let session = CLIProxyAPIClient.session(requestTimeout: 5)
        defer { session.invalidateAndCancel() }

        let body: Data
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw GatewayError.invalidResponse }
            try CLIProxyAPIClient.checkStatus(http.statusCode, accountOperation: false)
            var data = Data()
            for try await byte in bytes {
                guard data.count < 4 * 1024 * 1024 else { throw GatewayError.invalidResponse }
                data.append(byte)
            }
            body = data
        } catch let error as GatewayError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw GatewayError.unavailable
        }
        return try parseModels(body, excluding: clientKey)
    }

    static func parseModels(_ data: Data, excluding clientKey: String) throws -> [GatewayModelDescriptor] {
        struct ModelsResponse: Decodable {
            let data: [ModelEntry?]

            private enum CodingKeys: String, CodingKey { case data }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                var entries = try container.nestedUnkeyedContainer(forKey: .data)
                var items: [ModelEntry?] = []
                while !entries.isAtEnd {
                    items.append(try? ModelEntry(from: entries.superDecoder()))
                }
                self.data = items
            }
        }
        struct ModelEntry: Decodable {
            let id: String?
            let ownedBy: String?

            private enum CodingKeys: String, CodingKey {
                case id
                case ownedBy = "owned_by"
            }

            init(from decoder: any Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                id = try? fields.decode(String.self, forKey: .id)
                ownedBy = try? fields.decode(String.self, forKey: .ownedBy)
            }
        }
        guard let payload = try? JSONDecoder().decode(ModelsResponse.self, from: data) else {
            throw GatewayError.invalidResponse
        }
        var byID: [String: GatewayModelDescriptor] = [:]
        for entry in payload.data {
            guard let entry,
                  let id = sanitizeModelToken(entry.id, limit: 160, excluding: clientKey, allowSpaces: false) else {
                continue
            }
            let owner = sanitizeModelToken(entry.ownedBy, limit: 64, excluding: clientKey, allowSpaces: true)
            if let existing = byID[id] {
                if existing.ownedBy == nil, let owner {
                    byID[id] = GatewayModelDescriptor(id: id, ownedBy: owner)
                }
            } else {
                byID[id] = GatewayModelDescriptor(id: id, ownedBy: owner)
            }
        }
        return byID.values.sorted { lhs, rhs in
            let leftOwner = lhs.ownedBy ?? ""
            let rightOwner = rhs.ownedBy ?? ""
            if leftOwner != rightOwner { return leftOwner < rightOwner }
            return lhs.id < rhs.id
        }
    }

    private static func sanitizeModelToken(_ value: String?, limit: Int, excluding secret: String, allowSpaces: Bool) -> String? {
        guard let value,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !value.unicodeScalars.contains(where: CharacterSet.newlines.contains) else {
            return nil
        }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= limit,
              secret.isEmpty || !trimmed.localizedCaseInsensitiveContains(secret) else {
            return nil
        }
        if !allowSpaces, trimmed.unicodeScalars.contains(where: CharacterSet.whitespaces.contains) {
            return nil
        }
        return trimmed
    }

    private static func createPrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw GatewayError.settingsUnavailable
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private static func writePrivate(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
