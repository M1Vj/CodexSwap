import AppKit

/// Copies secrets with the nspasteboard.org concealed marker so clipboard
/// managers skip them, then clears the pasteboard if nothing replaced them.
@MainActor
final class SecretPasteboard {
    nonisolated static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    nonisolated static let defaultClearDelay: Duration = .seconds(60)

    private let pasteboard: NSPasteboard
    private let clearDelay: Duration
    private var clearTask: Task<Void, Never>?

    init(pasteboard: NSPasteboard = .general, clearDelay: Duration = SecretPasteboard.defaultClearDelay) {
        self.pasteboard = pasteboard
        self.clearDelay = clearDelay
    }

    /// Returns the pasteboard change count that owns the secret, or nil when the write failed.
    @discardableResult
    func copy(_ secret: String) -> Int? {
        clearTask?.cancel()
        pasteboard.clearContents()
        pasteboard.declareTypes([.string, Self.concealedType], owner: nil)
        guard pasteboard.setString(secret, forType: .string),
              pasteboard.setString("", forType: Self.concealedType) else {
            pasteboard.clearContents()
            return nil
        }
        let owned = pasteboard.changeCount
        let delay = clearDelay
        clearTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.clearIfUnchanged(since: owned)
        }
        return owned
    }

    /// Clears only when the pasteboard still holds the secret this instance wrote.
    @discardableResult
    func clearIfUnchanged(since changeCount: Int) -> Bool {
        guard pasteboard.changeCount == changeCount else { return false }
        pasteboard.clearContents()
        return true
    }

    func cancelPendingClear() {
        clearTask?.cancel()
        clearTask = nil
    }
}
