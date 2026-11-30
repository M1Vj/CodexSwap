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

    static func legacyRenewalLease(for account: Account, in supportDirectory: URL) -> CutoverLock? {
        let directory = CutoverFiles.directory(in: supportDirectory)
        guard let lease = try? CutoverLock(directory: directory, exclusive: false),
              let ownership = try? classify(account: account, supportDirectory: supportDirectory),
              ownership != .gateway else { return nil }
        return lease
    }
}
