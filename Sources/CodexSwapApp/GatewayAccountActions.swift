import AppKit
import SwiftUI
import SwapKit

enum GatewayMenuAccountAction: Equatable {
    case setDisabled(Bool)
    case setPriority
    case refresh
    case remove

    static func available(for account: GatewayAccount, showsPriority: Bool = false) -> [Self] {
        (account.disabled.map { [.setDisabled(!$0)] } ?? [])
            + (showsPriority && account.provider == "codex" ? [.setPriority] : [])
            + [.refresh, .remove]
    }

    var title: String {
        switch self {
        case .setDisabled(true): "Disable"
        case .setDisabled(false): "Enable"
        case .setPriority: "Set Priority…"
        case .refresh: "Refresh Credentials"
        case .remove: "Remove Account…"
        }
    }
}

struct GatewayMenuAccountCommand {
    let action: GatewayMenuAccountAction
    let account: GatewayAccount

    @MainActor
    func run(
        confirmRemoval: (String) -> Bool,
        perform: (GatewayMenuAccountAction, GatewayAccount) async throws -> Void
    ) async rethrows {
        if action == .remove {
            let provider = GatewayMenuPresentation.providerName(account.provider)
            let identity = account.email ?? "email unavailable"
            guard confirmRemoval("\(provider) · \(identity)") else { return }
        }
        try await perform(action, account)
    }
}

struct GatewaySignInPresentation {
    let provider: String
    var session: GatewayOAuthSession?
    var cancelling = false

    var title: String { cancelling ? "Cancelling \(provider) sign-in…" : "Signing in to \(provider)…" }
}

extension GatewayViewModel {
    @objc func addGatewayAccount(_ sender: NSMenuItem) {
        guard !cutoverSettingsLocked else { return }
        guard signInTask == nil, let provider = sender.representedObject as? GatewayOAuthProvider else { return }
        updateSignIn(GatewaySignInPresentation(provider: provider.name))
        showGatewaySignIn()
        signInTask = Task { [weak self, supervisor] in
            guard let self else { return }
            defer {
                self.signInWindow?.orderOut(nil)
                self.signInWindow = nil
                self.updateSignIn(nil)
                self.signInTask = nil
                Task { await supervisor.refreshAccounts() }
            }
            do {
                let management = try await supervisor.accountManagement()
                try Task.checkCancellation()
                // Keep the POST alive long enough to get its state if Cancel is pressed during startup.
                let session = try await Task.detached { try await management.startOAuth(provider) }.value
                if Task.isCancelled {
                    _ = await Task.detached { try? await management.cancelOAuth(session) }.value
                    return
                }
                updateSignIn(GatewaySignInPresentation(provider: provider.name, session: session))
                if session.presentation == .browser { NSWorkspace.shared.open(session.url) }
                try await management.waitForOAuth(session)
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled {
                    signInWindow?.orderOut(nil)
                    showGatewayError(error, title: "Couldn’t sign in to \(provider.name)")
                }
            }
        }
    }

    @objc func showGatewaySignIn() {
        guard signIn != nil else { return }
        if signInWindow == nil {
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 410, height: 170),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            panel.title = "Gateway Sign-in"
            panel.contentView = NSHostingView(rootView: GatewaySignInView(model: self))
            panel.isReleasedWhenClosed = false
            panel.center()
            signInWindow = panel
        }
        NSApp.activate(ignoringOtherApps: true)
        signInWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func cancelGatewaySignIn() {
        guard var signIn, !signIn.cancelling else { return }
        signIn.cancelling = true
        updateSignIn(signIn)
        signInTask?.cancel()
    }

    @objc func manageGatewayAccount(_ sender: NSMenuItem) {
        guard !cutoverSettingsLocked else { return }
        guard credentialTask == nil, let command = sender.representedObject as? GatewayMenuAccountCommand else { return }
        credentialTask = Task { [weak self, supervisor] in
            guard let self else { return }
            defer { credentialTask = nil }
            do {
                try await command.run(confirmRemoval: confirmGatewayRemoval) { action, account in
                    let management = try await supervisor.accountManagement()
                    switch action {
                    case .setDisabled(let disabled): try await management.setDisabled(disabled, for: account)
                    case .setPriority:
                        guard let priority = requestGatewayPriority() else { return }
                        try await management.setPriority(priority, for: account)
                    case .refresh: try await management.refresh(account)
                    case .remove: try await management.remove(account)
                    }
                    await supervisor.refreshAccounts()
                }
            } catch {
                await supervisor.refreshAccounts()
                showGatewayError(error, title: "Couldn’t manage gateway account")
            }
        }
    }

    private func requestGatewayPriority() -> Int? {
        let alert = NSAlert()
        alert.messageText = "Set gateway account priority"
        alert.informativeText = "CLIProxyAPI tries higher priorities first."
        let field = NSTextField(string: "0")
        field.frame = NSRect(x: 0, y: 0, width: 180, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Set Priority")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        guard let priority = Int(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
              priority >= 0 else {
            let invalid = NSAlert()
            invalid.messageText = "Enter a nonnegative whole number."
            invalid.runModal()
            return nil
        }
        return priority
    }

    private func confirmGatewayRemoval(_ identity: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Remove gateway account?"
        alert.informativeText = "Remove \(identity) from the embedded gateway."
        alert.alertStyle = .warning
        let remove = alert.addButton(withTitle: "Remove Account")
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func showGatewayError(_ error: Error, title: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = (error as? GatewayError)?.localizedDescription ?? "The gateway request failed."
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

private struct GatewaySignInView: View {
    @ObservedObject var model: GatewayViewModel

    var body: some View {
        if let signIn = model.signIn {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(signIn.title).font(.headline)
                }
                if let session = signIn.session, !signIn.cancelling {
                    if case .device(let code) = session.presentation {
                        Text("Open the verification page and follow the provider’s instructions.")
                        if let code {
                            Text(code).font(.system(.title2, design: .monospaced)).textSelection(.enabled)
                                .accessibilityLabel("Device code \(code)")
                        }
                        Button("Open Verification Page") { NSWorkspace.shared.open(session.url) }
                    } else {
                        Text("Finish signing in in your browser.")
                        Button("Open Browser") { NSWorkspace.shared.open(session.url) }
                    }
                } else if !signIn.cancelling {
                    Text("Waiting for the gateway to start sign-in.")
                }
                HStack {
                    Spacer()
                    Button("Cancel", action: model.cancelGatewaySignIn)
                        .keyboardShortcut(.cancelAction)
                        .disabled(signIn.cancelling)
                }
            }
            .padding(20)
            .frame(width: 410)
        }
    }
}
