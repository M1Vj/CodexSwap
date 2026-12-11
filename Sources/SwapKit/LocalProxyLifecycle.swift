import Darwin
import Foundation

public struct LocalProxyStartContext: Sendable {
    let priorOwnerStopped: Bool
    let dataDirectory: URL
    let port: Int
    let usesExistingStateDirectory: Bool

    public init(priorOwnerStopped: Bool, dataDirectory: URL, port: Int,
                usesExistingStateDirectory: Bool = false) {
        self.priorOwnerStopped = priorOwnerStopped
        self.dataDirectory = dataDirectory.standardizedFileURL
        self.port = port
        self.usesExistingStateDirectory = usesExistingStateDirectory
    }
}

public enum LocalProxyLifecycleError: Error, Equatable, LocalizedError, Sendable {
    case journalUnavailable, journalRequiresRecovery, restoreInProgress
    case priorOwnerUnavailable, readinessTimedOut, shutdownIncomplete

    public var errorDescription: String? {
        switch self {
        case .journalUnavailable: "The legacy migration journal could not be verified."
        case .journalRequiresRecovery: "Resolve the interrupted migration before starting the bundled services."
        case .restoreInProgress: "A bundled local proxy restore is already in progress."
        case .priorOwnerUnavailable: "Verify that the previous local proxy and its monitor are stopped."
        case .readinessTimedOut: "The bundled local proxy did not become ready."
        case .shutdownIncomplete: "The bundled local proxy process group has not stopped."
        }
    }
}

public actor LocalProxyLifecycle {
    public enum LegacyJournalStatus: String, Sendable {
        case absent, applied, rolledBack, applying, rollingBack, rollbackFailed, unreadable

        public var allowsGatewayStartup: Bool {
            self == .absent || self == .applied || self == .rolledBack
        }
    }

    private let supportDirectory: URL
    private let launch: OpenCodeProxySupervisor.Launch?
    private let priorOwnerIsStopped: @Sendable (String) async throws -> Bool
    private let readinessTimeout: Duration
    private var supervisor: OpenCodeProxySupervisor?
    private var restoreTask: Task<Void, Error>?
    private var shutdownTask: Task<Void, Never>?
    private var terminating = false

    public init(supportDirectory: URL = AppPaths.supportDir()) {
        self.init(supportDirectory: supportDirectory, launch: .bundled(in: Bundle.main.resourceURL))
    }

    init(supportDirectory: URL, launch: OpenCodeProxySupervisor.Launch?,
         priorOwnerIsStopped: @escaping @Sendable (String) async throws -> Bool = LocalProxyLifecycle.launchdJobIsStopped,
         readinessTimeout: Duration = .seconds(20)) {
        self.supportDirectory = supportDirectory
        self.launch = launch
        self.priorOwnerIsStopped = priorOwnerIsStopped
        self.readinessTimeout = readinessTimeout
    }

    public nonisolated var legacyJournalStatus: LegacyJournalStatus {
        Self.legacyJournalStatus(in: supportDirectory)
    }

    public nonisolated static func legacyJournalStatus(in supportDirectory: URL) -> LegacyJournalStatus {
        do { return try LegacyJournal.read(in: supportDirectory)?.status ?? .absent }
        catch { return .unreadable }
    }

    public nonisolated func allowsGatewayStartup() -> Bool { legacyJournalStatus.allowsGatewayStartup }

    public func restoreAppliedLocalProxy() async throws {
        try Task.checkCancellation()
        guard !terminating else { throw CancellationError() }
        guard restoreTask == nil, shutdownTask == nil else { throw LocalProxyLifecycleError.restoreInProgress }
        let restore = Task { try await restoreFromJournal() }
        restoreTask = restore
        defer { restoreTask = nil }
        try await withTaskCancellationHandler {
            try await restore.value
        } onCancel: {
            restore.cancel()
        }
    }

    private func restoreFromJournal() async throws {
        try Task.checkCancellation()
        guard let observed = try LegacyJournal.read(in: supportDirectory) else { return }
        guard observed.status.allowsGatewayStartup else { throw LocalProxyLifecycleError.journalRequiresRecovery }
        guard observed.status == .applied, observed.localProxyPort != nil else { return }

        let lock = try LegacyJournal.acquireRestoreLock(in: supportDirectory)
        defer { close(lock) }
        guard let journal = try LegacyJournal.read(in: supportDirectory), journal.status == .applied,
              let port = journal.localProxyPort else { throw LocalProxyLifecycleError.journalRequiresRecovery }
        guard let launch else { throw OpenCodeProxyError.launcherUnavailable }
        guard launch.productionPort == nil || launch.productionPort == port else { throw OpenCodeProxyError.invalidPort }

        for owner in journal.configuration.externalServices where owner.role != .externalGateway {
            guard try await priorOwnerIsStopped(owner.label) else { throw LocalProxyLifecycleError.priorOwnerUnavailable }
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        if await supervisor?.phase == .ready {
            try Task.checkCancellation()
            return
        }
        try await stopSupervisor()
        try Task.checkCancellation()
        let deadline = ContinuousClock.now + readinessTimeout
        while true {
            do { try OpenCodeProxySupervisor.requireAvailablePort(port); break }
            catch OpenCodeProxyError.portUnavailable {
                guard .now < deadline else { throw OpenCodeProxyError.portUnavailable }
                try await Task.sleep(for: .milliseconds(100))
                try Task.checkCancellation()
            }
        }

        let stateOverride = journal.configuration.localProxyStateDirectory
        let defaultDirectory = supportDirectory.appendingPathComponent("OpenCodeProxy", isDirectory: true).standardizedFileURL
        let directory = stateOverride.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL } ?? defaultDirectory
        let next = OpenCodeProxySupervisor(dataDirectory: directory, launch: launch, requiredDataDirectory: defaultDirectory)
        supervisor = next
        do {
            try await next.start(.init(bundledOpenCodeProxyEnabled: true, port: port), context: .init(
                priorOwnerStopped: true, dataDirectory: directory, port: port,
                usesExistingStateDirectory: stateOverride != nil
            ))
            let deadline = ContinuousClock.now + readinessTimeout
            while true {
                try Task.checkCancellation()
                if await next.phase == .ready {
                    try Task.checkCancellation()
                    return
                }
                guard .now < deadline else { throw LocalProxyLifecycleError.readinessTimedOut }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {
            try await stopSupervisor()
            throw error
        }
    }

    public func shutdownLocalProxy() async {
        if let shutdownTask {
            await shutdownTask.value
            return
        }
        let pendingRestore = restoreTask
        pendingRestore?.cancel()
        let shutdown = Task {
            _ = await pendingRestore?.result
            try? await stopSupervisor()
        }
        shutdownTask = shutdown
        await shutdown.value
        shutdownTask = nil
    }

    public func shutdownLocalProxyForTermination() async {
        terminating = true
        await shutdownLocalProxy()
    }

    private func stopSupervisor() async throws {
        guard let current = supervisor else { return }
        await current.stop()
        guard await current.phase == .stopped else { throw LocalProxyLifecycleError.shutdownIncomplete }
        if supervisor === current { supervisor = nil }
    }

    private static func launchdJobIsStopped(_ label: String) async throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", "gui/\(getuid())/\(label)"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { throw LocalProxyLifecycleError.priorOwnerUnavailable }
        let deadline = ContinuousClock.now + .seconds(8)
        while process.isRunning {
            guard !Task.isCancelled, .now < deadline else {
                process.terminate()
                let grace = ContinuousClock.now + .milliseconds(300)
                while process.isRunning && .now < grace {
                    try? await Task.detached { try await Task.sleep(for: .milliseconds(30)) }.value
                }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                try Task.checkCancellation()
                throw LocalProxyLifecycleError.priorOwnerUnavailable
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard process.terminationReason == .exit else { throw LocalProxyLifecycleError.priorOwnerUnavailable }
        switch process.terminationStatus {
        case 0: return false
        case 113: return true
        default: throw LocalProxyLifecycleError.priorOwnerUnavailable
        }
    }
}

private struct LegacyJournal: Decodable {
    struct Configuration: Decodable {
        struct Service: Decodable {
            enum Role: String, Decodable {
                case externalGateway = "external-gateway"
                case localProxy = "local-proxy"
                case localProxyMonitor = "local-proxy-monitor"
            }
            let label: String
            let plistPath: String
            let role: Role
            let port: Int?
        }

        let externalGatewayAuthDir: String?
        let externalServices: [Service]
        let localProxyStateDirectory: String?
    }

    private struct Import: Decodable {
        let name: String
        let provider: String
        let identity: String?
        let codexID: String?
        let digest: Data
    }

    private struct AccountCounts: Decodable {
        let ready: Int
        let alreadyPresent: Int
        let skipped: Int
        let conflict: Int
    }

    // Mirror the v1 fields that could make decoding the saved settings fail.
    private struct OriginalGateway: Decodable {
        enum Engine: String, Decodable { case legacy, gateway }

        let embeddedGatewayEnabled: Bool?
        let port: Int?
        let pollSeconds: Int?
        let engine: Engine?
        let routing: GatewayRoutingOptions?
    }

    private enum Step: String, Decodable, CaseIterable {
        case preflight, gatewayAccounts, retireExternalGateway, engine, localProxy, finalize
    }

    private struct Baseline: Decodable {
        let configuration: Configuration
        let loadedServices: [String]
        let disabledServices: [String]
        let stoppedServices: [String]
        let proxyPort: Int?
    }

    private let schemaVersion: Int
    private let id: UUID
    private let statusValue: String
    let configuration: Configuration
    private let originalGateway: OriginalGateway
    private let proxyPort: Int
    let localProxyPort: Int?
    private let loadedServices: [String]
    private let disabledServices: [String]?
    private let stoppedServices: [String]?
    private let completed: [Step]
    private let pending: Step?
    private let imports: [Import]
    private let accounts: AccountCounts
    private let importWriteStarted: Bool
    private let credentialsPublished: Bool
    private let failureStep: Step?
    private let failureCode: String?
    private let phase2Baseline: Baseline?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, configuration, originalGateway, proxyPort, localProxyPort
        case loadedServices, disabledServices, stoppedServices, completed, pending, imports, accounts
        case importWriteStarted, credentialsPublished, failureStep, failureCode, phase2Baseline
        case statusValue = "status"
    }

    var status: LocalProxyLifecycle.LegacyJournalStatus {
        LocalProxyLifecycle.LegacyJournalStatus(rawValue: statusValue) ?? .unreadable
    }

    static func read(in supportDirectory: URL) throws -> Self? {
        guard let directory = try openDirectory(in: supportDirectory) else { return nil }
        defer { close(directory) }
        let fd = openat(directory, "journal.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw LocalProxyLifecycleError.journalUnavailable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        let info = try privateFileInfo(fd)
        let limit = 524_288
        guard info.st_size <= limit, let data = try? file.read(upToCount: limit + 1),
              data.count <= limit, let journal = try? JSONDecoder().decode(Self.self, from: data),
              journal.isValid else { throw LocalProxyLifecycleError.journalUnavailable }
        return journal
    }

    private var isValid: Bool {
        guard schemaVersion == 1, status != .absent, status != .unreadable else { return false }
        let steps = Step.allCases.filter { $0 != .localProxy || localProxyPort != nil }
        guard completed == Array(steps.prefix(completed.count)),
              pending == nil || pending == steps.dropFirst(completed.count).first,
              imports.allSatisfy({ GatewayAccountManagement.safeCredentialName($0.name) == $0.name }),
              EmbeddedGatewaySettings.portRange.contains(proxyPort),
              !credentialsPublished || importWriteStarted,
              localProxyPort.map(EmbeddedGatewaySettings.portRange.contains) ?? true else { return false }
        if status == .applied {
            guard completed == steps, pending == nil, phase2Baseline == nil,
                  importWriteStarted, credentialsPublished else { return false }
        }
        if status == .rolledBack {
            // Full rollback drains the pending step and the entire completed stack before saving.
            guard completed.isEmpty, pending == nil, phase2Baseline == nil else { return false }
        }
        if phase2Baseline != nil {
            guard status == .applying || status == .rollingBack || status == .rollbackFailed,
                  localProxyPort != nil,
                  completed.starts(with: [.preflight, .gatewayAccounts, .retireExternalGateway, .engine])
            else { return false }
        }
        let labels = configuration.externalServices.map(\.label)
        guard labels.count <= 32, Set(labels).count == labels.count,
              labels.allSatisfy({ $0.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"#, options: .regularExpression) != nil })
        else { return false }
        if let path = configuration.localProxyStateDirectory {
            guard path.hasPrefix("/"), path != "/", !path.split(separator: "/").contains(".."),
                  !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
        }
        return true
    }

    static func acquireRestoreLock(in supportDirectory: URL) throws -> Int32 {
        guard let directory = try openDirectory(in: supportDirectory) else {
            throw LocalProxyLifecycleError.journalUnavailable
        }
        defer { close(directory) }
        let fd = openat(directory, "operation.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw LocalProxyLifecycleError.journalUnavailable }
        do {
            _ = try privateFileInfo(fd)
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw LocalProxyLifecycleError.restoreInProgress }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func openDirectory(in supportDirectory: URL) throws -> Int32? {
        let path = supportDirectory.appendingPathComponent("Cutover", isDirectory: true).path
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw LocalProxyLifecycleError.journalUnavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            close(fd)
            throw LocalProxyLifecycleError.journalUnavailable
        }
        return fd
    }

    private static func privateFileInfo(_ fd: Int32) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0 else {
            throw LocalProxyLifecycleError.journalUnavailable
        }
        return info
    }
}
