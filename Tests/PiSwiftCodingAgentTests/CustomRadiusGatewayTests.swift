import Foundation
import Testing
import PiSwiftAI
@testable import PiSwiftCodingAgent

private final class CustomGatewayMockHTTPClient: ProviderHTTPClient, Sendable {
    private let _requests = LockedState<[URLRequest]>([])
    private let handler: @Sendable (URLRequest) async throws -> ProviderHTTPResponse

    init(handler: @escaping @Sendable (URLRequest) async throws -> ProviderHTTPResponse) {
        self.handler = handler
    }

    var requests: [URLRequest] {
        _requests.withLock { $0 }
    }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        _requests.withLock { $0.append(request) }
        return try await handler(request)
    }
}

private func jsonHTTPResponse(url: URL, status: Int = 200, data: Data) -> ProviderHTTPResponse {
    ProviderHTTPResponse(
        statusCode: status,
        headers: ["content-type": "application/json"],
        body: data
    )
}

private actor FlakyDeleteModelsStore: ModelsStore {
    private var entries: [String: ModelsStoreEntry] = [:]
    private var failDelete: Bool = true
    private(set) var deleteAttempts: [String] = []

    struct SimulatedDeleteError: LocalizedError {
        var errorDescription: String? { "disk full while deleting models store entry" }
    }

    func setFailDelete(_ value: Bool) {
        failDelete = value
    }

    func read(providerId: String, signal: CancellationToken? = nil) async throws -> ModelsStoreEntry? {
        entries[providerId]
    }

    func write(providerId: String, entry: ModelsStoreEntry, signal: CancellationToken? = nil) async throws {
        entries[providerId] = entry
    }

    func delete(providerId: String, signal: CancellationToken? = nil) async throws {
        deleteAttempts.append(providerId)
        if failDelete {
            throw SimulatedDeleteError()
        }
        entries.removeValue(forKey: providerId)
    }
}

private func makeGatewayConfigJSON(baseUrl: String, chatId: String = "auto") -> Data {
    let payload: [String: Any] = [
        "baseUrl": baseUrl,
        "models": [
            [
                "id": chatId,
                "name": "Custom \(chatId)",
                "reasoning": true,
                "input": ["text"],
                "cost": ["input": 1.0, "output": 2.0, "cacheRead": 0.1, "cacheWrite": 0.2],
                "contextWindow": 128000,
                "maxTokens": 16384,
            ]
        ],
        "images": [
            [
                "id": "custom-img",
                "name": "Custom Image",
                "input": ["text"],
                "output": ["image"],
                "cost": ["input": 0.0, "output": 0.0, "cacheRead": 0.0, "cacheWrite": 0.0],
            ]
        ],
        "decision": [
            [
                "id": "custom-cls",
                "name": "Custom Classifier",
                "input": ["text"],
                "cost": ["input": 0.0, "output": 0.0, "cacheRead": 0.0, "cacheWrite": 0.0],
                "contextWindow": 32768,
            ]
        ],
    ]
    return try! JSONSerialization.data(withJSONObject: payload)
}

private func writeModelsJson(in dir: URL, providers: [String: Any]) throws {
    let data = try JSONSerialization.data(withJSONObject: ["providers": providers], options: [.prettyPrinted])
    try data.write(to: dir.appendingPathComponent("models.json"))
}

private func makeTempModelsDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-custom-radius-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite("Custom Radius Gateways")
struct CustomRadiusGatewayTests {
    @Test func requiresBaseUrlWhenOAuthIsSet() throws {
        let dir = try makeTempModelsDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeModelsJson(in: dir, providers: [
            "radius-dev": ["oauth": "radius"],
        ])

        let registry = ModelRegistry(
            AuthStorage.inMemory(),
            dir.path,
            modelsStore: InMemoryCodingAgentModelsStore(),
            networkEnabled: false
        )
        let error = try #require(registry.getError())
        #expect(error.contains("\"baseUrl\" is required when \"oauth\" is set"))
    }

    @Test func rejectsUnknownOAuthValue() throws {
        let dir = try makeTempModelsDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeModelsJson(in: dir, providers: [
            "radius-dev": ["oauth": "unknown", "baseUrl": "https://gw.acme.test"],
        ])

        let registry = ModelRegistry(
            AuthStorage.inMemory(),
            dir.path,
            modelsStore: InMemoryCodingAgentModelsStore(),
            networkEnabled: false
        )
        let error = try #require(registry.getError())
        #expect(error.contains("providers.radius-dev.oauth"))
    }

    @Test func loginRefreshCatalogAndMcpProviderTokenForCustomGateway() async throws {
        let dir = try makeTempModelsDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeModelsJson(in: dir, providers: [
            "acme-radius": [
                "name": "Acme Radius",
                "baseUrl": "https://gw.acme.test",
                "oauth": "radius",
            ],
        ])

        let http = CustomGatewayMockHTTPClient { request in
            let url = try #require(request.url)
            switch url.path {
            case "/v1/oauth/device":
                let body = try JSONSerialization.data(withJSONObject: [
                    "device_code": "dev-123",
                    "user_code": "ACME-42",
                    "verification_uri": "https://gw.acme.test/activate",
                    "interval": 1,
                    "expires_in": 60,
                ])
                return jsonHTTPResponse(url: url, data: body)
            case "/v1/oauth/token":
                let form = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                if form.contains("grant_type=refresh_token") {
                    let body = try JSONSerialization.data(withJSONObject: [
                        "access_token": "acme-refreshed-access",
                        "refresh_token": "acme-refreshed-rt",
                        "expires_in": 3600,
                    ])
                    return jsonHTTPResponse(url: url, data: body)
                }
                let body = try JSONSerialization.data(withJSONObject: [
                    "access_token": "acme-initial-access",
                    "refresh_token": "acme-initial-rt",
                    "expires_in": 3600,
                ])
                return jsonHTTPResponse(url: url, data: body)
            case "/v1/config":
                let data = makeGatewayConfigJSON(baseUrl: "https://gw.acme.test/v1", chatId: "acme-auto")
                return jsonHTTPResponse(url: url, data: data)
            default:
                return jsonHTTPResponse(url: url, status: 404, data: Data())
            }
        }

        let auth = AuthStorage.inMemory()
        let store = InMemoryCodingAgentModelsStore()
        let registry = ModelRegistry(
            auth,
            dir.path,
            modelsStore: store,
            remoteHTTPClient: http,
            networkEnabled: true
        )

        // Baseline is empty before refresh.
        #expect(registry.getAllModels(provider: "acme-radius").isEmpty)

        // Login provider exposes both OAuth (.radius) and Radius API key fallback.
        let loginInfo = try #require(registry.getLoginProvider("acme-radius"))
        #expect(loginInfo.name == "Acme Radius")
        #expect(loginInfo.oauth?.id == .radius)
        #expect(loginInfo.apiKey?.envVars == ["RADIUS_API_KEY"])

        // Env fallback works for custom Radius gateways.
        #expect(registry.hasConfiguredAuth(provider: "acme-radius", env: ["RADIUS_API_KEY": "env-rad-key"]))
        #expect(registry.getProviderAuthStatus("acme-radius", env: ["RADIUS_API_KEY": "env-rad-key"]) ==
            ProviderAuthStatus(configured: true, source: "environment", label: "RADIUS_API_KEY"))

        // OAuth login via ModelRegistry.loginOAuth writes under "acme-radius", NOT "radius".
        try await registry.loginOAuth("acme-radius", callbacks: OAuthLoginCallbacks(
            onAuth: { _ in },
            onPrompt: { _ in "" },
            onSelect: { _ in "device-code" }
        ))
        #expect(auth.has("acme-radius"))
        #expect(!auth.has(RADIUS_PROVIDER_ID))
        if case .oauth(let saved) = auth.get("acme-radius") {
            #expect(saved.access == "acme-initial-access")
            #expect(saved.refresh == "acme-initial-rt")
        } else {
            Issue.record("Expected stored OAuth credential for acme-radius")
        }

        // Dynamic catalog refresh fetches chat, image, and classifier models and preserves catalog baseUrl.
        let refreshResult = await registry.refresh(ModelsRefreshOptions(allowNetwork: true, providers: ["acme-radius"]))
        #expect(refreshResult.errors.isEmpty)
        let chat = try #require(registry.find("acme-radius", "acme-auto"))
        #expect(chat.api == .piMessages)
        #expect(chat.baseUrl == "https://gw.acme.test/v1")
        let img = try #require(registry.getModelOfType(.image, provider: "acme-radius", modelId: "custom-img"))
        #expect(img.catalog.baseUrl == "https://gw.acme.test/v1")
        let cls = try #require(registry.getModelOfType(.classifier, provider: "acme-radius", modelId: "custom-cls"))
        #expect(cls.catalog.baseUrl == "https://gw.acme.test/v1")

        // Expire the stored token and verify both getApiKeyAndHeaders and getApiKeyForProvider (MCP path)
        // trigger the locked refresh against https://gw.acme.test/v1/oauth/token.
        auth.set("acme-radius", credential: .oauth(OAuthCredential(
            access: "stale-access",
            refresh: "acme-initial-rt",
            expires: Date().timeIntervalSince1970 * 1000 - 10_000
        )))

        // Direct AuthStorage call without refresh hook returns nil for expired custom-gateway token.
        let directExpired = await auth.getApiKey("acme-radius")
        #expect(directExpired == nil)

        // MCP providerToken path via ModelRegistry.getApiKeyForProvider refreshes under the lock.
        let mcpToken = await registry.getApiKeyForProvider("acme-radius")
        #expect(mcpToken == "acme-refreshed-access")

        // Now that it is fresh, direct AuthStorage.getApiKey returns the fresh access token.
        let directFresh = await auth.getApiKey("acme-radius")
        #expect(directFresh == "acme-refreshed-access")

        // Expire again and verify getApiKeyAndHeaders also refreshes under the lock.
        auth.set("acme-radius", credential: .oauth(OAuthCredential(
            access: "stale-again",
            refresh: "acme-refreshed-rt",
            expires: Date().timeIntervalSince1970 * 1000 - 10_000
        )))
        let modelAuth = await registry.getApiKeyAndHeaders(chat)
        #expect(modelAuth.ok)
        #expect(modelAuth.apiKey == "acme-refreshed-access")
    }

    @Test func repointAndRemoveCustomGatewayDeletesStoredCatalog() async throws {
        let dir = try makeTempModelsDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeModelsJson(in: dir, providers: [
            "acme-radius": [
                "name": "Acme A",
                "baseUrl": "https://gw-a.acme.test",
                "oauth": "radius",
            ],
        ])

        let http = CustomGatewayMockHTTPClient { request in
            let url = try #require(request.url)
            if url.host == "gw-a.acme.test" {
                return jsonHTTPResponse(url: url, data: makeGatewayConfigJSON(baseUrl: "https://gw-a.acme.test/v1", chatId: "model-a"))
            }
            if url.host == "gw-b.acme.test" {
                return jsonHTTPResponse(url: url, data: makeGatewayConfigJSON(baseUrl: "https://gw-b.acme.test/v1", chatId: "model-b"))
            }
            return jsonHTTPResponse(url: url, status: 404, data: Data())
        }

        let auth = AuthStorage.inMemory([
            "acme-radius": .oauth(OAuthCredential(
                access: "token-a",
                refresh: "rt-a",
                expires: Date().timeIntervalSince1970 * 1000 + 3_600_000
            )),
        ])
        let store = InMemoryCodingAgentModelsStore()
        let registry = ModelRegistry(
            auth,
            dir.path,
            modelsStore: store,
            remoteHTTPClient: http,
            networkEnabled: true
        )

        // Initial fetch caches gw-a models in ModelsStore.
        _ = await registry.refresh(ModelsRefreshOptions(allowNetwork: true, providers: ["acme-radius"]))
        #expect(registry.find("acme-radius", "model-a")?.baseUrl == "https://gw-a.acme.test/v1")
        #expect(try await store.read(providerId: "acme-radius") != nil)

        // Repoint acme-radius to gw-b and run an OFFLINE refresh:
        // must clear in-memory models, delete the ModelsStore entry, and NOT restore gw-a models.
        try writeModelsJson(in: dir, providers: [
            "acme-radius": [
                "name": "Acme B",
                "baseUrl": "https://gw-b.acme.test",
                "oauth": "radius",
            ],
        ])
        let offlineRepoint = await registry.refresh(ModelsRefreshOptions(allowNetwork: false, providers: ["acme-radius"]))
        #expect(offlineRepoint.errors.isEmpty)
        #expect(registry.find("acme-radius", "model-a") == nil)
        #expect(registry.getAllModels(provider: "acme-radius").isEmpty)
        #expect(try await store.read(providerId: "acme-radius") == nil)

        // Online refresh now fetches from gw-b.
        let onlineRepoint = await registry.refresh(ModelsRefreshOptions(allowNetwork: true, providers: ["acme-radius"]))
        #expect(onlineRepoint.errors.isEmpty)
        #expect(registry.find("acme-radius", "model-b")?.baseUrl == "https://gw-b.acme.test/v1")

        // Removing acme-radius from models.json clears in-memory models and deletes store entry.
        try writeModelsJson(in: dir, providers: [:])
        let removeResult = await registry.refresh(ModelsRefreshOptions(allowNetwork: false))
        #expect(removeResult.errors.isEmpty)
        #expect(registry.getAllModels(provider: "acme-radius").isEmpty)
        #expect(try await store.read(providerId: "acme-radius") == nil)
    }

    @Test func failedStoreDeleteKeepsProviderInvalidatedAndSurfacesError() async throws {
        let dir = try makeTempModelsDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeModelsJson(in: dir, providers: [
            "acme-radius": [
                "name": "Acme A",
                "baseUrl": "https://gw-a.acme.test",
                "oauth": "radius",
            ],
        ])

        let http = CustomGatewayMockHTTPClient { request in
            let url = try #require(request.url)
            return jsonHTTPResponse(url: url, data: makeGatewayConfigJSON(baseUrl: "https://gw-a.acme.test/v1", chatId: "model-a"))
        }

        let auth = AuthStorage.inMemory([
            "acme-radius": .oauth(OAuthCredential(
                access: "token-a",
                refresh: "rt-a",
                expires: Date().timeIntervalSince1970 * 1000 + 3_600_000
            )),
        ])
        let flakyStore = FlakyDeleteModelsStore()
        let registry = ModelRegistry(
            auth,
            dir.path,
            modelsStore: flakyStore,
            remoteHTTPClient: http,
            networkEnabled: true
        )

        _ = await registry.refresh(ModelsRefreshOptions(allowNetwork: true, providers: ["acme-radius"]))
        #expect(registry.find("acme-radius", "model-a") != nil)

        // Repoint while ModelsStore.delete fails.
        try writeModelsJson(in: dir, providers: [
            "acme-radius": [
                "name": "Acme B",
                "baseUrl": "https://gw-b.acme.test",
                "oauth": "radius",
            ],
        ])
        let failedRefresh = await registry.refresh(ModelsRefreshOptions(allowNetwork: false, providers: ["acme-radius"]))
        #expect(failedRefresh.errors["acme-radius"] != nil)
        // Stale gw-a model must NOT have been restored from the persisted entry.
        #expect(registry.find("acme-radius", "model-a") == nil)
        #expect(registry.getAllModels(provider: "acme-radius").isEmpty)

        // A second offline refresh while delete still fails still retries delete and blocks restore.
        let stillFailing = await registry.refresh(ModelsRefreshOptions(allowNetwork: false, providers: ["acme-radius"]))
        #expect(stillFailing.errors["acme-radius"] != nil)
        #expect(registry.find("acme-radius", "model-a") == nil)

        // Once delete recovers, the stale entry is removed and errors clear.
        await flakyStore.setFailDelete(false)
        let recovered = await registry.refresh(ModelsRefreshOptions(allowNetwork: false, providers: ["acme-radius"]))
        #expect(recovered.errors["acme-radius"] == nil)
        #expect(try await flakyStore.read(providerId: "acme-radius") == nil)
    }

    @Test func sharedAuthStorageKeepsCustomGatewaysIsolatedAcrossRegistries() async throws {
        let dirA = try makeTempModelsDir()
        let dirB = try makeTempModelsDir()
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }
        try writeModelsJson(in: dirA, providers: [
            "corp-gw": ["name": "Corp A", "baseUrl": "https://gw-a.corp.test", "oauth": "radius"],
        ])
        try writeModelsJson(in: dirB, providers: [
            "corp-gw": ["name": "Corp B", "baseUrl": "https://gw-b.corp.test", "oauth": "radius"],
        ])

        let httpA = CustomGatewayMockHTTPClient { request in
            let url = try #require(request.url)
            let body = try JSONSerialization.data(withJSONObject: [
                "access_token": "from-\(url.host ?? "unknown")",
                "refresh_token": "rt-a",
                "expires_in": 3600,
            ])
            return jsonHTTPResponse(url: url, data: body)
        }
        let httpB = CustomGatewayMockHTTPClient { request in
            let url = try #require(request.url)
            let body = try JSONSerialization.data(withJSONObject: [
                "access_token": "from-\(url.host ?? "unknown")",
                "refresh_token": "rt-b",
                "expires_in": 3600,
            ])
            return jsonHTTPResponse(url: url, data: body)
        }

        let sharedAuth = AuthStorage.inMemory()
        let regA = ModelRegistry(sharedAuth, dirA.path, modelsStore: InMemoryCodingAgentModelsStore(), remoteHTTPClient: httpA, networkEnabled: false)
        let regB = ModelRegistry(sharedAuth, dirB.path, modelsStore: InMemoryCodingAgentModelsStore(), remoteHTTPClient: httpB, networkEnabled: false)

        sharedAuth.set("corp-gw", credential: .oauth(OAuthCredential(
            access: "old", refresh: "rt-1", expires: Date().timeIntervalSince1970 * 1000 - 1_000
        )))
        let keyA = await regA.getApiKeyForProvider("corp-gw")
        #expect(keyA == "from-gw-a.corp.test")

        sharedAuth.set("corp-gw", credential: .oauth(OAuthCredential(
            access: "old", refresh: "rt-2", expires: Date().timeIntervalSince1970 * 1000 - 1_000
        )))
        let keyB = await regB.getApiKeyForProvider("corp-gw")
        #expect(keyB == "from-gw-b.corp.test")

        #expect(httpA.requests.first?.url?.host == "gw-a.corp.test")
        #expect(httpB.requests.first?.url?.host == "gw-b.corp.test")
    }

    @Test func overridingBuiltInRadiusSuppressesDefaultBaseline() async throws {
        let dir = try makeTempModelsDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeModelsJson(in: dir, providers: [
            RADIUS_PROVIDER_ID: [
                "name": "Private Radius",
                "baseUrl": "https://private-radius.acme.test",
                "oauth": "radius",
            ],
        ])

        let http = CustomGatewayMockHTTPClient { request in
            let url = try #require(request.url)
            return jsonHTTPResponse(url: url, data: makeGatewayConfigJSON(baseUrl: "https://private-radius.acme.test/v1", chatId: "private-only"))
        }

        let auth = AuthStorage.inMemory([
            RADIUS_PROVIDER_ID: .oauth(OAuthCredential(
                access: "priv-token",
                refresh: "priv-rt",
                expires: Date().timeIntervalSince1970 * 1000 + 3_600_000
            )),
        ])
        let registry = ModelRegistry(
            auth,
            dir.path,
            modelsStore: InMemoryCodingAgentModelsStore(),
            remoteHTTPClient: http,
            networkEnabled: true
        )

        // Default radius.pi.dev bundled models (chat, image, classifier) must be suppressed.
        #expect(registry.getAllModels(provider: RADIUS_PROVIDER_ID).isEmpty)

        // Refresh loads from the overridden custom gateway.
        let result = await registry.refresh(ModelsRefreshOptions(allowNetwork: true, providers: [RADIUS_PROVIDER_ID]))
        #expect(result.errors.isEmpty)
        #expect(http.requests.contains { $0.url?.absoluteString == "https://private-radius.acme.test/v1/config" })
        #expect(registry.find(RADIUS_PROVIDER_ID, "private-only")?.baseUrl == "https://private-radius.acme.test/v1")
        #expect(registry.getModelsOfType(.image, provider: RADIUS_PROVIDER_ID).map(\.id) == ["custom-img"])
        #expect(registry.getModelsOfType(.classifier, provider: RADIUS_PROVIDER_ID).map(\.id) == ["custom-cls"])
    }
}
