import Darwin
import Foundation

protocol CutoverServiceControlling: Sendable {
    func isLoaded(_ label: String) async throws -> Bool
    func bootout(_ label: String) async throws
    func bootstrap(_ plistPath: String) async throws
}

struct LaunchdCutoverController: CutoverServiceControlling {
    let uid: uid_t
    let run: @Sendable ([String]) async throws -> Int32

    init(uid: uid_t = getuid(), run: @escaping @Sendable ([String]) async throws -> Int32 = Self.launch) {
        self.uid = uid
        self.run = run
    }

    private var domain: String { "gui/\(uid)" }

    func isLoaded(_ label: String) async throws -> Bool {
        switch try await run(["print", "\(domain)/\(label)"]) {
        case 0: true
        case 113: false // launchd's service-not-found status
        default: throw CutoverError.serviceUnavailable
        }
    }

    func bootout(_ label: String) async throws {
        guard try await run(["bootout", "\(domain)/\(label)"]) == 0 else { throw CutoverError.serviceUnavailable }
    }

    func bootstrap(_ plistPath: String) async throws {
        guard try await run(["bootstrap", domain, plistPath]) == 0 else { throw CutoverError.serviceUnavailable }
    }

    static func launch(_ arguments: [String]) async throws -> Int32 {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        child.arguments = arguments
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        let deadline = ContinuousClock.now + .seconds(8)
        while child.isRunning {
            guard !Task.isCancelled, .now < deadline else {
                child.terminate()
                let grace = ContinuousClock.now + .milliseconds(300)
                while child.isRunning && .now < grace {
                    try? await Task.detached { try await Task.sleep(for: .milliseconds(30)) }.value
                }
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
                throw CutoverError.timeout
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard child.terminationReason == .exit else { throw CutoverError.serviceUnavailable }
        return child.terminationStatus
    }
}

enum CutoverPorts {
    static func isFree(_ port: Int) -> Bool {
        guard !isListening(port) else { return false }
        do { try OpenCodeProxySupervisor.requireAvailablePort(port); return true }
        catch { return false }
    }

    static func isListening(_ port: Int) -> Bool {
        guard (1...65_535).contains(port) else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return false }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&event, 1, 150) == 1 else { return false }
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 && error == 0
    }
}
