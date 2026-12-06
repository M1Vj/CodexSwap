import Foundation
import SwapKit

extension GatewayViewModel {
    var gatewayIsServing: Bool {
        configuration.embeddedGatewayEnabled && runtime.phase == .running
    }

    func cancelPendingModelCatalog() {
        modelCatalogGeneration &+= 1
        modelCatalogTask?.cancel()
        modelCatalogTask = nil
        if modelCatalog == .loading { updateModelCatalog(.idle) }
    }

    func refreshModelCatalog() {
        cancelPendingModelCatalog()
        guard gatewayIsServing, !cutoverSettingsLocked else {
            updateModelCatalog(.idle)
            return
        }
        let gen = modelCatalogGeneration
        updateModelCatalog(.loading)
        modelCatalogTask = Task { [weak self, actions] in
            defer {
                if let self, self.modelCatalogGeneration == gen {
                    self.modelCatalogTask = nil
                    if self.modelCatalog == .loading { self.updateModelCatalog(.idle) }
                }
            }
            do {
                let models = try await actions.listModels()
                guard let self, self.modelCatalogGeneration == gen else { return }
                if Task.isCancelled {
                    if self.modelCatalog == .loading { self.updateModelCatalog(.idle) }
                    return
                }
                self.updateModelCatalog(.loaded(models, updatedAt: Date()))
            } catch is CancellationError {
                guard let self, self.modelCatalogGeneration == gen else { return }
                if self.modelCatalog == .loading { self.updateModelCatalog(.idle) }
            } catch {
                guard let self, self.modelCatalogGeneration == gen else { return }
                if Task.isCancelled {
                    if self.modelCatalog == .loading { self.updateModelCatalog(.idle) }
                    return
                }
                let message = (error as? GatewayError)?.localizedDescription
                    ?? "The gateway didn't return its model list."
                self.updateModelCatalog(.failed(message))
            }
        }
    }

    var canReloadModelDefinitions: Bool {
        gatewayIsServing && canEditRouting && !modelDefinitionsRefreshing
    }

    func cancelModelDefinitionsReload() {
        modelDefinitionsGeneration &+= 1
        modelDefinitionsTask?.cancel()
        modelDefinitionsTask = nil
    }

    /// Asks the gateway to re-read its model definitions (`POST /v8/management/models/refresh`),
    /// then reloads the `/v1/models` catalog so the list reflects the new definitions.
    func reloadModelDefinitions() {
        guard canReloadModelDefinitions else { return }
        modelDefinitionsGeneration &+= 1
        let gen = modelDefinitionsGeneration
        updateModelDefinitionsStatus(nil)
        modelDefinitionsTask = Task { [weak self, actions] in
            var status: GatewayModelDefinitionsStatus?
            do {
                try Task.checkCancellation()
                try await actions.refreshModelDefinitions()
                status = .reloaded
            } catch is CancellationError {
                status = nil
            } catch {
                status = .failed(GatewayModelDefinitionsStatus.failureMessage(for: error))
            }
            guard let self, self.modelDefinitionsGeneration == gen else { return }
            self.modelDefinitionsTask = nil
            guard !Task.isCancelled, let status else { return }
            self.updateModelDefinitionsStatus(status)
            if status == .reloaded { self.refreshModelCatalog() }
        }
    }

    /// Reads the managed client key on demand; callers must not retain it beyond display or copy.
    func clientAPIKey() async throws -> String {
        try await supervisor.clientAccess().apiKey
    }

    /// Reads (or provisions once) the dedicated Keychain key for the local T3 Code Quota Hub bridge.
    func quotaHubKey() async throws -> String {
        try await actions.quotaHubKey()
    }
}

enum GatewayModelDefinitionsStatus: Equatable {
    case reloaded
    case failed(String)

    static let reloadedMessage = "Model definitions reloaded."
    static let genericFailure = "The gateway couldn’t reload its model definitions."

    var message: String {
        switch self {
        case .reloaded: Self.reloadedMessage
        case let .failed(message): message
        }
    }

    /// Only app-authored gateway error copy reaches the UI; anything else collapses to a generic line.
    static func failureMessage(for error: Error) -> String {
        (error as? GatewayError)?.localizedDescription ?? genericFailure
    }
}
