import Foundation
import Testing
import PiSwiftAI
import PiSwiftCodingAgent

func ultraRegistryTestAuth() -> AuthStorage {
    AuthStorage.inMemory([
        "google-ai-ultra": .oauth(OAuthCredential(access: "test-ultra", refresh: nil, expires: nil)),
        "google": .apiKey(ApiKeyCredential(key: "test-google")),
        // Use a local Copilot model list even if the process has a Copilot key.
        "github-copilot": .oauth(OAuthCredential(access: "test-copilot", refresh: nil, expires: nil, availableModelIds: [])),
    ])
}

@Test func stockRegistryOmitsUltraModelsFromAvailabilityAndDefaultSelection() async throws {
    let registry = ModelRegistry(ultraRegistryTestAuth(), modelsStore: InMemoryCodingAgentModelsStore(), networkEnabled: false)
    let provider = KnownProvider.googleAIUltra.rawValue
    let models = PiSwiftAI.getModels(provider: .googleAIUltra)
    let defaultId = try #require(defaultModelId(forProvider: provider))
    let planDefault = try #require(models.first { $0.id == defaultId })

    #expect(registry.find(provider, defaultId) == nil)
    #expect(registry.getAll().allSatisfy { $0.provider != provider })
    #expect(registry.getAllModels(provider: provider).isEmpty)
    #expect(await registry.getAllAvailable(provider: provider).isEmpty)
    let available = await registry.getAvailable()
    #expect(available.contains { $0.provider == "google" })
    #expect(available.allSatisfy { $0.provider != provider })
    #expect(!registry.hasConfiguredAuth(planDefault))
    #expect(await !registry.isAvailable(planDefault, inlineApiKey: true))
    #expect(await selectDefaultModel(available: models, registry: registry) == nil)

    let initial = await findInitialModel(defaultProvider: provider, defaultModelId: defaultId, modelRegistry: registry)
    let fallback = try #require(initial.model)
    #expect(fallback.provider != provider)
}

@Test func explicitUltraRegistrationOffersOnlyTheRegisteredModel() async throws {
    let registry = ModelRegistry(ultraRegistryTestAuth(), modelsStore: InMemoryCodingAgentModelsStore(), networkEnabled: false)
    let provider = KnownProvider.googleAIUltra.rawValue
    let id = try #require(defaultModelId(forProvider: provider))
    let model = try #require(getModel(provider: provider, modelId: id))
    registry.registerProvider(HookProviderConfig(provider: provider, api: model.api, baseUrl: model.baseUrl,
        models: [HookProviderModel(id: id)]), sourceId: "test-host")
    #expect(await registry.getAllAvailable(provider: provider).map(\.id) == [id])
    #expect(await selectDefaultModel(available: [model], registry: registry)?.id == id)

    registry.unregisterProvider(provider, sourceId: "test-host")
    #expect(registry.getAllModels(provider: provider).isEmpty)
    #expect(await !registry.isAvailable(model))
}

private actor UltraRefreshClient: ProviderHTTPClient {
    private(set) var providers: [String] = []

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        if let provider = request.url?.lastPathComponent { providers.append(provider) }
        return ProviderHTTPResponse(statusCode: 200, body: Data(#"{"models":[]}"#.utf8))
    }
}

@Test func stockRegistrySkipsUltraCatalogRestoreAndRefresh() async throws {
    let provider = KnownProvider.googleAIUltra.rawValue
    let models = PiSwiftAI.getModels(provider: .googleAIUltra)
    try #require(!models.isEmpty)
    // This entry is newer than the bundled catalog, so a refresh source would restore it.
    let modified = try #require(getBuiltinModelDataGeneratedAt()) + 1
    let store = InMemoryCodingAgentModelsStore(entries: [provider: ModelsStoreEntry(models: models, lastModified: modified)])
    let client = UltraRefreshClient()
    let registry = ModelRegistry(ultraRegistryTestAuth(), modelsStore: store, remoteHTTPClient: client)
    let restore = await registry.refresh(ModelsRefreshOptions(allowNetwork: false, providers: [provider]))
    #expect(restore.errors.isEmpty)
    #expect(registry.getAllModels(provider: provider).isEmpty)

    let refresh = await registry.refresh(ModelsRefreshOptions(providers: ["google", provider], force: true))
    #expect(refresh.errors.isEmpty)
    #expect(await client.providers == ["google"])
    #expect(registry.getAllModels(provider: provider).isEmpty)
}
