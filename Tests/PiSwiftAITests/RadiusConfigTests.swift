import Foundation
import Testing
@testable import PiSwiftAI

private final class RadiusConfigMockHTTPClient: ProviderHTTPClient, Sendable {
    let requests = LockedState<[URLRequest]>([])
    let handler: @Sendable (URLRequest) async throws -> ProviderHTTPResponse

    init(handler: @escaping @Sendable (URLRequest) async throws -> ProviderHTTPResponse) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        requests.withLock { $0.append(request) }
        return try await handler(request)
    }
}

@Suite("Radius config")
struct RadiusConfigTests {
    @Test func normalizesGatewayUrlsAndRootsConfigAtOrigin() async throws {
        #expect(normalizeRadiusGatewayUrl("radius.example///") == "https://radius.example")
        #expect(normalizeRadiusGatewayUrl("http://localhost:8788/") == "http://localhost:8788")
        #expect(normalizeRadiusGatewayUrl("HTTPS://Radius.Example/prefix/") == "HTTPS://Radius.Example/prefix")

        let json = """
        {
          "baseUrl": "https://radius.example/v1",
          "models": [
            {
              "id": "balanced",
              "name": "Fresh Balanced",
              "reasoning": true,
              "thinkingLevelMap": { "off": null, "low": "low", "high": "high" },
              "input": ["text", "image", "audio"],
              "cost": { "input": 1, "output": 2, "cacheRead": 0.1, "cacheWrite": 0 },
              "contextWindow": 424242,
              "maxTokens": 32000
            },
            { "id": "broken-entry", "name": "Missing reasoning" }
          ],
          "decision": [
            {
              "id": "jev-latest",
              "name": "Jev Latest",
              "input": ["text"],
              "cost": { "input": 0.1, "output": 0.2, "cacheRead": 0, "cacheWrite": 0 },
              "contextWindow": 262144
            }
          ],
          "images": [
            {
              "id": "nano-banana",
              "name": "Nano Banana",
              "input": ["text", "image", "video"],
              "output": ["image", "text", "video"],
              "cost": { "input": 0.3, "output": 2.5, "cacheRead": 0.03, "cacheWrite": 0.08 }
            },
            {
              "id": "text-only-rejected",
              "name": "No image output",
              "input": ["text"],
              "output": ["text"],
              "cost": { "input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0 }
            }
          ]
        }
        """
        let client = RadiusConfigMockHTTPClient { _ in
            ProviderHTTPResponse(statusCode: 200, headers: ["content-type": "application/json"], body: Data(json.utf8))
        }

        let config = try await loadRadiusGatewayConfig(
            gateway: "https://radius.example/some/prefix/",
            apiKey: "tok-123",
            httpClient: client
        )

        let req = try #require(client.requests.withLock { $0.first })
        #expect(req.url?.absoluteString == "https://radius.example/v1/config")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer tok-123")
        #expect(req.value(forHTTPHeaderField: "Accept") == "application/json")

        #expect(config.baseUrl == "https://radius.example/v1")
        #expect(config.models.count == 1)
        #expect(config.models[0].id == "balanced")
        #expect(config.models[0].input == [.text, .image])
        #expect(config.models[0].thinkingLevelMap?[.off] == .some(nil))
        #expect(config.models[0].thinkingLevelMap?[.high] == "high")
        #expect(config.decision?.count == 1)
        #expect(config.images?.count == 1)
        #expect(config.images?[0].input == [.text, .image])
        #expect(config.images?[0].output == [.image, .text])

        let all = getRadiusAllModelsFromConfig(providerId: "acme-radius", config: config)
        #expect(all.count == 3)
        if case .chat(let chat) = all[0] {
            #expect(chat.api == .piMessages)
            #expect(chat.provider == "acme-radius")
            #expect(chat.baseUrl == "https://radius.example/v1")
        } else {
            Issue.record("Expected chat model first")
        }
        if case .classifier(let classifier) = all[1] {
            #expect(classifier.api == .piDecision)
            #expect(classifier.provider == "acme-radius")
        } else {
            Issue.record("Expected classifier model second")
        }
        if case .image(let image) = all[2] {
            #expect(image.api == .piImage)
            #expect(image.provider == "acme-radius")
        } else {
            Issue.record("Expected image model third")
        }
    }

    @Test func truncatesErrorBodyTo512CharsAndRejectsInvalidConfig() async {
        let longBody = String(repeating: "x", count: 600)
        let errClient = RadiusConfigMockHTTPClient { _ in
            ProviderHTTPResponse(statusCode: 500, headers: [:], body: Data(("  " + longBody + "  ").utf8))
        }
        do {
            _ = try await loadRadiusGatewayConfig(gateway: "https://radius.example", httpClient: errClient)
            Issue.record("Expected HTTP error")
        } catch let error as RadiusConfigError {
            guard case .httpError(let gateway, let status, let body) = error else {
                Issue.record("Expected httpError, got \(error)"); return
            }
            #expect(gateway == "https://radius.example")
            #expect(status == 500)
            #expect(body.hasSuffix("…"))
            #expect(body.utf16.count == 513)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        let badClient = RadiusConfigMockHTTPClient { _ in
            ProviderHTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"baseUrl":123}"#.utf8))
        }
        do {
            _ = try await loadRadiusGatewayConfig(gateway: "https://radius.example", httpClient: badClient)
            Issue.record("Expected invalidConfig error")
        } catch let error as RadiusConfigError {
            #expect(error == .invalidConfig(gateway: "https://radius.example"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func readsLegacyGatewayConfigFromOAuthCredentials() {
        let config = RadiusGatewayConfig(
            baseUrl: "https://legacy.example/v1",
            models: [
                RadiusGatewayModel(
                    id: "auto",
                    name: "Auto",
                    reasoning: false,
                    input: [.text],
                    cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
                    contextWindow: 128_000,
                    maxTokens: 16_384
                ),
            ]
        )
        let creds = OAuthCredentials(
            refresh: "r", access: "a", expires: 999, scope: "gateway", gatewayConfig: config
        )
        let models = getRadiusModels(providerId: "radius", credential: creds)
        #expect(models.count == 1)
        #expect(models[0].id == "auto")
        #expect(models[0].baseUrl == "https://legacy.example/v1")
        #expect(models[0].api == .piMessages)
    }
}
