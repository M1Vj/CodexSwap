import Foundation

extension CutoverOrchestrator {
    public static func production(engine: AppEngine, gateway: GatewaySupervisor) -> CutoverOrchestrator {
        let support = AppPaths.supportDir()
        let settings = GatewaySettingsStore(url: support.appendingPathComponent("gateway-settings.json"))
        let local = CutoverLocalProxy(launch: OpenCodeProxySupervisor.Launch.bundled(in: Bundle.main.resourceURL))
        let actions = Actions(
            gatewaySettings: { try settings.load() ?? EmbeddedGatewaySettings() },
            saveGatewaySettings: { try settings.save($0) },
            startGateway: { try await CutoverRuntime.startGateway(gateway, settings: $0) },
            stopGateway: {
                await gateway.stop()
                let port = try settings.load()?.port ?? EmbeddedGatewaySettings.defaultPort
                guard CutoverPorts.isFree(port) else { throw CutoverError.portUnavailable }
            },
            gatewayCredentials: { Set(try await gateway.cutoverSnapshot().accounts.compactMap(\.credentialName)) },
            setEngine: { targetEngine, expectedPort in
                do {
                    try await engine.restartCutoverListener(engine: targetEngine, expectedProxyPort: expectedPort)
                } catch {
                    let classified = CutoverError.classify(error)
                    throw classified == .unavailable ? CutoverError.routingUnavailable : classified
                }
            },
            catalogHealthy: { port, engine in
                if engine == .legacy { return CutoverPorts.isListening(port) }
                return await CutoverRuntime.catalogHealthy(port)
            },
            proxyPort: { try await engine.cutoverListenerPort() },
            configuredProxyPort: { await engine.configuredCutoverProxyPort() },
            localProxyPort: local.port,
            validateLocalProxy: { url in
                if let url { try OpenCodeProxySupervisor.validateExistingStateDirectory(url) }
            },
            startLocalProxy: { try await local.start(port: $0, state: $1) },
            stopLocalProxy: { try await local.stop() },
            shutdownLocalProxyForTermination: { await local.shutdownForTermination() },
            localProxyReady: { await local.ready() },
            serviceController: LaunchdCutoverController(),
            portIsFree: CutoverPorts.isFree,
            portIsListening: CutoverPorts.isListening
        )
        return CutoverOrchestrator(supportDirectory: support,
                                  importer: GatewayAccountImporter(accountStoreFile: support.appendingPathComponent("accounts.json"),
                                                                   gatewayDataDirectory: gateway.dataDirectory),
                                  actions: actions)
    }
}

private enum CutoverRuntime {
    static func startGateway(_ gateway: GatewaySupervisor, settings: EmbeddedGatewaySettings) async throws {
        guard await gateway.hasBundledExecutable() else { throw CutoverError.gatewayUnhealthy }
        if await gateway.managesPort(settings.port), (try? await gateway.cutoverSnapshot()) != nil { return }
        await gateway.stop()
        guard CutoverPorts.isFree(settings.port) else { throw CutoverError.portUnavailable }
        let data = try await CodexModelCatalogService().loadGatewayCatalog()
        do {
            try await gateway.writeModelCatalog(data)
        } catch {
            let classified = CutoverError.classify(error)
            throw classified == .unavailable ? CutoverError.gatewayUnhealthy : classified
        }
        await gateway.configure(settings)
        let deadline = ContinuousClock.now + .seconds(18)
        repeat {
            if await gateway.managesPort(settings.port) { return }
            try await Task.sleep(for: .milliseconds(150))
        } while .now < deadline
        throw CutoverError.gatewayUnhealthy
    }

    static func catalogHealthy(_ port: Int) async -> Bool {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 2
        configuration.timeoutIntervalForResource = 2
        let session = URLSession(configuration: configuration, delegate: CutoverCatalogDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        guard let url = URL(string: "http://127.0.0.1:\(port)/backend-api/codex/models"),
              let (stream, response) = try? await session.bytes(from: url),
              let response = response as? HTTPURLResponse, response.statusCode == 200 else { return false }
        var data = Data()
        do {
            for try await byte in stream {
                guard data.count < CodexModelCatalogService.maximumOutputBytes else { return false }
                data.append(byte)
            }
            return try !CodexModelCatalogService.parseSlugs(data).isEmpty
        } catch { return false }
    }
}

private final class CutoverCatalogDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

actor CutoverLocalProxy {
    nonisolated let port: Int?
    private let launch: OpenCodeProxySupervisor.Launch?
    private var supervisor: OpenCodeProxySupervisor?
    private var shuttingDown = false

    init(launch: OpenCodeProxySupervisor.Launch?) {
        self.launch = launch
        port = launch?.productionPort
    }

    func start(port: Int, state: URL?) async throws {
        guard !shuttingDown else { throw CutoverError.unavailable }
        guard let launch else { throw CutoverError.localProxyUnavailable }
        try await stop()
        guard !shuttingDown else { throw CutoverError.unavailable }
        let dataDirectory = (state ?? OpenCodeProxySupervisor.defaultDataDirectory).standardizedFileURL
        let next = OpenCodeProxySupervisor(dataDirectory: dataDirectory, launch: launch,
                                           requiredDataDirectory: OpenCodeProxySupervisor.defaultDataDirectory.standardizedFileURL)
        supervisor = next
        do {
            try await next.start(.init(bundledOpenCodeProxyEnabled: true, port: port), cutover: .init(
                liveInstanceStopped: true, dataDirectory: dataDirectory, port: port, usesExistingStateDirectory: state != nil
            ))
        } catch {
            if supervisor === next { supervisor = nil }
            throw error
        }
        if shuttingDown {
            await next.stop()
            if supervisor === next { supervisor = nil }
            throw CutoverError.unavailable
        }
    }

    func stop() async throws {
        guard let current = supervisor else { return }
        await current.stop()
        guard await current.phase == .stopped else { throw CutoverError.localProxyUnhealthy }
        if supervisor === current { supervisor = nil }
    }

    func shutdownForTermination() async {
        shuttingDown = true
        try? await stop()
    }

    func ready() async -> Bool { await supervisor?.phase == .ready }
}
