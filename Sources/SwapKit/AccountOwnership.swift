import Foundation

public enum AccountOwnership: String, Sendable, Equatable {
    case codexBarManaged
    case standalone
    case gateway

    public static func classify(account: Account) -> Self {
        guard let home = account.managedHomePath,
              !home.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .standalone
        }
        return .codexBarManaged
    }

    static func classify(account: Account, supportDirectory: URL) throws -> Self {
        let journal = try CutoverJournal.read(in: CutoverFiles.directory(in: supportDirectory))
        let id = account.credentialAccountID ?? account.accountID
        if let journal, journal.status != .rolledBack, journal.importWriteStarted,
           journal.imports.contains(where: { $0.codexID == id }) { return .gateway }
        return classify(account: account)
    }

    enum LegacyRenewalLeaseAcquisition: Sendable {
        case acquired(CutoverLock)
        case gatewayOwned
        case busy
        case unavailable
    }

    static func acquireLegacyRenewalLease(for account: Account, in supportDirectory: URL) -> LegacyRenewalLeaseAcquisition {
        let directory = CutoverFiles.directory(in: supportDirectory)
        let lease: CutoverLock
        do {
            lease = try CutoverLock(directory: directory, exclusive: false)
        } catch CutoverError.busy {
            return .busy
        } catch {
            return .unavailable
        }
        do {
            let ownership = try classify(account: account, supportDirectory: supportDirectory)
            guard ownership != .gateway else { return .gatewayOwned }
            return .acquired(lease)
        } catch {
            return .unavailable
        }
    }

    static func legacyRenewalLease(for account: Account, in supportDirectory: URL) -> CutoverLock? {
        guard case .acquired(let lease) = acquireLegacyRenewalLease(for: account, in: supportDirectory) else {
            return nil
        }
        return lease
    }
}
