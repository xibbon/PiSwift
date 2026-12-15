import Foundation
import Testing
import PiSwiftAI
@testable import PiSwiftCodingAgent

private final class RadiusAgentMockHTTPClient: ProviderHTTPClient, Sendable {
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

private func makeTempDir(_ prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func sampleRadiusGatewayJSON(
    baseUrl: String = "https://radius.example/v1",
    includeModels: Bool = true
) -> String {
    if !includeModels {
        return #"{"baseUrl":"\#(baseUrl)","models":[],"decision":[],"images":[]}"#
    }
    return """
    {
      "baseUrl": "\(baseUrl)",
      "models": [
        {
          "id": "org-chat",
          "name": "Org Chat",
          "reasoning": true,
          "input": ["text"],
          "cost": { "input": 1, "output": 2, "cacheRead": 0.1, "cacheWrite": 0 },
          "contextWindow": 200000,
          "maxTokens": 32000
        }
      ],
      "decision": [
        {
          "id": "org-decision",
          "name": "Org Decision",
          "input": ["text"],
          "cost": { "input": 0.1, "output": 0.2, "cacheRead": 0, "cacheWrite": 0 },
          "contextWindow": 64000
        }
      ],
      "images": [
        {
          "id": "org-image",
          "name": "Org Image",
          "input": ["text"],
          "output": ["image"],
          "cost": { "input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0 }
        }
      ]
    }
    """
}

@Suite("Radius coding-agent integration")
struct RadiusCodingAgentTests {
    @Test func gatewayUrlHonorsOverrideAndPreferredProvidersMatchUpstream() {
        #expect(getRadiusGatewayUrl(env: [:]) == "https://radius.pi.dev")
        #expect(getRadiusGatewayUrl(env: [ENV_RADIUS_GATEWAY: "staging.radius.example///"]) == "https://staging.radius.example")
        #expect(RADIUS_MCP_URL == "https://radius.pi.dev/mcp")
        #expect(PREFERRED_PROVIDER_IDS == ["radius", "openrouter"])
        #expect(isPreferredProvider("radius"))
        #expect(isPreferredProvider("openrouter"))
        #expect(!isPreferredProvider("openai"))
    }

    @Test func planRadiusMcpServerHandlesFreshCollisionUpdateAndNoop() throws {
        let dir = try makeTempDir("radius-mcp")
        defer { try? FileManager.default.removeItem(at: dir) }

        // Fresh global mcp.json -> adds "radius"
        let first = try #require(planRadiusMcpServer(providerId: "radius", agentDir: dir, cwd: dir))
        #expect(first.name == "radius")
        #expect(first.mcpPath == dir.appendingPathComponent("mcp.json"))
        #expect(first.config.url == RADIUS_MCP_URL)
        #expect(first.config.auth == McpServerAuthConfig(provider: "radius"))
        #expect(first.config.oauth == nil)

        let wasReplaced1 = try addMcpServerConfig(path: first.mcpPath, name: first.name, config: first.config)
        #expect(!wasReplaced1)

        // Same provider already configured -> nil
        #expect(planRadiusMcpServer(providerId: "radius", agentDir: dir, cwd: dir) == nil)

        // Different provider on same URL -> updates auth and strips oauth
        var withOAuth = first.config
        withOAuth.auth = nil
        withOAuth.oauth = McpOAuthConfig(clientId: "old-client")
        _ = try addMcpServerConfig(path: first.mcpPath, name: "radius", config: withOAuth)

        let updated = try #require(planRadiusMcpServer(providerId: "radius", agentDir: dir, cwd: dir))
        #expect(updated.name == "radius")
        #expect(updated.config.auth == McpServerAuthConfig(provider: "radius"))
        #expect(updated.config.oauth == nil)
        let wasReplaced2 = try addMcpServerConfig(path: updated.mcpPath, name: updated.name, config: updated.config)
        #expect(wasReplaced2)

        // Namespace collision with another server named "radius" -> "radius-mcp", then "radius-mcp-2"
        let dir2 = try makeTempDir("radius-mcp-collision")
        defer { try? FileManager.default.removeItem(at: dir2) }
        let mcpPath2 = dir2.appendingPathComponent("mcp.json")
        _ = try addMcpServerConfig(path: mcpPath2, name: "radius", config: McpServerConfig(url: "https://other.example/mcp"))
        let plan2 = try #require(planRadiusMcpServer(providerId: "radius", agentDir: dir2, cwd: dir2))
        #expect(plan2.name == "radius-mcp")
        _ = try addMcpServerConfig(path: mcpPath2, name: "radius-mcp", config: McpServerConfig(url: "https://other2.example/mcp"))
        let plan3 = try #require(planRadiusMcpServer(providerId: "radius", agentDir: dir2, cwd: dir2))
        #expect(plan3.name == "radius-mcp-2")
    }

    @Test func authStorageRoundTripsScopeAndLegacyGatewayConfig() throws {
        let dir = try makeTempDir("radius-auth-roundtrip")
        defer { try? FileManager.default.removeItem(at: dir) }
        let authPath = dir.appendingPathComponent("auth.json").path

        let config = RadiusGatewayConfig(
            baseUrl: "https://legacy.radius.example/v1",
            models: [
                RadiusGatewayModel(
                    id: "auto", name: "Auto", reasoning: false, input: [.text],
                    cost: ModelCost(input: 1, output: 2, cacheRead: 0, cacheWrite: 0),
                    contextWindow: 128_000, maxTokens: 16_384
                ),
            ]
        )
        let storage = AuthStorage.create(authPath)
        storage.set(RADIUS_PROVIDER_ID, credential: .oauth(OAuthCredential(
            access: "access-1",
            refresh: "refresh-1",
            expires: Date().timeIntervalSince1970 * 1000 + 3_600_000,
            scope: "gateway offline_access",
            gatewayConfig: config
        )))

        let reloaded = AuthStorage.create(authPath)
        guard case .oauth(let cred) = reloaded.get(RADIUS_PROVIDER_ID) else {
            Issue.record("Expected oauth credential"); return
        }
        #expect(cred.scope == "gateway offline_access")
        #expect(cred.gatewayConfig == config)
    }

    @Test func radiusCatalogReplacesBundledChatImageAndClassifierModels() async throws {
        let store = InMemoryModelsStore()
        let auth = AuthStorage.inMemory([
            RADIUS_PROVIDER_ID: .apiKey(ApiKeyCredential(key: "radius-key")),
        ])
        let jsonBox = LockedState(sampleRadiusGatewayJSON(baseUrl: "https://radius.example/v1", includeModels: true))
        let client = RadiusAgentMockHTTPClient { _ in
            ProviderHTTPResponse(
                statusCode: 200,
                headers: ["content-type": "application/json"],
                body: Data(jsonBox.withLock { $0 }.utf8)
            )
        }
        let registry = ModelRegistry(auth, nil, modelsStore: store, remoteHTTPClient: client, networkEnabled: true)

        // Before refresh: bundled baseline models exist (chat + image + classifier).
        #expect(registry.find(RADIUS_PROVIDER_ID, "deepseek-v4.1-flash") != nil)
        #expect(registry.getAllModels().contains { $0.provider == RADIUS_PROVIDER_ID && $0.type == .image })
        #expect(registry.getAllModels().contains { $0.provider == RADIUS_PROVIDER_ID && $0.type == .classifier })

        // After network refresh: dynamic catalog replaces bundled baseline across ALL types.
        let result = await registry.refresh(ModelsRefreshOptions(allowNetwork: true, providers: [RADIUS_PROVIDER_ID]))
        #expect(result.errors.isEmpty)
        #expect(registry.getAll().filter { $0.provider == RADIUS_PROVIDER_ID }.map(\.id) == ["org-chat"])
        #expect(registry.find(RADIUS_PROVIDER_ID, "deepseek-v4.1-flash") == nil)
        #expect(registry.getAllModels().filter { $0.provider == RADIUS_PROVIDER_ID && $0.type == .classifier }.map(\.id) == ["org-decision"])
        #expect(registry.getAllModels().filter { $0.provider == RADIUS_PROVIDER_ID && $0.type == .image }.map(\.id) == ["org-image"])

        // When org disables ALL models: empty dynamic catalog clears ALL bundled baseline models.
        jsonBox.withLock { $0 = sampleRadiusGatewayJSON(baseUrl: "https://radius.example/v1", includeModels: false) }
        let emptyResult = await registry.refresh(ModelsRefreshOptions(allowNetwork: true, providers: [RADIUS_PROVIDER_ID], force: true))
        #expect(emptyResult.errors.isEmpty)
        #expect(registry.getAll().filter { $0.provider == RADIUS_PROVIDER_ID }.isEmpty)
        #expect(registry.getAllModels().filter { $0.provider == RADIUS_PROVIDER_ID }.isEmpty)
    }

    @Test func restoresLegacyGatewayConfigWithoutNetworkAndSkipsUnauthenticatedRefresh() async {
        let legacyConfig = RadiusGatewayConfig(
            baseUrl: "https://legacy.example/v1",
            models: [
                RadiusGatewayModel(
                    id: "legacy-auto", name: "Legacy Auto", reasoning: false, input: [.text],
                    cost: ModelCost(input: 1, output: 2, cacheRead: 0, cacheWrite: 0),
                    contextWindow: 128_000, maxTokens: 16_384
                ),
            ]
        )
        let auth = AuthStorage.inMemory([
            RADIUS_PROVIDER_ID: .oauth(OAuthCredential(
                access: "tok", refresh: "ref",
                expires: Date().timeIntervalSince1970 * 1000 + 3_600_000,
                gatewayConfig: legacyConfig
            )),
        ])
        let store = InMemoryModelsStore()
        let client = RadiusAgentMockHTTPClient { _ in
            Issue.record("Unexpected network request during offline restore")
            return ProviderHTTPResponse(statusCode: 500)
        }
        let registry = ModelRegistry(auth, nil, modelsStore: store, remoteHTTPClient: client, networkEnabled: true)
        let res = await registry.refresh(ModelsRefreshOptions(allowNetwork: false, providers: [RADIUS_PROVIDER_ID]))
        #expect(res.errors.isEmpty)
        #expect(registry.getAll().filter { $0.provider == RADIUS_PROVIDER_ID }.map(\.id) == ["legacy-auto"])
        #expect(registry.find(RADIUS_PROVIDER_ID, "legacy-auto")?.baseUrl == "https://legacy.example/v1")

        // Unauthenticated registry does not fetch radius.pi.dev/v1/config.
        let unauth = AuthStorage.inMemory()
        let unauthClient = RadiusAgentMockHTTPClient { _ in
            ProviderHTTPResponse(statusCode: 200, body: Data(sampleRadiusGatewayJSON().utf8))
        }
        let unauthRegistry = ModelRegistry(unauth, nil, modelsStore: InMemoryModelsStore(), remoteHTTPClient: unauthClient, networkEnabled: true)
        _ = await unauthRegistry.refresh(ModelsRefreshOptions(allowNetwork: true, providers: [RADIUS_PROVIDER_ID]))
        #expect(unauthClient.requests.withLock { $0 }.isEmpty)
    }

    @Test func sessionShareRoutingAndArtifactUpload() async throws {
        let client = RadiusAgentMockHTTPClient { request in
            #expect(request.url?.absoluteString == "https://radius.example/v1/artifacts?visibility=organization&title=Pi%20session")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer rad-tok")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-ndjson")
            return ProviderHTTPResponse(
                statusCode: 200,
                headers: ["content-type": "application/json"],
                body: Data(#"{"artifact":{"canonical_url":"https://radius.example/s/abc123"}}"#.utf8)
            )
        }
        let url = try await uploadRadiusSessionArtifact(
            jsonlData: Data("{\"type\":\"session\"}\n".utf8),
            token: "rad-tok",
            gatewayUrl: "https://radius.example",
            httpClient: client
        )
        #expect(url == "https://radius.example/s/abc123")

        // .auto with Radius token: upload failure MUST NOT fall back to gist.
        var autoSettings = Settings()
        autoSettings.sessionShareDestination = .auto
        let settings = SettingsManager.inMemory(autoSettings)
        let gistCalled = LockedState(false)
        do {
            let _: String = try await shareSession(
                settingsManager: settings,
                resolveRadiusToken: { "rad-tok" },
                uploadRadius: { _ in throw SessionShareError.radiusUploadFailed("server 500") },
                uploadGist: { gistCalled.withLock { $0 = true }; return "gist" }
            )
            Issue.record("Expected radius upload error without gist fallback")
        } catch let error as SessionShareError {
            #expect(error == .radiusUploadFailed("server 500"))
            #expect(!gistCalled.withLock { $0 })
        }

        // .auto without Radius token -> falls back to gist.
        let fallback: String = try await shareSession(
            settingsManager: settings,
            resolveRadiusToken: { nil },
            uploadRadius: { _ in Issue.record("Should not upload to Radius"); return "radius" },
            uploadGist: { "gist-url" }
        )
        #expect(fallback == "gist-url")

        // .radius without token -> throws radiusNotAuthenticated.
        var radiusSettings = Settings()
        radiusSettings.sessionShareDestination = .radius
        let radiusOnly = SettingsManager.inMemory(radiusSettings)
        do {
            let _: String = try await shareSession(
                settingsManager: radiusOnly,
                resolveRadiusToken: { nil },
                uploadRadius: { _ in "radius" },
                uploadGist: { "gist" }
            )
            Issue.record("Expected radiusNotAuthenticated")
        } catch let error as SessionShareError {
            #expect(error == .radiusNotAuthenticated)
        }
    }

    @Test func bugReportUploadSendsMultipartWithOptionalAuth() async throws {
        let client = RadiusAgentMockHTTPClient { request in
            #expect(request.url?.absoluteString == "https://radius.example/v1/bug-reports")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer rad-tok")
            let contentType = request.value(forHTTPHeaderField: "Content-Type") ?? ""
            #expect(contentType.hasPrefix("multipart/form-data; boundary="))
            let bodyText = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            #expect(bodyText.contains("name=\"report.json\""))
            #expect(bodyText.contains("name=\"diagnostics.json\""))
            return ProviderHTTPResponse(
                statusCode: 200,
                headers: ["content-type": "application/json"],
                body: Data(#"{"ok":true,"bug_report":{"id":"br_42"}}"#.utf8)
            )
        }
        let bundle = BugReportBundle(
            metadata: ["version": AnyCodable("1.10.0")],
            diagnostics: ["errors": AnyCodable([])],
            sessionJsonl: nil,
            summary: nil
        )
        let id = try await uploadBugReport(
            bundle,
            token: "rad-tok",
            gatewayUrl: "https://radius.example",
            httpClient: client
        )
        #expect(id == "br_42")

        let failClient = RadiusAgentMockHTTPClient { _ in
            ProviderHTTPResponse(
                statusCode: 400,
                headers: ["content-type": "application/json"],
                body: Data(#"{"ok":false,"description":"payload too large"}"#.utf8)
            )
        }
        do {
            _ = try await uploadBugReport(bundle, gatewayUrl: "https://radius.example", httpClient: failClient)
            Issue.record("Expected upload failure")
        } catch let error as BugReportUploadError {
            #expect(error == .failed("payload too large"))
        }
    }
}
