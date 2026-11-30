import Darwin
import Foundation

/// Redact complete lines before writing so a pipe read that splits a secret is safe.
final class GatewayProcessLog: @unchecked Sendable {
    private let lock = NSLock()
    private let file: FileHandle
    private let secrets: [String]
    private let maxBytes: Int
    private var line: Data = Data()
    private var droppingLine = false

    init(url: URL, secrets: [String], maxBytes: Int = 256 * 1024) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw GatewayError.settingsUnavailable }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFREG,
              fchmod(fd, S_IRUSR | S_IWUSR) == 0 else { throw GatewayError.settingsUnavailable }
        self.secrets = secrets.filter { !$0.isEmpty }
        self.maxBytes = maxBytes
        if try file.seekToEnd() > UInt64(maxBytes) {
            try file.truncate(atOffset: 0)
            try file.seek(toOffset: 0)
        }
    }

    func consume(_ bytes: Data) {
        lock.withLock {
            for byte in bytes {
                if byte == 10 {
                    flushLine()
                } else if !droppingLine {
                    if line.count == min(maxBytes, 16 * 1024) {
                        line.removeAll(keepingCapacity: true)
                        droppingLine = true
                    } else {
                        line.append(byte)
                    }
                }
            }
        }
    }

    func finish() {
        lock.withLock {
            if !line.isEmpty || droppingLine { flushLine() }
        }
    }

    private func flushLine() {
        var text = droppingLine ? "[overlong log line omitted]" : String(decoding: line, as: UTF8.self)
        line.removeAll(keepingCapacity: true)
        droppingLine = false
        for secret in secrets { text = text.replacingOccurrences(of: secret, with: "[redacted]") }
        text = text.replacingOccurrences(
            of: #"(?i)(\bBearer\s+|\b(?:(?:api|secret)[-_ ]?key|(?:access|refresh|id|device)[-_ ]?token|user[-_ ]?code|password)["']?\s*[:=]\s*["']?)[^\s"',;]+"#,
            with: "$1[redacted]", options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #"\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b"#,
            with: "[redacted]", options: .regularExpression
        )
        let data = Data((text + "\n").utf8)
        guard data.count <= maxBytes else { return }
        do {
            if try file.offset() + UInt64(data.count) > UInt64(maxBytes) {
                try file.truncate(atOffset: 0)
                try file.seek(toOffset: 0)
            }
            try file.write(contentsOf: data)
        } catch {
            // A diagnostic sink failure does not interrupt pipe draining.
        }
    }
}
