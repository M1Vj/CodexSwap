import Darwin
import Foundation

public enum CutoverOperation: String, Codable, Sendable { case plan, apply, rollback }

public enum CutoverStep: String, Codable, CaseIterable, Sendable {
    case preflight, gatewayAccounts, retireExternalGateway, engine, localProxy, finalize

    public var title: String {
        switch self {
        case .preflight: "Check the bundled gateway, configuration, ports and recovery journal."
        case .gatewayAccounts: "Stop source refreshers, import credentials and transfer ownership."
        case .retireExternalGateway: "Verify the external gateway is stopped and its port is free."
        case .engine: "Switch Codex routing, restart its listener and check the model catalog."
        case .localProxy: "Move the optional local proxy into CodexSwap and check readiness."
        case .finalize: "Save the cutover result and rollback information."
        }
    }
}

public struct CutoverPlan: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let operation: CutoverOperation
    public let status: Status
    public let steps: [CutoverStep]
    public let completedSteps: [CutoverStep]
    public let accounts: Counts
    public let failureStep: CutoverStep?
    public let failureCode: String?

    public enum Status: String, Codable, Sendable { case planned, applying, applied, rollingBack, rolledBack, rollbackFailed }

    public struct Counts: Codable, Equatable, Sendable {
        public var ready = 0
        public var alreadyPresent = 0
        public var skipped = 0
        public var conflict = 0
    }

    public static let rotationNotice = "Refresh tokens can rotate as soon as the embedded gateway starts. Rollback restores routing and services. An account whose token rotated may need to sign in again."

    public static func busy(_ operation: CutoverOperation) -> Self {
        .init(schemaVersion: 1, operation: operation, status: .applying, steps: [], completedSteps: [],
              accounts: .init(), failureStep: nil, failureCode: CutoverError.busy.rawValue)
    }
}

public enum CutoverError: String, Error, CaseIterable, Sendable {
    case invalidConfig, unsafeJournal, busy, unavailable, invalidState, configChanged, accountConflict
    case sourceChanged, serviceUnavailable, portUnavailable, gatewayUnhealthy, credentialHealth, catalogUnhealthy
    case routingUnavailable, localProxyUnhealthy, journalWrite, timeout
    case importSourceUnavailable, importDestinationUnavailable, importWriteFailed
    case gatewaySettingsUnavailable, localProxyUnsafeState, localProxyUnavailable
    case appNotRunning, noAccountsReady, accountsAlreadyPresent

    static func classify(_ error: Error) -> CutoverError {
        if let error = error as? CutoverError { return error }
        if let error = error as? GatewayImportError {
            switch error {
            case .sourceUnavailable: return .importSourceUnavailable
            case .destinationUnavailable: return .importDestinationUnavailable
            case .cutoverRequired: return .invalidState
            case .planChanged: return .sourceChanged
            case .writeFailed: return .importWriteFailed
            }
        }
        if let error = error as? OpenCodeProxyError {
            switch error {
            case .disabled, .launcherUnavailable: return .localProxyUnavailable
            case .invalidPort: return .invalidConfig
            case .cutoverRequired: return .invalidState
            case .alreadyStarted: return .busy
            case .unsafeDataDirectory: return .localProxyUnsafeState
            case .portUnavailable: return .portUnavailable
            }
        }
        if let error = error as? GatewayError {
            switch error {
            case .invalidEndpoint: return .invalidConfig
            case .settingsUnavailable: return .gatewaySettingsUnavailable
            case .accountNotFound: return .credentialHealth
            case .accountConflict: return .accountConflict
            case .oauthTimedOut: return .timeout
            case .invalidManagementKey, .managementKeyRejected, .managementAccessDenied,
                 .unavailable, .unsupported, .invalidResponse, .keychainUnavailable,
                 .oauthCallbackUnavailable, .oauthFailed:
                return .gatewayUnhealthy
            }
        }
        if let error = error as? CodexModelCatalogError {
            switch error {
            case .execution(let commandError): return classify(commandError)
            case .binaryMissing, .malformedJSON, .emptyCatalog,
                 .duplicateBridgedModelID, .duplicateCatalogModelID:
                return .catalogUnhealthy
            }
        }
        if let error = error as? CodexCommandError {
            switch error {
            case .timeout: return .timeout
            case .binaryMissing, .nonZeroExit, .outputLimitExceeded, .launchFailed:
                return .catalogUnhealthy
            }
        }
        if error is DecodingError {
            return .unsafeJournal
        }
        return .unavailable
    }

    var diagnosticCode: DiagnosticCode {
        switch self {
        case .busy: .busy
        case .timeout: .timeout
        case .invalidConfig, .invalidState, .configChanged, .sourceChanged,
             .accountConflict, .accountsAlreadyPresent, .noAccountsReady,
             .localProxyUnsafeState: .invalidInput
        case .unsafeJournal, .journalWrite, .importWriteFailed,
             .importSourceUnavailable, .importDestinationUnavailable,
             .gatewaySettingsUnavailable: .io
        case .appNotRunning, .localProxyUnavailable, .serviceUnavailable: .notFound
        case .portUnavailable, .gatewayUnhealthy, .credentialHealth,
             .catalogUnhealthy, .routingUnavailable, .localProxyUnhealthy, .unavailable: .unavailable
        }
    }
}

struct CutoverConfiguration: Codable, Equatable, Sendable {
    struct Service: Codable, Equatable, Sendable {
        enum Role: String, Codable, Sendable {
            case externalGateway = "external-gateway"
            case localProxy = "local-proxy"
            case localProxyMonitor = "local-proxy-monitor"
        }

        let label: String
        let plistPath: String
        let role: Role
        let port: Int?

        func validatePlist() throws {
            let file = URL(fileURLWithPath: plistPath)
            let data = try CutoverFiles.read(file, limit: 1_048_576, ownerOnly: false)
            guard let data,
                  let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                  plist["Label"] as? String == label else { throw CutoverError.invalidConfig }
        }
    }

    let externalGatewayAuthDir: String?
    let externalServices: [Service]
    let localProxyStateDirectory: String?

    static let empty = Self(externalGatewayAuthDir: nil, externalServices: [], localProxyStateDirectory: nil)

    static func load(_ url: URL) throws -> Self {
        do {
            guard let data = try CutoverFiles.read(url) else { return .empty }
            let config = try JSONDecoder().decode(Self.self, from: data)
            try config.validate()
            return config
        } catch { throw CutoverError.invalidConfig }
    }

    static func loadLocalProxyAdoption(_ url: URL) throws -> Self? {
        do {
            guard let data = try CutoverFiles.read(url) else { return nil }
            let config = try JSONDecoder().decode(Self.self, from: data)
            let localServices = config.externalServices.filter { $0.role != .externalGateway }
            guard !localServices.isEmpty || config.localProxyStateDirectory != nil else { return nil }
            guard localServices.count <= 32,
                  Set(localServices.map(\.label)).count == localServices.count,
                  config.localProxyStateDirectory.map(Self.validPath) ?? true else {
                throw CutoverError.invalidConfig
            }
            for service in localServices {
                guard service.label.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"#, options: .regularExpression) != nil,
                      Self.validPath(service.plistPath),
                      service.port.map(EmbeddedGatewaySettings.portRange.contains) ?? true else {
                    throw CutoverError.invalidConfig
                }
                try service.validatePlist()
            }
            return Self(externalGatewayAuthDir: nil, externalServices: localServices,
                        localProxyStateDirectory: config.localProxyStateDirectory)
        } catch { throw CutoverError.invalidConfig }
    }

    private static func validPath(_ path: String) -> Bool {
        path.hasPrefix("/") && path != "/" && !path.split(separator: "/").contains("..") &&
            !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    func validate() throws {
        guard externalServices.count <= 32,
              Set(externalServices.map(\.label)).count == externalServices.count,
              [externalGatewayAuthDir, localProxyStateDirectory].compactMap({ $0 }).allSatisfy(Self.validPath),
              externalGatewayAuthDir == nil || externalServices.contains(where: { $0.role == .externalGateway })
        else { throw CutoverError.invalidConfig }
        for service in externalServices {
            guard service.label.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"#, options: .regularExpression) != nil,
                  Self.validPath(service.plistPath),
                  service.port.map(EmbeddedGatewaySettings.portRange.contains) ?? (service.role != .externalGateway)
            else { throw CutoverError.invalidConfig }
            try service.validatePlist()
        }
    }
}

enum CutoverFiles {
    static func directory(in supportDirectory: URL) -> URL {
        supportDirectory.appendingPathComponent("Cutover", isDirectory: true)
    }

    static func prepareDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o777 == 0o700 else {
            throw CutoverError.unsafeJournal
        }
    }

    static func read(_ url: URL, limit: Int = 524_288, ownerOnly: Bool = true) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw CutoverError.unsafeJournal }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & (ownerOnly ? 0o077 : 0o022) == 0,
              info.st_size <= limit else { throw CutoverError.unsafeJournal }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw CutoverError.unsafeJournal }
        return data
    }

    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        let bytes = try JSONEncoder().encode(value)
        guard bytes.count <= 524_288 else { throw CutoverError.journalWrite }
        var template = Array(directory.appendingPathComponent(".write-XXXXXX").path.utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw CutoverError.journalWrite }
        let temporary = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? handle.close()
            unlink(temporary)
        }
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        guard rename(temporary, url.path) == 0 else { throw CutoverError.journalWrite }
    }
}

final class CutoverLock: Sendable {
    private let fd: Int32

    init(directory: URL, exclusive: Bool) throws {
        try CutoverFiles.prepareDirectory(directory)
        let fd = open(directory.appendingPathComponent("operation.lock").path,
                      O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CutoverError.unsafeJournal }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0 else {
            close(fd)
            throw CutoverError.unsafeJournal
        }
        guard flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            close(fd)
            throw CutoverError.busy
        }
        self.fd = fd
    }

    deinit { close(fd) }
}
