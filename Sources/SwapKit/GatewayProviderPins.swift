import Darwin
import Foundation

public struct GatewayProviderPinRecord: Codable, Equatable, Sendable {
    public let memberKey: String
    public let previousPriority: Int
    public let pinnedPriority: Int

    public init(memberKey: String, previousPriority: Int, pinnedPriority: Int) {
        self.memberKey = memberKey
        self.previousPriority = max(0, previousPriority)
        self.pinnedPriority = max(1, pinnedPriority)
    }
}

public enum GatewayProviderPinToggleResult: Equatable, Sendable {
    case pinned(providerID: String, memberKey: String, pinnedPriority: Int)
    case unpinned(providerID: String, memberKey: String, restoredPriority: Int)
}

public struct GatewayProviderPinStore: Sendable {
    public static let maxPinPriority = 1_000_000

    private typealias Pins = [String: GatewayProviderPinRecord]
    private static let maximumSnapshotBytes = 4 * 1024 * 1024
    private let fileURL: URL?
    public private(set) var pinsByProvider: [String: GatewayProviderPinRecord]

    public init(url: URL? = AppPaths.gatewayProviderPinsFile()) {
        fileURL = url
        pinsByProvider = url.flatMap(Self.load) ?? [:]
    }

    public static func normalizeProviderID(_ raw: String) -> String {
        GatewayProviderQuotaService.normalizeProviderID(raw)
    }

    @discardableResult
    public mutating func reload() -> Bool {
        guard let fileURL else { return true }
        guard let loaded = Self.load(from: fileURL) else { return false }
        pinsByProvider = loaded
        return true
    }

    /// Reads an atomic snapshot without taking the writer lock.
    public func reloaded() async -> Self? {
        await Task.detached { [self] in
            var store = self
            return store.reload() ? store : nil
        }.value
    }

    public func record(forProvider providerID: String) -> GatewayProviderPinRecord? {
        pinsByProvider[Self.normalizeProviderID(providerID)]
    }

    /// Returns the saved member key when an enabled, managed account still meets its
    /// pinned priority and outranks every other enabled account for the provider.
    public func verifiedPinnedMemberKey(
        forProvider providerID: String,
        in accounts: [GatewayAccount]
    ) -> String? {
        let provider = Self.normalizeProviderID(providerID)
        guard let record = pinsByProvider[provider] else { return nil }
        let enabledAccounts = accounts.filter {
            $0.disabled != true && Self.normalizeProviderID($0.provider) == provider
        }
        guard let target = enabledAccounts.first(where: { $0.stableGroupKey == record.memberKey && $0.canManage }) else {
            return nil
        }

        let targetPriority = max(0, target.priority ?? 0)
        guard targetPriority >= record.pinnedPriority,
              enabledAccounts.allSatisfy({
                  $0.stableGroupKey == record.memberKey || max(0, $0.priority ?? 0) < targetPriority
              }) else { return nil }
        return record.memberKey
    }

    /// Keeps a positive priority that already outranks the enabled peers. Otherwise,
    /// raises it above the highest peer after accounting for any restored priority.
    public static func nextPinnedPriority(
        for target: GatewayAccount,
        in providerAccounts: [GatewayAccount],
        replacing existingRecord: GatewayProviderPinRecord?
    ) -> Int? {
        let targetPriority = max(0, target.priority ?? 0)
        var maxOtherPriority = 0
        for peer in providerAccounts where peer.stableGroupKey != target.stableGroupKey {
            let isReplaced = existingRecord?.memberKey == peer.stableGroupKey
            guard peer.disabled != true || isReplaced else { continue }
            let priority = isReplaced ? (existingRecord?.previousPriority ?? 0) : max(0, peer.priority ?? 0)
            maxOtherPriority = max(maxOtherPriority, priority)
        }
        if targetPriority > maxOtherPriority && targetPriority >= 1 { return targetPriority }
        guard maxOtherPriority < maxPinPriority else { return nil }
        return maxOtherPriority + 1
    }

    @discardableResult
    public mutating func setRecord(_ record: GatewayProviderPinRecord, forProvider providerID: String) -> Bool {
        let provider = Self.normalizeProviderID(providerID)
        return mutate { $0[provider] = record }
    }

    @discardableResult
    public mutating func removeRecord(forProvider providerID: String) -> Bool {
        let provider = Self.normalizeProviderID(providerID)
        return mutate { $0[provider] = nil }
    }

    /// Refuses to overwrite a provider record changed since the transaction began.
    public mutating func replaceRecord(
        forProvider providerID: String, expected: GatewayProviderPinRecord?, with record: GatewayProviderPinRecord?
    ) -> Bool {
        let provider = Self.normalizeProviderID(providerID)
        var matched = false
        let saved = mutate {
            guard $0[provider] == expected else { return }
            matched = true
            $0[provider] = record
        }
        return saved && matched
    }

    /// A matching record is removed from the latest snapshot. An absent or different
    /// record is a successful no-op.
    @discardableResult
    public mutating func removeIfMatches(memberKey: String, providerID: String) -> Bool {
        let provider = Self.normalizeProviderID(providerID)
        return mutate {
            if $0[provider]?.memberKey == memberKey {
                $0[provider] = nil
            }
        }
    }

    private mutating func mutate(_ change: (inout Pins) -> Void) -> Bool {
        guard let fileURL else {
            change(&pinsByProvider)
            return true
        }

        let directory = fileURL.deletingLastPathComponent()
        var directoryFD = Self.openDirectory(directory)
        if directoryFD < 0 && errno == ENOENT {
            try? FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            directoryFD = Self.openDirectory(directory)
        }
        guard directoryFD >= 0 else { return false }
        defer { _ = Darwin.close(directoryFD) }
        guard fchmod(directoryFD, 0o700) == 0 else { return false }

        let fileName = fileURL.lastPathComponent
        let lockFD = Darwin.openat(
            directoryFD, ".\(fileName).lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600
        )
        guard lockFD >= 0 else { return false }
        defer { _ = Darwin.close(lockFD) }
        var lockInfo = stat()
        guard fstat(lockFD, &lockInfo) == 0, Self.isPrivateRegularFile(lockInfo),
              fchmod(lockFD, 0o600) == 0 else { return false }
        guard Self.acquireWriterLock(lockFD) else { return false }
        defer { _ = flock(lockFD, LOCK_UN) }

        // Apply the mutation to the on-disk snapshot so stale stores cannot undo other writes.
        guard let latest = Self.load(fileName, in: directoryFD) else { return false }
        var updated = latest
        change(&updated)
        guard updated == latest || Self.writeAtomically(updated, as: fileName, in: directoryFD) else { return false }
        pinsByProvider = updated
        return true
    }

    private static func acquireWriterLock(_ fd: Int32) -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + .milliseconds(250)
        repeat {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return true }
            guard errno == EWOULDBLOCK || errno == EINTR else { return false }
            usleep(5_000)
        } while clock.now < deadline
        return false
    }

    private static func openDirectory(_ url: URL) -> Int32 {
        let path = url.path
        let directoryPath = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        let fd = Darwin.open(directoryPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return -1 }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == geteuid(),
              (info.st_mode & 0o022) == 0 else {
            _ = Darwin.close(fd)
            errno = EACCES
            return -1
        }
        return fd
    }

    private static func isPrivateRegularFile(_ info: stat) -> Bool {
        (info.st_mode & S_IFMT) == S_IFREG && info.st_uid == geteuid() && (info.st_mode & 0o077) == 0
    }

    private static func load(from url: URL) -> Pins? {
        let directoryFD = openDirectory(url.deletingLastPathComponent())
        guard directoryFD >= 0 else { return errno == ENOENT ? [:] : nil }
        defer { _ = Darwin.close(directoryFD) }
        return load(url.lastPathComponent, in: directoryFD)
    }

    private static func load(_ fileName: String, in directoryFD: Int32) -> Pins? {
        let fd = Darwin.openat(directoryFD, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? [:] : nil }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard fstat(fd, &info) == 0, isPrivateRegularFile(info),
              info.st_size <= off_t(maximumSnapshotBytes),
              let data = try? handle.read(upToCount: maximumSnapshotBytes + 1),
              data.count <= maximumSnapshotBytes,
              let decoded = try? JSONDecoder().decode(Pins.self, from: data) else { return nil }

        var normalized: Pins = [:]
        // Exact canonical keys take precedence over aliases, with stable ordering among aliases.
        for key in decoded.keys.sorted() {
            let provider = normalizeProviderID(key)
            if key == provider || normalized[provider] == nil {
                normalized[provider] = decoded[key]
            }
        }
        return normalized
    }

    private static func writeAtomically(_ pins: Pins, as fileName: String, in directoryFD: Int32) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(pins), data.count <= maximumSnapshotBytes else { return false }

        let temporary = ".\(fileName).\(UUID().uuidString).tmp"
        let fd = Darwin.openat(directoryFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        let wroteAll = fchmod(fd, 0o600) == 0 && data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return buffer.isEmpty }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
        let closed = Darwin.close(fd) == 0
        if wroteAll && closed && Darwin.renameat(directoryFD, temporary, directoryFD, fileName) == 0 {
            return true
        }
        _ = Darwin.unlinkat(directoryFD, temporary, 0)
        return false
    }
}
