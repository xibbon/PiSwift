import Foundation
import PiSwiftAI
import Testing
@testable import PiSwiftCodingAgent

private func rankedCatalog(provider: String) -> [AnyModel] {
    let url = "https://catalog.invalid/v1"
    let cost = ModelCost(input: 1, output: 2, cacheRead: 0, cacheWrite: 0)
    return [
        .chat(Model(id: "rank-chat", name: "Chat", api: .openAICompletions, provider: provider,
            baseUrl: url, reasoning: false, input: [.text], cost: cost, contextWindow: 1024, maxTokens: 256,
            rank: 0, label: "Chat label")),
        .image(ImageModel(id: "rank-image", name: "Image", api: .openrouterImages, provider: provider,
            baseUrl: url, input: [.text], output: [.image], cost: cost, rank: 2.5, label: "Image label")),
        .classifier(ClassifierModel(id: "rank-classifier", name: "Classifier", api: .typesafeSystemOne,
            provider: provider, baseUrl: url, input: [.text], cost: cost, contextWindow: 2048,
            rank: 1, label: "Classifier label")),
    ]
}

private func expectRankAndLabel(_ models: [AnyModel], matching expected: [AnyModel]) throws {
    for item in expected {
        let model = try #require(models.first { $0.id == item.id && $0.type == item.type })
        #expect(model.rank == item.rank)
        #expect(model.label == item.label)
    }
}

private struct RankedCatalogClient: ProviderHTTPClient {
    let provider: String
    let models: Data

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        switch request.url?.path {
        case "/api/models/providers/\(provider)":
            return ProviderHTTPResponse(statusCode: 200,
                headers: ["Last-Modified": "Wed, 12 Aug 2037 12:00:00 GMT"], body: models)
        case "/api/v1/models/user" where provider == "openrouter":
            return ProviderHTTPResponse(statusCode: 200, body: Data(
                #"{"data":[{"id":"rank-chat","context_length":8192}]}"#.utf8))
        default:
            Issue.record("Unexpected catalog request at \(String(describing: request.url))")
            return ProviderHTTPResponse(statusCode: 400, body: Data())
        }
    }
}

private func catalogDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

@Test(.timeLimit(.minutes(1)), arguments: ["openai", "openrouter"])
func catalogRankAndLabelSurviveRefreshAndReload(provider: String) async throws {
    let directory = try catalogDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("models-store.json").path
    let expected = rankedCatalog(provider: provider)
    let auth = AuthStorage.inMemory([provider: .apiKey(ApiKeyCredential(key: "test-key"))])
    let client = RankedCatalogClient(provider: provider, models: try JSONEncoder().encode(expected))
    let registry = ModelRegistry(auth, directory.path, modelsStore: FileModelsStore(path),
        catalogBaseURL: "https://catalog.invalid", remoteHTTPClient: client)
    let refreshed = await registry.refresh(.init(providers: [provider]))
    #expect(refreshed.errors.isEmpty)
    try expectRankAndLabel(registry.getAllModels(provider: provider), matching: expected)

    let store = FileModelsStore(path)
    let saved = try #require(try await store.read(providerId: provider))
    try expectRankAndLabel(saved.models, matching: expected)
    if provider == "openrouter" {
        let item = try #require(saved.models.first { $0.id == "rank-chat" })
        guard case .chat(let chat) = item else {
            Issue.record("Expected a personalized chat model")
            return
        }
        #expect(chat.contextWindow == 8192)
    }

    let offline = ModelRegistry(auth, directory.path, modelsStore: store, networkEnabled: false)
    let restored = await offline.refresh(.init(allowNetwork: false, providers: [provider]))
    #expect(restored.errors.isEmpty)
    try expectRankAndLabel(offline.getAllModels(provider: provider), matching: expected)
}

@Test(.timeLimit(.minutes(1)))
func savedOpenRouterImageKeepsRankAndLabelWhenItsApiChanges() async throws {
    let directory = try catalogDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("models-store.json").path
    let expected = rankedCatalog(provider: "openrouter").filter { $0.type == .image }
    try await FileModelsStore(path).write(providerId: "openrouter", entry: ModelsStoreEntry(models: expected))
    let registry = ModelRegistry(AuthStorage.inMemory(), directory.path, modelsStore: FileModelsStore(path),
        networkEnabled: false)
    let restored = await registry.refresh(.init(allowNetwork: false, providers: ["openrouter"]))
    #expect(restored.errors.isEmpty)
    let image = try #require(registry.getModelOfType(.image, provider: "openrouter", modelId: "rank-image"))
    #expect(hasApi(image, api: .openrouterChatImages))
    try expectRankAndLabel([image], matching: expected)
}
