import CryptoKit
import Darwin
import Foundation

public enum GatewayImportError: String, LocalizedError, Sendable {
    case sourceUnavailable
    case destinationUnavailable
    case cutoverRequired
    case planChanged
    case writeFailed

    public var errorDescription: String? {
        switch self {
        case .sourceUnavailable: "The import source could not be read."
        case .destinationUnavailable: "The managed gateway auth directory could not be inspected."
        case .cutoverRequired: "Import requires a cutover with both credential refreshers stopped."
        case .planChanged: "The source or gateway credentials changed. Generate a new import plan."
        case .writeFailed: "A credential could not be saved. Generate a new plan before retrying."
        }
    }
}

public struct GatewayAccountImporter: Sendable {
    public enum Source: Equatable, Sendable {
        case codexswap
        case external(URL)

        var label: String {
            switch self {
            case .codexswap: "codexswap"
            case .external: "external"
            }
        }

        static func parse(_ value: String) -> Self? {
            if value == "codexswap" { return .codexswap }
            let home = FileManager.default.homeDirectoryForCurrentUser
            if value == "external" { return .external(home.appendingPathComponent(".cli-proxy-api", isDirectory: true)) }
            let prefix = "external:"
            guard value.hasPrefix(prefix) else { return nil }
            let path = String(value.dropFirst(prefix.count))
            guard !path.isEmpty, !path.contains("\0") else { return nil }
            return .external(URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true))
        }
    }

    /// The caller supplies this after stopping both the source refresher(s)
    /// and the embedded gateway and keeps them stopped throughout apply.
    public struct CutoverContext: Sendable {
        let stoppedSource: Source
        let stoppedGatewayDataDirectory: URL

        public init(stoppedSource: Source, stoppedGatewayDataDirectory: URL) {
            self.stoppedSource = stoppedSource
            self.stoppedGatewayDataDirectory = stoppedGatewayDataDirectory.standardizedFileURL
        }
    }

    public struct Plan: Sendable, CustomReflectable {
        public struct Account: Codable, Equatable, Sendable {
            public enum Disposition: String, Codable, Sendable {
                case ready, alreadyPresent, conflict, skipped
            }

            public let reference: Int
            public let provider: String?
            public let email: String?
            public let disposition: Disposition
            public let reason: String?
        }

        public struct Report: Codable, Equatable, Sendable {
            public let schemaVersion = 1
            public let dryRun = true
            public let source: String
            public let accounts: [Account]

            private enum CodingKeys: String, CodingKey { case schemaVersion, dryRun, source, accounts }
        }

        public let report: Report
        fileprivate let source: Source
        fileprivate let destination: URL
        fileprivate let signature: [Fingerprint]
        let cutoverEntries: [CutoverEntry]
        public var customMirror: Mirror { Mirror(self, children: ["report": report]) }
    }

    struct CutoverEntry: Codable, Equatable, Sendable {
        let name: String
        let provider: String
        let identity: String?
        let codexID: String?
        let digest: Data
    }

    fileprivate struct Fingerprint: Equatable, Sendable {
        let name: String
        let digest: SHA256Digest
    }

    private struct Candidate {
        let name: String?
        let provider: String?
        let email: String?
        let data: Data?
        let codexID: String?
        let reason: String?

        init(name: String? = nil, provider: String? = nil, email: String? = nil, data: Data? = nil,
             codexID: String? = nil, reason: String? = nil) {
            self.name = name
            self.provider = provider
            self.email = email
            self.data = data
            self.codexID = codexID
            self.reason = reason
        }

        var identity: String? {
            guard let provider, let email else { return nil }
            return provider + ":" + email.lowercased()
        }
    }

    private let accountStoreFile: URL
    private let gatewayDataDirectory: URL
    private let knownProviders: Set<String>
    private var destination: URL { gatewayDataDirectory.appendingPathComponent("auth", isDirectory: true) }

    public init(accountStoreFile: URL = AppPaths.storeFile(),
                gatewayDataDirectory: URL = GatewaySupervisor.defaultDataDirectory,
                pluginProviders: [GatewayOAuthProvider] = []) {
        self.accountStoreFile = accountStoreFile
        self.gatewayDataDirectory = gatewayDataDirectory.standardizedFileURL
        knownProviders = Set((GatewayOAuthProvider.builtIn + pluginProviders).map { $0.id.lowercased() })
            .union(["gemini-cli", "vertex", "anthropic"])
    }

    public func plan(_ source: Source) throws -> Plan {
        try prepare(source).plan
    }

    func applyForCutover(_ plan: Plan) throws {
        try apply(plan, cutover: .init(stoppedSource: plan.source, stoppedGatewayDataDirectory: gatewayDataDirectory))
    }

    func retireCutoverImports(_ entries: [CutoverEntry], mayHaveRefreshed: Bool, archive: URL) throws {
        let fd = open(destination.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return }
        guard fd >= 0 else { throw CutoverError.credentialHealth }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            throw CutoverError.credentialHealth
        }
        try CutoverFiles.prepareDirectory(archive)
        let archiveFD = open(archive.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard archiveFD >= 0 else { throw CutoverError.credentialHealth }
        defer { close(archiveFD) }
        for entry in entries {
            guard GatewayAccountManagement.safeCredentialName(entry.name) == entry.name else { throw CutoverError.unsafeJournal }
            if fstatat(fd, entry.name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { continue }
                throw CutoverError.credentialHealth
            }
            let candidate = externalCandidate(destination.appendingPathComponent(entry.name))
            guard let data = candidate.data,
                  Data(SHA256.hash(data: data)) == entry.digest ||
                    (mayHaveRefreshed && candidate.provider == entry.provider && candidate.identity == entry.identity
                        && candidate.codexID == entry.codexID && (entry.identity != nil || entry.codexID != nil)) else {
                throw CutoverError.credentialHealth
            }
            guard renameatx_np(fd, entry.name, archiveFD, entry.name, UInt32(RENAME_EXCL)) == 0 else {
                throw CutoverError.credentialHealth
            }
        }
    }

    /// Publishes each credential atomically at 0600. Existing files are never replaced.
    /// If interrupted, recalculate the plan; completed credentials become already present.
    @discardableResult
    public func apply(_ plan: Plan, cutover: CutoverContext? = nil) throws -> Int {
        guard let cutover, cutover.stoppedSource == plan.source,
              cutover.stoppedGatewayDataDirectory == gatewayDataDirectory,
              plan.destination == destination else { throw GatewayImportError.cutoverRequired }
        let current = try prepare(plan.source)
        let currentRows = current.plan.report.accounts
        let priorRows = plan.report.accounts
        guard current.plan.signature == plan.signature, currentRows.count == priorRows.count else {
            throw GatewayImportError.planChanged
        }
        for (updated, prior) in zip(currentRows, priorRows) where updated != prior {
            guard updated.reference == prior.reference, updated.provider == prior.provider, updated.email == prior.email,
                  updated.disposition == .alreadyPresent, prior.disposition == .ready else {
                throw GatewayImportError.planChanged
            }
        }
        let ready = zip(current.plan.report.accounts, current.candidates).compactMap { row, entry in
            row.disposition == .ready ? entry : nil
        }
        guard !ready.isEmpty else { return 0 }
        do {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { throw GatewayImportError.destinationUnavailable }
        let descriptor = open(destination.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw GatewayImportError.destinationUnavailable }
        defer { close(descriptor) }
        var directory = stat()
        guard fstat(descriptor, &directory) == 0, directory.st_uid == geteuid(),
              directory.st_mode & 0o777 == 0o700 else { throw GatewayImportError.destinationUnavailable }
        for entry in ready {
            guard let name = entry.name, let data = entry.data else { throw GatewayImportError.planChanged }
            try Self.publish(data, name: name, in: descriptor)
        }
        return ready.count
    }

    private func prepare(_ source: Source) throws -> (plan: Plan, candidates: [Candidate]) {
        let candidates: [Candidate]
        switch source {
        case .codexswap:
            guard let bytes = Self.readFile(accountStoreFile, limit: 64 * 1024 * 1024),
                  let store = try? JSONDecoder.codex.decode(StoreData.self, from: bytes) else {
                throw GatewayImportError.sourceUnavailable
            }
            candidates = store.accounts.map(codexCandidate)
        case .external(let directory):
            guard directory.resolvingSymlinksInPath().standardizedFileURL
                    != destination.resolvingSymlinksInPath().standardizedFileURL,
                  let files = Self.authFiles(in: directory, missingIsEmpty: false) else {
                throw GatewayImportError.sourceUnavailable
            }
            candidates = files.map { externalCandidate($0) }
        }
        guard let destinationFiles = Self.authFiles(in: destination, missingIsEmpty: true) else {
            throw GatewayImportError.destinationUnavailable
        }
        let existingNames = Dictionary(grouping: destinationFiles, by: { $0.lastPathComponent.lowercased() })
        let existing = destinationFiles.map(externalCandidate)
        let existingIdentities = Set(existing.compactMap(\.identity))
        let existingCodexIDs = Set(existing.compactMap(\.codexID))
        let eligible = candidates.filter { $0.data != nil }
        let byName = Dictionary(grouping: eligible.compactMap { $0.name?.lowercased() }, by: { $0 })
        let byIdentity = Dictionary(grouping: eligible.compactMap(\.identity), by: { $0 })
        let byCodexID = Dictionary(grouping: eligible.compactMap(\.codexID), by: { $0 })
        let rows: [Plan.Account] = candidates.enumerated().map { index, entry in
            let disposition: Plan.Account.Disposition
            let reason: String?
            if let name = entry.name, let data = entry.data {
                let key = name.lowercased()
                if (byName[key]?.count ?? 0) > 1 {
                    (disposition, reason) = (.conflict, "duplicateFilename")
                } else if entry.identity.map({ (byIdentity[$0]?.count ?? 0) > 1 }) == true {
                    (disposition, reason) = (.conflict, "duplicateEmail")
                } else if entry.codexID.map({ (byCodexID[$0]?.count ?? 0) > 1 }) == true {
                    (disposition, reason) = (.conflict, "duplicateAccount")
                } else if let matches = existingNames[key] {
                    if matches.count == 1, let match = matches.first, match.lastPathComponent == name,
                       Self.readFile(match, limit: Self.maxAuthBytes) == data {
                        (disposition, reason) = (.alreadyPresent, nil)
                    } else {
                        (disposition, reason) = (.conflict, "destinationFilenameExists")
                    }
                } else if entry.identity.map(existingIdentities.contains) == true || entry.codexID.map(existingCodexIDs.contains) == true {
                    (disposition, reason) = (.conflict, "destinationAccountExists")
                } else {
                    (disposition, reason) = (.ready, nil)
                }
            } else {
                (disposition, reason) = (.skipped, entry.reason)
            }
            return .init(reference: index + 1, provider: entry.provider, email: entry.email,
                         disposition: disposition, reason: reason)
        }
        let signature: [Fingerprint] = eligible.compactMap {
            guard let name = $0.name, let data = $0.data else { return nil }
            return .init(name: name, digest: SHA256.hash(data: data))
        }
        let report = Plan.Report(source: source.label, accounts: rows)
        let entries = zip(rows, candidates).compactMap { row, candidate -> CutoverEntry? in
            guard row.disposition == .ready || row.disposition == .alreadyPresent,
                  let data = candidate.data, let name = candidate.name, let provider = candidate.provider else { return nil }
            return .init(name: name, provider: provider, identity: candidate.identity, codexID: candidate.codexID,
                         digest: Data(SHA256.hash(data: data)))
        }
        return (Plan(report: report, source: source, destination: destination, signature: signature, cutoverEntries: entries), candidates)
    }

    private func codexCandidate(_ account: Account) -> Candidate {
        func skipped(_ reason: String) -> Candidate {
            .init(provider: "codex", email: Self.email(account.email, excluding: [
                account.accessToken, account.refreshToken, account.idToken,
            ]), reason: reason)
        }
        guard !account.isArchived else { return skipped("archivedAccount") }
        guard !account.needsLogin else { return skipped("requiresLogin") }
        var tokens = account.tokens
        let credentialAccountID = tokens.accountId
        var lastRefresh = ""
        let managed = AccountOwnership.classify(account: account) == .codexBarManaged
        let source = account.credentialSource
        if managed || source?.kind == .standaloneHome || source?.kind == .nativeAuth {
            guard let path = managed ? account.managedHomePath : source?.path, path.hasPrefix("/"),
                  !path.contains("\0") else { return skipped("credentialSourceUnavailable") }
            var file = URL(fileURLWithPath: path)
            if managed, file.lastPathComponent != "auth.json" {
                file = file.appendingPathComponent("auth.json")
            }
            guard let auth = StandaloneAccountRemoval.readBoundedAuthFile(file), var current = auth.tokens,
                  !credentialAccountID.isEmpty else {
                return skipped("credentialSourceUnavailable")
            }
            let claimed = JWT.identity(fromAccessToken: current.accessToken).accountID
            let currentMatches = current.accountId == credentialAccountID
                || (managed && current.accountId.isEmpty && claimed == credentialAccountID)
            guard currentMatches, claimed.map({ $0 == credentialAccountID }) ?? true else {
                return skipped("credentialSourceUnavailable")
            }
            if current.accountId.isEmpty { current.accountId = credentialAccountID }
            tokens = current
            lastRefresh = auth.lastRefresh ?? ""
        }
        guard !tokens.accountId.isEmpty, !tokens.accessToken.isEmpty, !tokens.refreshToken.isEmpty else {
            return skipped("missingOAuthCredentials")
        }
        let secret = [account.accessToken, account.refreshToken, account.idToken,
                      tokens.accessToken, tokens.refreshToken, tokens.idToken]
        let email = Self.email(account.email, excluding: secret)
        let rawExportedAccountID = account.accountID.isEmpty ? tokens.accountId : account.accountID
        guard let exportedAccountID = Self.safeAccountID(rawExportedAccountID, excluding: secret) else {
            return skipped("invalidOAuthCredentials")
        }
        let formatter = ISO8601DateFormatter()
        var credentials: [String: Any] = [
            "type": "codex", "id_token": tokens.idToken, "access_token": tokens.accessToken,
            "refresh_token": tokens.refreshToken, "account_id": exportedAccountID,
            "email": email ?? "", "last_refresh": lastRefresh,
            "expired": JWT.expiry(tokens.accessToken).map(formatter.string(from:)) ?? "",
            "disabled": !account.routingEnabled,
        ]
        if let planType = account.planType { credentials["plan_type"] = planType }
        guard let data = try? JSONSerialization.data(withJSONObject: credentials, options: [.sortedKeys, .withoutEscapingSlashes]),
              data.count <= Self.maxAuthBytes else { return skipped("invalidOAuthCredentials") }
        let hash = SHA256.hash(data: Data(exportedAccountID.utf8)).prefix(16)
            .map { String(format: "%02x", $0) }.joined()
        return .init(name: "codex-\(hash).json", provider: "codex", email: email, data: data, codexID: tokens.accountId)
    }

    private func externalCandidate(_ file: URL) -> Candidate {
        guard let name = GatewayAccountManagement.safeCredentialName(file.lastPathComponent),
              let bytes = Self.readFile(file, limit: Self.maxAuthBytes) else {
            return .init(reason: "unreadableOrUnsafeFile")
        }
        guard let record = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
              let type = record["type"] as? String else { return .init(reason: "malformedCredential") }
        let provider = type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if provider == "gemini" {
            let secrets = Self.secretValues(in: record)
            let email = Self.email(record["email"] as? String ?? "", excluding: secrets)
            return .init(provider: provider, email: email, reason: "unsupportedGatewayProvider")
        }
        guard knownProviders.contains(provider) else { return .init(reason: "unknownProvider") }
        let secrets = Self.secretValues(in: record)
        let email = Self.email(record["email"] as? String ?? "", excluding: secrets)
        guard !secrets.isEmpty,
              provider != "codex" || ((record["access_token"] as? String)?.isEmpty == false
                && (record["refresh_token"] as? String)?.isEmpty == false) else {
            return .init(provider: provider, email: email, reason: "missingOAuthCredentials")
        }
        let jwtAccountID = provider == "codex"
            ? (record["access_token"] as? String)
                .flatMap { JWT.identity(fromAccessToken: $0).accountID }
                .flatMap { $0.isEmpty ? nil : $0 }
            : nil
        let recordedAccountID = (record["account_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let codexID = provider == "codex" ? (jwtAccountID ?? recordedAccountID) : nil
        return .init(name: name, provider: provider, email: email, data: bytes, codexID: codexID)
    }

    private static func secretValues(in value: Any) -> [String] {
        if let map = value as? [String: Any] {
            return map.flatMap { key, child -> [String] in
                let name = key.lowercased().replacingOccurrences(of: "-", with: "_")
                let sensitive = name.contains("token") || name.contains("secret") || name.contains("password")
                    || name.contains("api_key") || name.contains("private_key") || name.contains("cookie")
                if sensitive, let string = child as? String, !string.isEmpty { return [string] }
                return secretValues(in: child)
            }
        }
        return (value as? [Any])?.flatMap(secretValues(in:)) ?? []
    }

    private static func email(_ value: String, excluding secrets: [String]) -> String? {
        guard value.utf8.count <= 254, !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              value.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil,
              !secrets.contains(where: { !$0.isEmpty && value.localizedCaseInsensitiveContains($0) }) else { return nil }
        return value
    }

    private static func safeAccountID(_ value: String, excluding secrets: [String]) -> String? {
        guard !value.isEmpty, value.utf8.count <= 256,
              value.utf8.allSatisfy({ (33...126).contains($0) }),
              !secrets.contains(where: { !$0.isEmpty && value.localizedCaseInsensitiveContains($0) }) else {
            return nil
        }
        return value
    }

    private static let maxAuthBytes = 1024 * 1024

    private static func authFiles(in directory: URL, missingIsEmpty: Bool) -> [URL]? {
        var info = stat()
        if lstat(directory.path, &info) != 0 { return missingIsEmpty && errno == ENOENT ? [] : nil }
        guard info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func readFile(_ file: URL, limit: Int) -> Data? {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= limit,
              let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }

    private static func publish(_ data: Data, name: String, in directory: Int32) throws {
        let temporary = ".import-\(UUID().uuidString)"
        let descriptor = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw GatewayImportError.writeFailed }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            try? handle.close()
            unlinkat(directory, temporary, 0)
        }
        do {
            guard fchmod(descriptor, 0o600) == 0 else { throw GatewayImportError.writeFailed }
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch { throw GatewayImportError.writeFailed }
        guard linkat(directory, temporary, directory, name, 0) == 0 else {
            throw errno == EEXIST ? GatewayImportError.planChanged : GatewayImportError.writeFailed
        }
    }
}
