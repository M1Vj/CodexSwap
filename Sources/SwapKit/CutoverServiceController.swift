import Darwin
import Foundation

protocol CutoverServiceControlling: Sendable {
    func isLoaded(_ label: String) async throws -> Bool
    func isDisabled(_ label: String) async throws -> Bool
    func disable(_ label: String) async throws
    func enable(_ label: String) async throws
    func bootout(_ label: String) async throws
    func bootstrap(_ plistPath: String) async throws
}

struct LaunchdCutoverController: CutoverServiceControlling {
    struct CommandOutput: Sendable {
        let status: Int32
        let stdout: String
    }

    let uid: uid_t
    let runCommand: @Sendable ([String]) async throws -> CommandOutput

    init(
        uid: uid_t = getuid(),
        runCommand: @escaping @Sendable ([String]) async throws -> CommandOutput = Self.launchWithOutput
    ) {
        self.uid = uid
        self.runCommand = runCommand
    }

    init(uid: uid_t = getuid(), run: @escaping @Sendable ([String]) async throws -> Int32) {
        self.uid = uid
        self.runCommand = { args in
            CommandOutput(status: try await run(args), stdout: "")
        }
    }

    private var domain: String { "gui/\(uid)" }

    func isLoaded(_ label: String) async throws -> Bool {
        switch try await runCommand(["print", "\(domain)/\(label)"]).status {
        case 0: true
        case 113: false // launchd's service-not-found status
        default: throw CutoverError.serviceUnavailable
        }
    }

    func isDisabled(_ label: String) async throws -> Bool {
        let result: CommandOutput
        do {
            result = try await runCommand(["print-disabled", domain])
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as CutoverError {
            throw error
        } catch {
            throw CutoverError.serviceUnavailable
        }
        guard result.status == 0 else { throw CutoverError.serviceUnavailable }
        return try Self.parseDisabled(label, from: result.stdout)
    }

    func disable(_ label: String) async throws {
        guard try await runCommand(["disable", "\(domain)/\(label)"]).status == 0 else { throw CutoverError.serviceUnavailable }
    }

    func enable(_ label: String) async throws {
        guard try await runCommand(["enable", "\(domain)/\(label)"]).status == 0 else { throw CutoverError.serviceUnavailable }
    }

    func bootout(_ label: String) async throws {
        guard try await runCommand(["bootout", "\(domain)/\(label)"]).status == 0 else { throw CutoverError.serviceUnavailable }
    }

    func bootstrap(_ plistPath: String) async throws {
        guard try await runCommand(["bootstrap", domain, plistPath]).status == 0 else { throw CutoverError.serviceUnavailable }
    }

    static func parseDisabled(_ label: String, from output: String) throws -> Bool {
        let entryPrefix = "\"\(label)\" => "
        var inDisabledBlock = false
        var sawClosedBlock = false
        var isDisabled = false
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if !inDisabledBlock {
                if trimmed == "disabled services = {}" {
                    sawClosedBlock = true
                    break
                }
                if trimmed == "disabled services = {" {
                    inDisabledBlock = true
                }
                continue
            }
            if trimmed == "}" {
                sawClosedBlock = true
                break
            }
            if trimmed.hasPrefix(entryPrefix) {
                switch trimmed.dropFirst(entryPrefix.count) {
                case "disabled", "true":
                    isDisabled = true
                case "enabled", "false":
                    isDisabled = false
                default:
                    throw CutoverError.serviceUnavailable
                }
            }
        }
        guard sawClosedBlock else { throw CutoverError.serviceUnavailable }
        return isDisabled
    }

    static func launch(_ arguments: [String]) async throws -> Int32 {
        try await launchWithOutput(arguments).status
    }

    static func launchWithOutput(_ arguments: [String]) async throws -> CommandOutput {
        let captureOutput = arguments.first == "print-disabled"
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        child.arguments = arguments
        child.standardInput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice

        var stdoutPipe: Pipe?
        if captureOutput {
            let pipe = Pipe()
            let readFD = pipe.fileHandleForReading.fileDescriptor
            let writeFD = pipe.fileHandleForWriting.fileDescriptor
            for fd in [readFD, writeFD] {
                let flags = fcntl(fd, F_GETFD)
                guard flags >= 0, fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0 else {
                    try? pipe.fileHandleForReading.close()
                    try? pipe.fileHandleForWriting.close()
                    throw CutoverError.serviceUnavailable
                }
            }
            let statusFlags = fcntl(readFD, F_GETFL)
            if statusFlags >= 0 { _ = fcntl(readFD, F_SETFL, statusFlags | O_NONBLOCK) }
            child.standardOutput = pipe
            stdoutPipe = pipe
        } else {
            child.standardOutput = FileHandle.nullDevice
        }

        do {
            try child.run()
        } catch {
            try? stdoutPipe?.fileHandleForReading.close()
            try? stdoutPipe?.fileHandleForWriting.close()
            throw CutoverError.serviceUnavailable
        }
        try? stdoutPipe?.fileHandleForWriting.close()
        defer { try? stdoutPipe?.fileHandleForReading.close() }

        var outputData = Data()
        var outputUnreadable = false
        let maxOutputBytes = 1_048_576
        let readFD = stdoutPipe?.fileHandleForReading.fileDescriptor ?? -1
        let deadline = ContinuousClock.now + .seconds(8)
        while child.isRunning {
            if captureOutput, !drainPipe(fd: readFD, into: &outputData, maxBytes: maxOutputBytes) {
                outputUnreadable = true
            }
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
        if captureOutput, !drainPipe(fd: readFD, into: &outputData, maxBytes: maxOutputBytes) {
            outputUnreadable = true
        }
        guard child.terminationReason == .exit else { throw CutoverError.serviceUnavailable }
        let stdout: String
        if captureOutput {
            guard !outputUnreadable, let decoded = String(data: outputData, encoding: .utf8) else {
                throw CutoverError.serviceUnavailable
            }
            stdout = decoded
        } else {
            stdout = ""
        }
        return CommandOutput(status: child.terminationStatus, stdout: stdout)
    }

    private static func drainPipe(fd: Int32, into output: inout Data, maxBytes: Int) -> Bool {
        guard fd >= 0 else { return false }
        var chunk = [UInt8](repeating: 0, count: 4_096)
        var ok = true
        while true {
            let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                let remaining = maxBytes - output.count
                if count <= remaining {
                    output.append(contentsOf: chunk.prefix(count))
                } else {
                    if remaining > 0 {
                        output.append(contentsOf: chunk.prefix(remaining))
                    }
                    ok = false
                }
            } else if count == 0 {
                return ok
            } else {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return ok }
                return false
            }
        }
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
