import Foundation
import Darwin

struct OwnerCLICredentialRefresher: Sendable {
    private let binary: @Sendable () -> String?
    private let timeout: TimeInterval

    init(binary: @escaping @Sendable () -> String? = { CodexLauncher.resolveCodexBinary() }, timeout: TimeInterval = 30) {
        self.binary = binary
        self.timeout = min(max(timeout, 0), 30)
    }

    func refresh(home: URL) async -> Bool {
        guard let binary = binary(), !Task.isCancelled else { return false }
        let session = OwnerCLIRefreshSession(binary: binary, home: home, timeout: timeout)
        // Once launched, allow the owner to persist a rotated token within its timeout.
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: session.run())
            }
        }
    }
}

final class OwnerCLIRefreshSession: @unchecked Sendable {
    private let binary: String
    private let home: URL
    private let environment: [String: String]
    private let input = Pipe()
    private let output = Pipe()
    private let timeout: TimeInterval
    private let onGroupSignal: (@Sendable (pid_t, Int32) -> Void)?
    private var buffer = Data()
    private var receivedBytes = 0
    private var pid: pid_t = 0
    private var exitStatus: Int32?
    private var reaped = false

    init(
        binary: String,
        home: URL,
        timeout: TimeInterval,
        onGroupSignal: (@Sendable (pid_t, Int32) -> Void)? = nil
    ) {
        self.timeout = timeout
        self.binary = binary
        self.home = home
        self.onGroupSignal = onGroupSignal
        var environment = ProcessInfo.processInfo.environment
        environment["CODEX_HOME"] = home.standardizedFileURL.path
        environment["PATH"] = ProcessWarmupRunner.executableSearchPath(binary: binary, inheritedPath: environment["PATH"])
        self.environment = environment
    }

    func run() -> Bool {
        defer {
            try? input.fileHandleForWriting.close()
            stop()
            try? input.fileHandleForReading.close()
            try? output.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        guard spawn() else { return false }
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        let descriptor = output.fileHandleForReading.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        guard send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "codexswap", "version": "0.1"]]]),
              response(id: 1, deadline: deadline) != nil,
              send(["method": "initialized"]),
              send(["id": 2, "method": "account/read", "params": ["refreshToken": true]]),
              let result = response(id: 2, deadline: deadline),
              let account = result["account"] as? [String: Any],
              account["type"] as? String == "chatgpt" else { return false }
        try? input.fileHandleForWriting.close()
        let exitDeadline = min(deadline, ProcessInfo.processInfo.systemUptime + 5)
        while isRunning, ProcessInfo.processInfo.systemUptime < exitDeadline {
            usleep(10_000)
        }
        return !isRunning && exitedCleanly
    }

    private func send(_ message: [String: Any]) -> Bool {
        guard isRunning,
              var data = try? JSONSerialization.data(withJSONObject: message) else { return false }
        data.append(0x0A)
        do {
            try input.fileHandleForWriting.write(contentsOf: data)
            return true
        } catch { return false }
    }

    private func response(id: Int, deadline: TimeInterval) -> [String: Any]? {
        while ProcessInfo.processInfo.systemUptime < deadline {
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
                guard message["id"] as? Int == id else { continue }
                guard message["error"] == nil else { return nil }
                return message["result"] as? [String: Any]
            }
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let milliseconds = Int32(min(50, max(0, (deadline - ProcessInfo.processInfo.systemUptime) * 1_000)))
            let ready = poll(&descriptor, 1, milliseconds)
            if ready < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if ready == 0 { continue }
            var bytes = [UInt8](repeating: 0, count: 8_192)
            let count = bytes.withUnsafeMutableBytes {
                Darwin.read(descriptor.fd, $0.baseAddress, $0.count)
            }
            if count < 0, errno == EAGAIN || errno == EINTR { continue }
            guard count > 0 else { return nil }
            receivedBytes += count
            guard receivedBytes <= 1_048_576 else { return nil }
            buffer.append(contentsOf: bytes.prefix(count))
        }
        return nil
    }

    func stop() {
        guard pid > 0, !reaped else { return }
        defer { reapLeader() }
        // Keep the leader unreaped until process-group teardown completes so the kernel
        // pins both PID and PGID and cannot reuse PGID for an unrelated process group.
        if groupHasLiveProcesses {
            signalGroup(SIGTERM)
            let deadline = ProcessInfo.processInfo.systemUptime + 0.2
            while !reaped, groupHasLiveProcesses, ProcessInfo.processInfo.systemUptime < deadline {
                usleep(10_000)
            }
            if !reaped, groupHasLiveProcesses {
                signalGroup(SIGKILL)
                let killDeadline = ProcessInfo.processInfo.systemUptime + 0.2
                while !reaped, groupHasLiveProcesses, ProcessInfo.processInfo.systemUptime < killDeadline {
                    usleep(10_000)
                }
            }
        }
    }

    private func signalGroup(_ signal: Int32) {
        guard pid > 0, !reaped else { return }
        onGroupSignal?(pid, signal)
        _ = Darwin.killpg(pid, signal)
    }

    private func reapLeader() {
        guard pid > 0, !reaped else { return }
        var status: Int32 = 0
        while true {
            let result = waitpid(pid, &status, 0)
            if result == pid {
                if exitStatus == nil { exitStatus = status }
                reaped = true
                return
            }
            if result == -1, errno == EINTR { continue }
            if exitStatus == nil { exitStatus = -1 }
            reaped = true
            return
        }
    }

    private var groupHasLiveProcesses: Bool {
        guard pid > 0, !reaped else { return false }
        if isRunning { return true }
        guard !reaped else { return false }
        return Self.hasLiveNonLeaderGroupMembers(pgid: pid)
    }

    private static func hasLiveNonLeaderGroupMembers(pgid: pid_t) -> Bool {
        guard pgid > 0 else { return false }
        let stride = MemoryLayout<pid_t>.stride
        errno = 0
        let estimatedBytes = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(pgid), nil, 0)
        let estimateErrno = errno
        if estimatedBytes < 0 {
            return estimateErrno != ESRCH
        }
        if estimatedBytes == 0 {
            return estimateErrno != 0 && estimateErrno != ESRCH
        }
        var capacity = min(max(Int(estimatedBytes) / stride + 32, 64), 65_536)
        for _ in 0..<3 {
            var pids = [pid_t](repeating: 0, count: capacity)
            var actualErrno: Int32 = 0
            let actualBytes = pids.withUnsafeMutableBytes { buffer -> Int32 in
                errno = 0
                let result = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(pgid), buffer.baseAddress, Int32(buffer.count))
                if result <= 0 { actualErrno = errno }
                return result
            }
            if actualBytes < 0 {
                return actualErrno != ESRCH
            }
            if actualBytes == 0 {
                return actualErrno != 0 && actualErrno != ESRCH
            }
            let count = min(Int(actualBytes) / stride, capacity)
            if pids.prefix(count).contains(where: { $0 > 0 && $0 != pgid }) {
                return true
            }
            if count < capacity {
                return false
            }
            capacity = min(capacity * 2, 65_536)
        }
        return true
    }

    private var isRunning: Bool {
        guard pid > 0, !reaped, exitStatus == nil else { return false }
        while true {
            var info = siginfo_t()
            let result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
            if result == 0 {
                if info.si_pid == pid {
                    exitStatus = Self.waitStatus(from: info)
                    return false
                }
                return true
            }
            if errno == EINTR { continue }
            if errno == ECHILD {
                exitStatus = -1
                reaped = true
                return false
            }
            return true
        }
    }

    private static func waitStatus(from info: siginfo_t) -> Int32 {
        if info.si_code == CLD_EXITED {
            let code = info.si_status & 0xff
            if info.si_status != 0 && code == 0 {
                return 1 << 8
            }
            return code << 8
        }
        let signal = info.si_status & 0x7f
        return signal != 0 ? signal : -1
    }

    private var exitedCleanly: Bool {
        guard let status = exitStatus else { return false }
        return (status & 0x7f) == 0 && ((status >> 8) & 0xff) == 0
    }

    private func spawn() -> Bool {
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return false }
        defer { posix_spawn_file_actions_destroy(&actions) }
        let nullFD = Darwin.open("/dev/null", O_WRONLY | O_CLOEXEC)
        guard nullFD >= 0 else { return false }
        defer { Darwin.close(nullFD) }
        guard posix_spawn_file_actions_adddup2(&actions, input.fileHandleForReading.fileDescriptor, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, output.fileHandleForWriting.fileDescriptor, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, nullFD, STDERR_FILENO) == 0,
              posix_spawn_file_actions_addclose(&actions, input.fileHandleForReading.fileDescriptor) == 0,
              posix_spawn_file_actions_addclose(&actions, input.fileHandleForWriting.fileDescriptor) == 0,
              posix_spawn_file_actions_addclose(&actions, output.fileHandleForReading.fileDescriptor) == 0,
              posix_spawn_file_actions_addclose(&actions, output.fileHandleForWriting.fileDescriptor) == 0,
              posix_spawn_file_actions_addchdir_np(&actions, home.path) == 0 else { return false }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return false }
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
              posix_spawnattr_setpgroup(&attributes, 0) == 0 else { return false }
        return withCStringArray([binary, "app-server"]) { argv in
            withCStringArray(environment.keys.sorted().map { "\($0)=\(environment[$0] ?? "")" }) { envp in
                posix_spawn(&pid, binary, &actions, &attributes, argv, envp) == 0 && pid > 0
            }
        }
    }

    private func withCStringArray(_ values: [String], _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Bool) -> Bool {
        var allocated: [UnsafeMutablePointer<CChar>] = []
        defer { allocated.forEach { free($0) } }
        for value in values {
            guard let pointer = strdup(value) else { return false }
            allocated.append(pointer)
        }
        var pointers = allocated.map(Optional.some) + [nil]
        return pointers.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
    }
}
