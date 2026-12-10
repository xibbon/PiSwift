import Foundation
import PiSwiftAI
import PiSwiftCodingAgent
import Testing

private let registrationClient = GoogleAIUltraClient(
    clientId: "test-client.apps.googleusercontent.com", clientSecret: "test-secret"
)
private let ultraID = KnownProvider.googleAIUltra.rawValue
private let ultraCredential = AuthCredential.oauth(OAuthCredential(
    access: "plan-access", refresh: "plan-refresh", expires: 4_000_000_000_000
))

@Suite struct GoogleAIUltraRegistrationTests {
    @Test func hostRegistrationAndLogout() async throws {
        let auth = AuthStorage.inMemory()
        auth.setGoogleAIUltraClient(registrationClient)
        let registry = ModelRegistry(auth, modelsStore: InMemoryCodingAgentModelsStore(), networkEnabled: false)
        let models = registry.getAllModels(provider: ultraID)
        let ids: Set<String> = ["gemini-4-hydrogen", "gemini-4-neon", "gemini-4-carbon", "gemini-3.5-flash-lite"]
        #expect(Set(models.map(\.id)) == ids)
        #expect(models.count == 4)
        #expect(await registry.getAllAvailable(provider: ultraID).isEmpty)
        let login = try #require(registry.getLoginProvider(ultraID))
        #expect(login.apiKey == nil)
        let oauth = try #require(login.oauth)
        #expect(oauth.id == .googleAIUltra && oauth.isSubscription)
        #if os(macOS)
        #expect(oauth.available)
        #else
        #expect(!oauth.available)
        #endif
        #expect(login.name == "Google AI Ultra plan")
        #expect(oauth.loginLabel == "Sign in with Google (AI Ultra)")
        #expect(oauth.signedInLabel == "Google AI Ultra plan connected")
        #expect(getOAuthProviders().count == 8)

        auth.set(ultraID, credential: ultraCredential)
        #expect(Set(await registry.getAllAvailable(provider: ultraID).map(\.id)) == ids)
        let modelID = try #require(defaultModelId(forProvider: ultraID))
        let model = try #require(registry.find(ultraID, modelID))
        #expect(model.id == "gemini-4-hydrogen")
        let initial = await findInitialModel(defaultProvider: ultraID, defaultModelId: modelID, modelRegistry: registry)
        #expect(initial.model?.provider == ultraID && initial.model?.id == modelID)
        let available = await registry.getAvailableOfType(.chat, provider: ultraID)
        let selected = await selectDefaultModel(available: available.compactMap {
            if case .chat(let chat) = $0 { return chat }
            return nil
        }, registry: registry)
        #expect(selected?.id == modelID)

        let request = await registry.resolveModelRequest(model)
        #expect(request.auth.ok && request.auth.hasResolvedAuth)
        #expect(request.auth.apiKey == nil)
        #expect(request.auth.headers == ["Authorization": "Bearer plan-access"])
        #expect(registry.getProviderAuthStatus(ultraID) == ProviderAuthStatus(configured: true, source: "stored"))
        #expect(await registry.credential(for: model, type: .oauth) == "plan-access")
        #expect(await registry.credential(for: model, type: .apiKey) == nil)
        #expect(await registry.getApiKeyForProvider(ultraID) == nil)

        await registry.logout(ultraID)
        #expect(auth.get(ultraID) == nil)
        #expect(await registry.getAllAvailable(provider: ultraID).isEmpty)
        #expect(!registry.getProviderAuthStatus(ultraID).configured)
        #expect(registry.getAllModels(provider: ultraID).count == 4)
    }

    @Test func accountOnlyProviderRejectsKeyCredentials() async throws {
        let auth = AuthStorage.inMemory([ultraID: .apiKey(ApiKeyCredential(key: "wrong-method"))])
        auth.setGoogleAIUltraClient(registrationClient)
        let registry = ModelRegistry(auth, modelsStore: InMemoryCodingAgentModelsStore(), networkEnabled: false)
        let model = try #require(registry.find(ultraID, "gemini-4-hydrogen"))
        #expect(registry.getProviderAuthStatus(ultraID) == ProviderAuthStatus(configured: false, source: "stored"))
        #expect(await registry.getAllAvailable(provider: ultraID).isEmpty)
        #expect(await !registry.isAvailable(model, inlineApiKey: true))
        #expect(await !registry.getApiKeyAndHeaders(model).ok)
        #expect(await registry.getApiKeyForProvider(ultraID) == nil)

        auth.set(ultraID, credential: ultraCredential)
        auth.setRuntimeApiKey(ultraID, "runtime-key")
        #expect(await !registry.isAvailable(model))
        #expect(await !registry.getApiKeyAndHeaders(model).ok)
        #expect(await registry.getApiKeyForProvider(ultraID) == nil)
        // The tag reports the presence of a runtime override even when the method cannot use it.
        #expect(registry.getProviderAuthStatus(ultraID) == ProviderAuthStatus(configured: true, source: "runtime"))
        auth.removeRuntimeApiKey(ultraID)
        #expect(await registry.isAvailable(model))
        #expect(await registry.getApiKeyAndHeaders(model).headers == ["Authorization": "Bearer plan-access"])

        auth.set(ultraID, credential: .apiKey(ApiKeyCredential(key: "custom-key")))
        registry.registerProvider(HookProviderConfig(provider: ultraID, api: model.api, baseUrl: model.baseUrl,
            apiKey: "configured-key", models: [HookProviderModel(id: model.id)]), sourceId: "extension")
        #expect(registry.getLoginProvider(ultraID)?.apiKey != nil)
        #expect(await registry.getAllAvailable(provider: ultraID).map(\.id) == [model.id])
        #expect(await registry.getApiKeyAndHeaders(model).apiKey == "custom-key")
    }

    @Test func sharedStoreControlsCatalogRestoreAndNetworkRefresh() async throws {
        let auth = AuthStorage.inMemory([ultraID: ultraCredential])
        let remote = catalogRow()
        let entry = ModelsStoreEntry(models: [remote], lastModified: try #require(getBuiltinModelDataGeneratedAt()) + 1)
        let cache = InMemoryCodingAgentModelsStore(entries: [ultraID: entry])
        let client = RegistrationCatalogHTTPClient()
        let registry = ModelRegistry(auth, modelsStore: cache, catalogBaseURL: "https://catalog.invalid", remoteHTTPClient: client)
        let second = ModelRegistry(auth, modelsStore: cache, networkEnabled: false)
        let restore = ModelsRefreshOptions(allowNetwork: false, providers: [ultraID])
        let fetch = ModelsRefreshOptions(providers: [ultraID], force: true)
        #expect(registry.getLoginProviders().allSatisfy { $0.id != ultraID })
        #expect((await registry.refresh(fetch)).errors.isEmpty)
        #expect(await client.requests.isEmpty)
        #expect(registry.getAllModels(provider: ultraID).isEmpty)

        auth.setGoogleAIUltraClient(registrationClient)
        #expect((await registry.refresh(restore)).errors.isEmpty)
        #expect(registry.find(ultraID, remote.id)?.id == remote.id)
        #expect((await second.refresh(restore)).errors.isEmpty)
        #expect(second.find(ultraID, remote.id)?.id == remote.id)
        #expect((await registry.refresh(fetch)).errors.isEmpty)
        let requests = await client.requests
        try #require(requests.count == 1)
        let url = try #require(requests[0].url)
        #expect(url.host == "catalog.invalid" && url.path == "/api/models/providers/google-ai-ultra")
        #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [
            URLQueryItem(name: "types", value: "chat,image,classifier")
        ])
        #expect(requests[0].value(forHTTPHeaderField: "Authorization") == nil)

        auth.setGoogleAIUltraClient(nil)
        #expect((await registry.refresh(fetch)).errors.isEmpty)
        #expect(await client.requests.count == 1)
        #expect(registry.getAllModels(provider: ultraID).isEmpty)
        #expect(registry.getLoginProvider(ultraID) == nil)
        #expect((await second.refresh(restore)).errors.isEmpty)
        #expect(second.getAllModels(provider: ultraID).isEmpty)
        #expect(auth.has(ultraID))
    }

    @Test(.timeLimit(.minutes(1))) func disabledSourceCannotPublishAfterRegistrationChanges() async throws {
        let auth = AuthStorage.inMemory([ultraID: ultraCredential])
        auth.setGoogleAIUltraClient(registrationClient)
        let cache = InMemoryCodingAgentModelsStore()
        let (release, releaseRequest) = AsyncStream<Void>.makeStream()
        defer { releaseRequest.finish() }
        let client = RegistrationCatalogHTTPClient(release: release)
        let registry = ModelRegistry(auth, modelsStore: cache, remoteHTTPClient: client)
        async let old = registry.refresh(ModelsRefreshOptions(providers: [ultraID], force: true))
        let deadline = ContinuousClock.now + .seconds(5)
        while await client.requests.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await !client.requests.isEmpty)
        let reload = ModelsRefreshOptions(allowNetwork: false, providers: [])
        auth.setGoogleAIUltraClient(nil)
        _ = await registry.refresh(reload)
        auth.setGoogleAIUltraClient(registrationClient)
        _ = await registry.refresh(reload)
        releaseRequest.finish()
        let result = await old
        #expect(result.errors.isEmpty)
        #expect(try await cache.read(providerId: ultraID) == nil)
    }
}

private func catalogRow() -> Model {
    Model(id: "catalog-only", name: "Catalog only", api: .googleInteractions, provider: ultraID,
          baseUrl: "https://plan.invalid", reasoning: false, input: [.text],
          cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
          contextWindow: 100, maxTokens: 10)
}

private actor RegistrationCatalogHTTPClient: ProviderHTTPClient {
    private(set) var requests: [URLRequest] = []
    let release: AsyncStream<Void>?

    init(release: AsyncStream<Void>? = nil) {
        self.release = release
    }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        requests.append(request)
        if let release {
            for await _ in release { }
        }
        return ProviderHTTPResponse(statusCode: 200, body: try JSONEncoder().encode([catalogRow()]))
    }
}
