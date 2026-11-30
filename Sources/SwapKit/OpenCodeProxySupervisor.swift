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

    public nonisolated let dataDirectory: URL
    public private(set) var phase: Phase = .stopped
    // Keep only supervisor-owned events. Child output can contain account or route data.
    public private(set) var recentEvents: [Phase] = []
    private let launch: Launch?
    private let requiredDataDirectory: URL?
    private let initialBackoff: Duration
    private let terminationGrace: Duration
    private let session: URLSession
    private var lifecycle: Task<Void, Never>?
    private var child: Process?
    private var generation = 0

    public init(dataDirectory: URL = OpenCodeProxySupervisor.defaultDataDirectory) {
        self.init(dataDirectory: dataDirectory, launch: Launch.bundled(in: Bundle.main.resourceURL),
                  requiredDataDirectory: Self.defaultDataDirectory.standardizedFileURL)
    }

    init(dataDirectory: URL, launch: Launch?, initialBackoff: Duration = .seconds(1),
         requiredDataDirectory: URL? = nil, terminationGrace: Duration = .seconds(13)) {
        self.dataDirectory = dataDirectory.standardizedFileURL
        self.launch = launch
        self.requiredDataDirectory = requiredDataDirectory
        self.initialBackoff = initialBackoff
        self.terminationGrace = terminationGrace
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
        // Keep the lifecycle reserved if shutdown could not confirm the child's exit.
        guard generation == stoppingGeneration, child?.isRunning != true else { return }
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

    private func supervise(_ launch: Launch, port: Int) async {
        var backoff = initialBackoff
        while !Task.isCancelled {
            publish(.starting)
            let start = ContinuousClock.now
            if let child = try? spawn(launch, port: port) {
                self.child = child
                await monitor(child, launch: launch, port: port)
                guard await Self.reap(child, grace: terminationGrace) else { return }
                self.child = nil
            }
            guard !Task.isCancelled else { return }
            publish(.retrying)
            if start.duration(to: .now) >= .seconds(30) { backoff = initialBackoff }
            do { try await Task.sleep(for: backoff) } catch { return }
            backoff = min(backoff * 2, .seconds(30))
        }
    }

    private func spawn(_ launch: Launch, port: Int) throws -> Process {
        try Self.requireAvailablePort(port)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "umask 077 && exec \"$@\"", "local-proxy", launch.executable.path] + launch.arguments
        child.currentDirectoryURL = dataDirectory
        var environment = [
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "TMPDIR": dataDirectory.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        ]
        environment[launch.stateDirectoryEnvironment] = dataDirectory.path
        if launch.productionPort == nil { environment["CODEXSWAP_PROXY_TEST_PORT"] = String(port) }
        child.environment = environment
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        return child
    }

    private func monitor(_ child: Process, launch: Launch, port: Int) async {
        let startupDeadline = ContinuousClock.now + .seconds(12)
        var lastResponse: ContinuousClock.Instant?
        while child.isRunning && !Task.isCancelled {
            if ownsEndpoint(child, launch: launch, port: port), let health = await health(launch: launch, port: port),
               child.isRunning, !Task.isCancelled {
                lastResponse = .now
                publish(health.readiness.ready ? .ready : .listening)
            } else if .now >= lastResponse.map({ $0 + .seconds(12) }) ?? startupDeadline {
                return
            }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
    }

    private func ownsEndpoint(_ child: Process, launch: Launch, port: Int) -> Bool {
        let instanceFile = dataDirectory.appendingPathComponent(launch.statusFile)
        let fd = open(instanceFile.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 4096,
              let bytes = try? file.read(upToCount: 4096),
              let instance = try? JSONDecoder().decode(Instance.self, from: bytes) else { return false }
        return instance.service == launch.service && instance.pid == child.processIdentifier &&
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

    private static func reap(_ child: Process, grace: Duration) async -> Bool {
        if child.isRunning { child.terminate() }
        // Foundation reaps the child. Poll for that exit even when supervision was cancelled.
        return await Task.detached {
            if await waitForExit(child, timeout: grace) { return true }
            if child.isRunning { _ = kill(child.processIdentifier, SIGKILL) }
            return await waitForExit(child, timeout: .seconds(1))
        }.value
    }

    private static func waitForExit(_ child: Process, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while child.isRunning && .now < deadline { try? await Task.sleep(for: .milliseconds(25)) }
        return !child.isRunning
    }
}

private final class LoopbackHealthDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
