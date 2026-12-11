import Foundation
import XCTest
@testable import SwapKit

final class ProxyRetryAfterTests: XCTestCase {
    func testGateway429PreservesRetryAfterAndBodyWithoutFrontDoorReplay() async throws {
        let expected = Data(#"{"error":{"code":"usage_limit_reached"}}"#.utf8)
        let gateway = QuotaResponseUpstream(body: expected, retryAfter: "17")
        addTeardownBlock { await gateway.stop() }
        let gatewayURL = try await gateway.start()
        let gatewayPort = try XCTUnwrap(gatewayURL.port)
        var config = ProxyServer.Config()
        config.gatewayRoute = { .gateway(.init(port: gatewayPort, clientAPIKey: "fixture-gateway-key")) }
        config.dispatcherCatalog = DispatcherCatalogCache(
            ttlSeconds: 60,
            upstream: DispatcherUpstream(baseURL: "invalid"),
            codexSlugs: CodexCatalogSlugCache(loader: { [] })
        )
        let proxy = ProxyServer(config: config, settingsProvider: { .default })
        addTeardownBlock { await proxy.stop() }
        try await proxy.start()
        let proxyPort = await proxy.port()
        let port = try XCTUnwrap(proxyPort)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/backend-api/codex/responses")!,
                                 timeoutInterval: 4)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)

        let (body, response) = try await URLSession.shared.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        let dispatches = await gateway.requestCount()
        XCTAssertEqual(http.statusCode, 429)
        XCTAssertEqual(http.value(forHTTPHeaderField: "Retry-After"), "17")
        XCTAssertEqual(body, expected)
        XCTAssertEqual(dispatches, 1)
    }
}
