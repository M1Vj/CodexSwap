import Darwin
import Foundation

public struct OpenCodeProxySettings: Sendable {
    public var bundledOpenCodeProxyEnabled: Bool
    public var port: Int

    public init(bundledOpenCodeProxyEnabled: Bool = false, port: Int = 0) {
        self.bundledOpenCodeProxyEnabled = bundledOpenCodeProxyEnabled
        self.port = port
    }
}

public enum OpenCodeProxyError: Error, Equatable, Sendable {
    case disabled, invalidPort, cutoverRequired, alreadyStarted, launcherUnavailable, unsafeDataDirectory
    case portUnavailable
}

public actor OpenCodeProxySupervisor {
    /// G4 supplies this after disabling the old supervisor and stopping its instance.
    /// The caller keeps that instance stopped until this supervisor has fully stopped.
    public struct CutoverContext: Sendable {
        let liveInstanceStopped: Bool
        let dataDirectory: URL
        let port: Int
        let usesExistingStateDirectory: Bool

        public init(liveInstanceStopped: Bool, dataDirectory: URL, port: Int) {
            self.init(liveInstanceStopped: liveInstanceStopped, dataDirectory: dataDirectory, port: port,
                      usesExistingStateDirectory: false)
        }

        init(liveInstanceStopped: Bool, dataDirectory: URL, port: Int, usesExistingStateDirectory: Bool) {
            self.liveInstanceStopped = liveInstanceStopped
            self.dataDirectory = dataDirectory.standardizedFileURL
            self.port = port
            self.usesExistingStateDirectory = usesExistingStateDirectory
        }
    }

    public enum Phase: String, Sendable {
        case stopped, starting, listening, ready, retrying
    }

    struct Launch: Sendable {
        let executable: URL
        let arguments: [String]
        let stateDirectoryEnvironment: String
        let statusFile: String
        let service: String
        var productionPort: Int? = nil

        static func bundled(in resources: URL?) -> Self? {
            guard let resources,
                  let data = try? Data(contentsOf: resources.appendingPathComponent("opencode-proxy.json")),
                  let config = try? JSONDecoder().decode(BundleConfiguration.self, from: data),
                  (1...65_535).contains(config.port),
                  config.executable.hasPrefix("/"),
                  isFilename(config.entryPoint), isFilename(config.statusFile), !config.service.isEmpty,
                  config.stateDirectoryEnvironment.range(of: "^[A-Z][A-Z0-9_]*$", options: .regularExpression) != nil,
                  !["HOME", "TMPDIR", "PATH"].contains(config.stateDirectoryEnvironment),
                  !config.stateDirectoryEnvironment.hasPrefix("DYLD_") else { return nil }
            let entryPoint = resources.appendingPathComponent("opencode-proxy", isDirectory: true)
                .appendingPathComponent(config.entryPoint)
            let executable = URL(fileURLWithPath: config.executable)
            guard FileManager.default.isExecutableFile(atPath: executable.path),
                  (try? entryPoint.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { return nil }
            return .init(executable: executable, arguments: [entryPoint.path],
                         stateDirectoryEnvironment: config.stateDirectoryEnvironment,
                         statusFile: config.statusFile, service: config.service, productionPort: config.port)
        }

        private static func isFilename(_ name: String) -> Bool {
            !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
        }
    }

    private struct BundleConfiguration: Decodable {
        let executable: String
        let entryPoint: String
        let port: Int
        let stateDirectoryEnvironment: String
        let statusFile: String
        let service: String
    }

    private struct Instance: Decodable {
        let service: String
        let pid: Int32
        let host: String
        let port: Int
        let requestedPort: Int
        let fellBackToEphemeralPort: Bool
    }

    private struct Health: Decodable {
        struct Readiness: Decodable { let ready: Bool }
        let service: String
        let port: Int
        let readiness: Readiness
    }

    public static var defaultDataDirectory: URL {
        AppPaths.supportDir().appendingPathComponent("OpenCodeProxy", isDirectory: true)
    }

    static let standardPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    public nonisolated let dataDirectory: URL
    public private(set) var phase: Phase = .stopped
    // Keep only supervisor-owned events. Child output can contain account or route data.
    public private(set) var recentEvents: [Phase] = []
    private(set) var lastFailureStderrTail: String?
    private let launch: Launch?
    private let requiredDataDirectory: URL?
    private let initialBackoff: Duration
    private let terminationGrace: Duration
    private let diagnosticsLog: DiagnosticsLog
    private let session: URLSession
    private var lifecycle: Task<Void, Never>?
    private var child: ManagedChild?
    private var generation = 0

    public init(dataDirectory: URL = OpenCodeProxySupervisor.defaultDataDirectory) {
        self.init(dataDirectory: dataDirectory, launch: Launch.bundled(in: Bundle.main.resourceURL),
                  requiredDataDirectory: Self.defaultDataDirectory.standardizedFileURL)
    }

    init(dataDirectory: URL, launch: Launch?, initialBackoff: Duration = .seconds(1),
         requiredDataDirectory: URL? = nil, terminationGrace: Duration = .seconds(13),
         diagnosticsLog: DiagnosticsLog = .shared) {
        self.dataDirectory = dataDirectory.standardizedFileURL
        self.launch = launch
        self.requiredDataDirectory = requiredDataDirectory
        self.initialBackoff = initialBackoff
        self.terminationGrace = terminationGrace
        self.diagnosticsLog = diagnosticsLog
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 1
        configuration.timeoutIntervalForResource = 1
        session = URLSession(configuration: configuration, delegate: LoopbackHealthDelegate(), delegateQueue: nil)
    }

    public func start(_ settings: OpenCodeProxySettings, cutover: CutoverContext? = nil) throws {
        guard settings.bundledOpenCodeProxyEnabled else { throw OpenCodeProxyError.disabled }
        guard (0...65_535).contains(settings.port) else { throw OpenCodeProxyError.invalidPort }
        guard let cutover, cutover.liveInstanceStopped, cutover.dataDirectory == dataDirectory,
              settings.port == 0 || cutover.port == settings.port else { throw OpenCodeProxyError.cutoverRequired }
        guard lifecycle == nil else { throw OpenCodeProxyError.alreadyStarted }
        guard let launch else { throw OpenCodeProxyError.launcherUnavailable }
        let port = cutover.port
        guard (1...65_535).contains(port), launch.productionPort == nil || launch.productionPort == port
        else { throw OpenCodeProxyError.invalidPort }
        try Self.requireAvailablePort(port)
        try prepareDataDirectory(usesExistingStateDirectory: cutover.usesExistingStateDirectory)
        generation += 1
        publish(.starting)
        lifecycle = Task { await supervise(launch, port: port) }
    }

    public func stop() async {
        guard let stopping = lifecycle else { return }
        let stoppingGeneration = generation
        stopping.cancel()
        await stopping.value
        // Keep the lifecycle reserved if shutdown could not confirm the child's process group exited.
        guard generation == stoppingGeneration,
              child?.isRunning != true,
              child?.groupHasLiveProcesses != true else { return }
        child = nil
        lifecycle = nil
        publish(.stopped)
    }

    static func requireAvailablePort(_ port: Int) throws {
        guard (1...65_535).contains(port) else { throw OpenCodeProxyError.invalidPort }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw OpenCodeProxyError.portUnavailable }
        defer { close(fd) }
        var reuse: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw OpenCodeProxyError.portUnavailable
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { throw OpenCodeProxyError.portUnavailable }
    }

    private func prepareDataDirectory(usesExistingStateDirectory: Bool) throws {
        if usesExistingStateDirectory {
            try Self.validateExistingStateDirectory(dataDirectory)
            return
        }
        guard dataDirectory.path != "/", requiredDataDirectory == nil || dataDirectory == requiredDataDirectory
        else { throw OpenCodeProxyError.unsafeDataDirectory }

        try Self.validateDirectoryPath(dataDirectory, allowsMissing: true)
        try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(dataDirectory.path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o7777 == 0o700 else { throw OpenCodeProxyError.unsafeDataDirectory }
    }

    static func validateExistingStateDirectory(_ directory: URL) throws {
        guard directory.path != "/" else { throw OpenCodeProxyError.unsafeDataDirectory }
        try validateDirectoryPath(directory, allowsMissing: false)
        var info = stat()
        guard stat(directory.path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o022 == 0 else { throw OpenCodeProxyError.unsafeDataDirectory }
    }

    private static func validateDirectoryPath(_ directory: URL, allowsMissing: Bool, depth: Int = 0) throws {
        guard depth < 16 else { throw OpenCodeProxyError.unsafeDataDirectory }

        // Reject links in the destination path before traversing them or creating state.
        // Root-owned system links such as /var and /tmp cannot be planted by the user.
        var componentPath = ""
        for component in directory.pathComponents.dropFirst() {
            componentPath += "/" + component
            var info = stat()
            if lstat(componentPath, &info) == 0 {
                let kind = info.st_mode & S_IFMT
                if kind == S_IFLNK, info.st_uid == 0 {
                    guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: componentPath) else {
                        throw OpenCodeProxyError.unsafeDataDirectory
                    }
                    let parent = URL(fileURLWithPath: componentPath).deletingLastPathComponent()
                    let targetURL = URL(fileURLWithPath: target, relativeTo: parent)
                    try validateDirectoryPath(targetURL, allowsMissing: false, depth: depth + 1)
                } else if kind != S_IFDIR {
                    throw OpenCodeProxyError.unsafeDataDirectory
                }
            } else if errno != ENOENT || !allowsMissing {
                throw OpenCodeProxyError.unsafeDataDirectory
            }
        }
    }

    private func publish(_ value: Phase) {
        guard phase != value else { return }
        phase = value
        recentEvents.append(value)
        if recentEvents.count > 64 { recentEvents.removeFirst() }
    }

    private enum MonitorExit {
        case cancelled
        case exited
        case timedOut
    }

    private func supervise(_ launch: Launch, port: Int) async {
        var backoff = initialBackoff
        while !Task.isCancelled {
            publish(.starting)
            let attemptID = UUID()
            let start = ContinuousClock.now
            do {
                let child = try spawn(launch, port: port)
                self.child = child
                let outcome = await monitor(child, launch: launch, port: port, attemptID: attemptID, startedAt: start)
                let reaped = await Self.reap(child, grace: terminationGrace)
                let stderrTail = child.finishStderrCapture()
                if !Task.isCancelled && outcome != .cancelled {
                    if !stderrTail.isEmpty {
                        lastFailureStderrTail = stderrTail
                        appendFailureStderrLog(stderrTail)
                    }
                    diagnosticsLog.record(
                        component: .proxy,
                        operation: .lifecycle,
                        outcome: .failed,
                        level: .error,
                        code: outcome == .timedOut ? .timeout : .unavailable,
                        correlationID: attemptID,
                        durationMilliseconds: Self.elapsedMilliseconds(since: start),
                        count: stderrTail.utf8.count
                    )
                }
                guard reaped else { return }
                self.child = nil
            } catch {
                if !Task.isCancelled {
                    let code: DiagnosticCode = (error as? OpenCodeProxyError) == .portUnavailable ? .busy : .unavailable
                    diagnosticsLog.record(
                        component: .proxy,
                        operation: .lifecycle,
                        outcome: .failed,
                        level: .error,
                        code: code,
                        correlationID: attemptID,
                        durationMilliseconds: Self.elapsedMilliseconds(since: start)
                    )
                }
            }
            guard !Task.isCancelled else { return }
            publish(.retrying)
            diagnosticsLog.record(
                component: .proxy,
                operation: .lifecycle,
                outcome: .retrying,
                level: .warning,
                code: .unavailable,
                correlationID: attemptID
            )
            if start.duration(to: .now) >= .seconds(30) { backoff = initialBackoff }
            do { try await Task.sleep(for: backoff) } catch { return }
            backoff = min(backoff * 2, .seconds(30))
        }
    }

    private func spawn(_ launch: Launch, port: Int) throws -> ManagedChild {
        try Self.requireAvailablePort(port)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var environment = [
            "HOME": home,
            "TMPDIR": dataDirectory.path,
            "PATH": Self.standardPath,
        ]
        environment[launch.stateDirectoryEnvironment] = dataDirectory.path
        if launch.productionPort == nil { environment["CODEXSWAP_PROXY_TEST_PORT"] = String(port) }

        let stderrPipe = Pipe()
        let stderrReadFD = stderrPipe.fileHandleForReading.fileDescriptor
        let stderrWriteFD = stderrPipe.fileHandleForWriting.fileDescriptor
        for fd in [stderrReadFD, stderrWriteFD] {
            let flags = fcntl(fd, F_GETFD)
            guard flags >= 0, fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0 else {
                try? stderrPipe.fileHandleForReading.close()
                try? stderrPipe.fileHandleForWriting.close()
                throw OpenCodeProxyError.launcherUnavailable
            }
        }
        let stderrCapture = SanitizedStderrCapture(
            readHandle: stderrPipe.fileHandleForReading,
            redactedPaths: [dataDirectory.path, dataDirectory.resolvingSymlinksInPath().path, home]
        )

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            try? stderrPipe.fileHandleForWriting.close()
            _ = stderrCapture.finish()
            throw OpenCodeProxyError.launcherUnavailable
        }
        defer { posix_spawn_file_actions_destroy(&actions) }

        let nullReadFD = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
        let nullWriteFD = Darwin.open("/dev/null", O_WRONLY | O_CLOEXEC)
        guard nullReadFD >= 0, nullWriteFD >= 0 else {
            if nullReadFD >= 0 { Darwin.close(nullReadFD) }
            if nullWriteFD >= 0 { Darwin.close(nullWriteFD) }
            try? stderrPipe.fileHandleForWriting.close()
            _ = stderrCapture.finish()
            throw OpenCodeProxyError.launcherUnavailable
        }
        defer {
            Darwin.close(nullReadFD)
            Darwin.close(nullWriteFD)
        }

        guard posix_spawn_file_actions_adddup2(&actions, nullReadFD, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, nullWriteFD, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, stderrWriteFD, STDERR_FILENO) == 0,
              (stderrReadFD <= STDERR_FILENO || posix_spawn_file_actions_addclose(&actions, stderrReadFD) == 0),
              (stderrWriteFD <= STDERR_FILENO || posix_spawn_file_actions_addclose(&actions, stderrWriteFD) == 0),
              posix_spawn_file_actions_addchdir_np(&actions, dataDirectory.path) == 0 else {
            try? stderrPipe.fileHandleForWriting.close()
            _ = stderrCapture.finish()
            throw OpenCodeProxyError.launcherUnavailable
        }

        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            try? stderrPipe.fileHandleForWriting.close()
            _ = stderrCapture.finish()
            throw OpenCodeProxyError.launcherUnavailable
        }
        defer { posix_spawnattr_destroy(&attributes) }
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        guard posix_spawnattr_setflags(
                  &attributes,
                  Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
              ) == 0,
              posix_spawnattr_setsigmask(&attributes, &emptyMask) == 0,
              posix_spawnattr_setsigdefault(&attributes, &defaultSignals) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0 else {
            try? stderrPipe.fileHandleForWriting.close()
            _ = stderrCapture.finish()
            throw OpenCodeProxyError.launcherUnavailable
        }

        let argvValues = ["/bin/sh", "-c", "umask 077 && exec \"$@\"", "local-proxy", launch.executable.path] + launch.arguments
        let envpValues = environment.keys.sorted().map { "\($0)=\(environment[$0] ?? "")" }
        var pid: pid_t = 0
        let spawnStatus = Self.withCStringArray(argvValues) { argv in
            Self.withCStringArray(envpValues) { envp in
                posix_spawn(&pid, "/bin/sh", &actions, &attributes, argv, envp)
            }
        }
        try? stderrPipe.fileHandleForWriting.close()
        guard spawnStatus == 0, pid > 0 else {
            _ = stderrCapture.finish()
            throw OpenCodeProxyError.launcherUnavailable
        }
        return ManagedChild(pid: pid, stderrCapture: stderrCapture)
    }

    private func monitor(
        _ child: ManagedChild,
        launch: Launch,
        port: Int,
        attemptID: UUID,
        startedAt: ContinuousClock.Instant
    ) async -> MonitorExit {
        let startupDeadline = ContinuousClock.now + .seconds(12)
        var lastResponse: ContinuousClock.Instant?
        var recordedReady = false
        while child.isRunning && !Task.isCancelled {
            if ownsEndpoint(child, launch: launch, port: port), let health = await health(launch: launch, port: port),
               child.isRunning, !Task.isCancelled {
                lastResponse = .now
                publish(health.readiness.ready ? .ready : .listening)
                if health.readiness.ready, !recordedReady {
                    recordedReady = true
                    diagnosticsLog.record(
                        component: .proxy,
                        operation: .lifecycle,
                        outcome: .succeeded,
                        level: .info,
                        correlationID: attemptID,
                        durationMilliseconds: Self.elapsedMilliseconds(since: startedAt)
                    )
                }
            } else if .now >= lastResponse.map({ $0 + .seconds(12) }) ?? startupDeadline {
                return .timedOut
            }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return .cancelled }
        }
        return Task.isCancelled ? .cancelled : .exited
    }

    private func ownsEndpoint(_ child: ManagedChild, launch: Launch, port: Int) -> Bool {
        let instanceFile = dataDirectory.appendingPathComponent(launch.statusFile)
        let fd = open(instanceFile.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 4096,
              let bytes = try? file.read(upToCount: 4096),
              let instance = try? JSONDecoder().decode(Instance.self, from: bytes) else { return false }
        return instance.service == launch.service && instance.pid == child.pid &&
            instance.host == "127.0.0.1" && instance.port == port && instance.requestedPort == port &&
            !instance.fellBackToEphemeralPort
    }

    private func health(launch: Launch, port: Int) async -> Health? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/health"),
              let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let health = try? JSONDecoder().decode(Health.self, from: data),
              health.service == launch.service, health.port == port else { return nil }
        return health
    }

    private func appendFailureStderrLog(_ sanitizedTail: String) {
        guard !sanitizedTail.isEmpty else { return }
        let url = dataDirectory.appendingPathComponent("stderr.log")
        let fd = open(url.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
              (info.st_mode & S_IFMT) == S_IFREG,
              fchmod(fd, S_IRUSR | S_IWUSR) == 0 else { return }
        let maxLogBytes: UInt64 = 64 * 1024
        let entry = Data((sanitizedTail + "\n").utf8)
        guard UInt64(entry.count) <= maxLogBytes else { return }
        do {
            if try handle.seekToEnd() + UInt64(entry.count) > maxLogBytes {
                try handle.truncate(atOffset: 0)
                try handle.seek(toOffset: 0)
            }
            try handle.write(contentsOf: entry)
        } catch {
            // Diagnostic log persistence never interrupts supervision.
        }
    }

    static func sanitizeStderrTail(_ raw: String, redactedPaths: [String] = [], maxBytes: Int = 4_096) -> String {
        var text = raw
        for path in redactedPaths.filter({ !$0.isEmpty }).sorted(by: { $0.count > $1.count }) {
            text = text.replacingOccurrences(of: path, with: "[path]")
        }
        text = text.replacingOccurrences(
            of: #"(?i)(\bBearer\s+|\b(?:(?:api|secret|auth|session|access|refresh|id|device|client)[-_ ]?(?:key|token|secret|cookie|code)|password|cookie)["']?\s*[:=]\s*["']?)[^\s"',;]+"#,
            with: "$1[redacted]",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #"\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b"#,
            with: "[redacted]",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#,
            with: "[redacted-email]",
            options: .regularExpression
        )
        let cleaned = String(String.UnicodeScalarView(text.unicodeScalars.map { scalar -> UnicodeScalar in
            if scalar == "\n" || scalar == "\t" || !CharacterSet.controlCharacters.contains(scalar) {
                return scalar
            }
            return " "
        })).trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.utf8.count > maxBytes else { return cleaned }
        let utf8 = cleaned.utf8
        let dropCount = utf8.count - maxBytes
        var index = utf8.index(utf8.startIndex, offsetBy: dropCount)
        while index < utf8.endIndex, index.samePosition(in: cleaned) == nil {
            index = utf8.index(after: index)
        }
        return String(cleaned[index...])
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now)
        return max(0, Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000))
    }

    static func reap(_ child: ManagedChild, grace: Duration, killGrace: Duration = .seconds(1)) async -> Bool {
        if child.isRunning || child.groupHasLiveProcesses {
            child.signalGroup(SIGTERM)
        }
        // Keep the leader unreaped while tearing down the process group so the kernel pins PID and PGID.
        return await Task.detached {
            if await waitForGroupExit(child, timeout: grace) {
                return child.finalizeReap()
            }
            child.signalGroup(SIGKILL)
            child.signalLeader(SIGKILL)
            guard await waitForGroupExit(child, timeout: killGrace) else {
                return false
            }
            return child.finalizeReap()
        }.value
    }

    private static func waitForGroupExit(_ child: ManagedChild, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while (child.isRunning || child.groupHasLiveProcesses) && .now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        return !child.isRunning && !child.groupHasLiveProcesses
    }

    private static func withCStringArray(
        _ values: [String],
        _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32
    ) -> Int32 {
        var allocated: [UnsafeMutablePointer<CChar>] = []
        allocated.reserveCapacity(values.count)
        defer { allocated.forEach { free($0) } }
        for value in values {
            guard let pointer = strdup(value) else { return ENOMEM }
            allocated.append(pointer)
        }
        var pointers = allocated.map(Optional.some) + [nil]
        return pointers.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
    }
}

final class ManagedChild: @unchecked Sendable {
    struct GroupPIDQueryResult: Sendable {
        let bytes: Int32
        let pids: [pid_t]
        let error: Int32

        init(bytes: Int32, pids: [pid_t] = [], error: Int32 = 0) {
            self.bytes = bytes
            self.pids = pids
            self.error = error
        }
    }

    typealias GroupPIDLister = @Sendable (pid_t, Int?) -> GroupPIDQueryResult

    static let systemGroupPIDLister: GroupPIDLister = { pgid, capacity in
        guard let capacity else {
            errno = 0
            let bytes = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(pgid), nil, 0)
            let capturedErrno: Int32 = bytes <= 0 ? errno : 0
            return GroupPIDQueryResult(bytes: bytes, error: capturedErrno)
        }
        var pids = [pid_t](repeating: 0, count: capacity)
        var capturedErrno: Int32 = 0
        let bytes = pids.withUnsafeMutableBytes { buffer -> Int32 in
            errno = 0
            let result = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(pgid), buffer.baseAddress, Int32(buffer.count))
            if result <= 0 { capturedErrno = errno }
            return result
        }
        return GroupPIDQueryResult(bytes: bytes, pids: pids, error: capturedErrno)
    }

    let pid: pid_t
    private let lock = NSLock()
    private var leaderExited = false
    private var reaped = false
    private let stderrCapture: SanitizedStderrCapture?
    private let listGroupPids: GroupPIDLister

    init(
        pid: pid_t,
        stderrCapture: SanitizedStderrCapture? = nil,
        listGroupPids: @escaping GroupPIDLister = ManagedChild.systemGroupPIDLister
    ) {
        self.pid = pid
        self.stderrCapture = stderrCapture
        self.listGroupPids = listGroupPids
    }

    deinit {
        _ = finalizeReap()
    }

    var isRunning: Bool {
        lock.withLock {
            isRunningLocked()
        }
    }

    var groupHasLiveProcesses: Bool {
        lock.withLock {
            if reaped { return false }
            if isRunningLocked() { return true }
            return Self.hasLiveNonLeaderGroupMembers(pgid: pid, listPids: listGroupPids)
        }
    }

    func signalGroup(_ signal: Int32) {
        lock.withLock {
            guard !reaped else { return }
            _ = Darwin.killpg(pid, signal)
        }
    }

    func signalLeader(_ signal: Int32) {
        lock.withLock {
            guard !reaped, isRunningLocked() else { return }
            _ = Darwin.kill(pid, signal)
        }
    }

    @discardableResult
    func finalizeReap() -> Bool {
        lock.withLock {
            if reaped { return true }
            while true {
                var status: Int32 = 0
                let result = waitpid(pid, &status, WNOHANG)
                if result == pid {
                    leaderExited = true
                    reaped = true
                    return true
                }
                if result == 0 {
                    return false
                }
                if errno == EINTR { continue }
                if errno == ECHILD {
                    leaderExited = true
                    reaped = true
                    return true
                }
                return false
            }
        }
    }

    func finishStderrCapture() -> String {
        stderrCapture?.finish() ?? ""
    }

    private func isRunningLocked() -> Bool {
        if reaped || leaderExited { return false }
        while true {
            var info = siginfo_t()
            let result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
            if result == 0 {
                if info.si_pid == pid {
                    leaderExited = true
                    return false
                }
                return true
            }
            if errno == EINTR { continue }
            if errno == ECHILD {
                leaderExited = true
                reaped = true
                return false
            }
            return true
        }
    }

    static func hasLiveNonLeaderGroupMembers(
        pgid: pid_t,
        listPids: GroupPIDLister = systemGroupPIDLister
    ) -> Bool {
        guard pgid > 0 else { return false }
        let stride = MemoryLayout<pid_t>.stride
        let estimate = listPids(pgid, nil)
        if estimate.bytes < 0 {
            return estimate.error != ESRCH
        }
        if estimate.bytes == 0 {
            return estimate.error != 0 && estimate.error != ESRCH
        }
        var capacity = min(max(Int(estimate.bytes) / stride + 32, 64), 65_536)
        for _ in 0..<3 {
            let result = listPids(pgid, capacity)
            if result.bytes < 0 {
                return result.error != ESRCH
            }
            if result.bytes == 0 {
                return result.error != 0 && result.error != ESRCH
            }
            let count = min(Int(result.bytes) / stride, result.pids.count, capacity)
            if result.pids.prefix(count).contains(where: { $0 > 0 && $0 != pgid }) {
                return true
            }
            if count < capacity { return false }
            capacity = min(capacity * 2, 65_536)
        }
        return true
    }
}

final class SanitizedStderrCapture: @unchecked Sendable {
    private static let maxRawBytes = 8_192
    private static let maxTailBytes = 4_096
    private static let maxDrainPerPass = 65_536

    private let lock = NSLock()
    private let readHandle: FileHandle
    private let redactedPaths: [String]
    private var buffer = Data()
    private var didTruncate = false
    private var finished = false
    private var finishedTail: String?

    init(readHandle: FileHandle, redactedPaths: [String]) {
        self.readHandle = readHandle
        self.redactedPaths = redactedPaths
        let fd = readHandle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        readHandle.readabilityHandler = { [weak self] handle in
            self?.drainReadable(from: handle)
        }
    }

    deinit {
        _ = finish()
    }

    private func drainReadable(from handle: FileHandle) {
        let shouldClearHandler = lock.withLock { () -> Bool in
            guard !finished else { return true }
            return drainNonBlockingLocked(fd: handle.fileDescriptor)
        }
        if shouldClearHandler { handle.readabilityHandler = nil }
    }

    func finish() -> String {
        readHandle.readabilityHandler = nil
        return lock.withLock {
            if let cached = finishedTail { return cached }
            _ = drainNonBlockingLocked(fd: readHandle.fileDescriptor)
            finished = true
            try? readHandle.close()
            let raw: String
            if didTruncate {
                if let newline = buffer.firstIndex(of: 0x0A) {
                    raw = String(decoding: buffer[buffer.index(after: newline)...], as: UTF8.self)
                } else {
                    raw = ""
                }
            } else {
                raw = String(decoding: buffer, as: UTF8.self)
            }
            buffer.removeAll(keepingCapacity: false)
            let sanitized = OpenCodeProxySupervisor.sanitizeStderrTail(
                raw,
                redactedPaths: redactedPaths,
                maxBytes: Self.maxTailBytes
            )
            finishedTail = sanitized
            return sanitized
        }
    }

    private func drainNonBlockingLocked(fd: Int32) -> Bool {
        guard fd >= 0 else { return true }
        var chunk = [UInt8](repeating: 0, count: 4_096)
        var total = 0
        while total < Self.maxDrainPerPass {
            let count = chunk.withUnsafeMutableBytes {
                Darwin.read(fd, $0.baseAddress, $0.count)
            }
            if count > 0 {
                total += count
                buffer.append(contentsOf: chunk.prefix(count))
                if buffer.count > Self.maxRawBytes {
                    buffer.removeFirst(buffer.count - Self.maxRawBytes)
                    didTruncate = true
                }
            } else if count == 0 {
                return true
            } else {
                if errno == EINTR { continue }
                return errno != EAGAIN && errno != EWOULDBLOCK
            }
        }
        return false
    }
}

private final class LoopbackHealthDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
