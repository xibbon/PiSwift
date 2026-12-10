import Foundation
import PiSwiftAI
import PiSwiftCodingAgent
import Testing

private let catalogURL = "https://catalog.example.invalid"

private func directoryWithModels(_ providers: [String: Any]) throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let data = try JSONSerialization.data(withJSONObject: ["providers": providers])
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try data.write(to: directory.appendingPathComponent("models.json"))
    return directory
}

@Test func extensionCatalogMetadataSurvivesRegistrationAndRefresh() async throws {
    let registry = ModelRegistry(.inMemory(), modelsStore: InMemoryModelsStore(), networkEnabled: false)
    let provider = "catalog-extension"
    let models: [HookProviderModelConfig] = [
        .chat(.init(id: "shared", samplingParamsByThinkingLevel: [.high: ["top_k": AnyCodable(3)]],
                    rank: -1.5, label: "chat")),
        .image(.init(id: "shared", api: .openrouterImages, rank: 0, label: "")),
        .classifier(.init(id: "shared", api: .typesafeSystemOne, contextWindow: 512,
                          compat: .init(imageInput: .assets), rank: 2.5, label: "classifier")),
        .chat(.init(id: "default")),
        .image(.init(id: "default", api: .openrouterImages)),
        .classifier(.init(id: "default", api: .typesafeSystemOne, contextWindow: 256))
    ]
    #expect(models.map(\.rank) == [-1.5, 0, 2.5, nil, nil, nil])
    #expect(models.map(\.label) == ["chat", "", "classifier", nil, nil, nil])
    registry.registerProvider(.init(provider: provider, api: .openAICompletions, baseUrl: catalogURL,
                                    models: models), sourceId: "catalog-extension")

    func checkModels() throws {
        let chat = try #require(registry.find(provider, "shared"))
        #expect(chat.rank == -1.5)
        #expect(chat.label == "chat")
        #expect(chat.samplingParamsByThinkingLevel?[.high]?["top_k"] == AnyCodable(3))
        let image = try #require(registry.getModelOfType(.image, provider: provider, modelId: "shared"))
        #expect(image.rank == 0)
        #expect(image.label == "")
        let entry = try #require(registry.getModelOfType(.classifier, provider: provider, modelId: "shared"))
        guard case .classifier(let classifier) = entry else { Issue.record("Expected a classifier"); return }
        #expect(classifier.rank == 2.5)
        #expect(classifier.label == "classifier")
        #expect(classifier.compat?.imageInput == .assets)
        for type in [ModelType.chat, .image, .classifier] {
            let model = try #require(registry.getModelOfType(type, provider: provider, modelId: "default"))
            #expect(model.rank == nil)
            #expect(model.label == nil)
        }
    }

    try checkModels()
    let result = await registry.refresh(.init(allowNetwork: false, providers: [provider]))
    #expect(result.errors.isEmpty)
    try checkModels()

    // An extension can replace the list for its source by registering again.
    let replacement: [HookProviderModelConfig] = [
        .chat(.init(id: "shared", rank: 1, label: "new chat")),
        .image(.init(id: "shared", api: .openrouterImages, rank: 2, label: "new image")),
        .classifier(.init(id: "shared", api: .typesafeSystemOne, contextWindow: 512,
                          rank: 3, label: "new classifier"))
    ]
    registry.registerProvider(.init(provider: provider, api: .openAICompletions, baseUrl: catalogURL,
                                    models: replacement), sourceId: "catalog-extension")
    for (type, definition) in zip([ModelType.chat, .image, .classifier], replacement) {
        let model = try #require(registry.getModelOfType(type, provider: provider, modelId: "shared"))
        #expect(model.rank == definition.rank)
        #expect(model.label == definition.label)
        #expect(registry.getModelOfType(type, provider: provider, modelId: "default") == nil)
    }
}

@Test func legacyChatRegistrationKeepsMetadataThroughCopilotRequestResolution() async throws {
    let provider = "github-copilot"
    let registry = ModelRegistry(.inMemory([provider: .apiKey(.init(key: "test-key"))]),
                                 modelsStore: InMemoryModelsStore(), networkEnabled: false)
    let models = [HookProviderModel(id: "legacy-chat", rank: 0, label: "")]
    registry.registerProvider(.init(provider: provider, api: .openAICompletions, baseUrl: catalogURL,
                                    models: models), sourceId: "legacy")
    let chat = try #require(registry.find(provider, "legacy-chat"))
    #expect(chat.compat?.supportsDeveloperRole == false)
    #expect(chat.rank == 0)
    #expect(chat.label == "")
    let request = await registry.resolveModelRequest(chat)
    #expect(request.auth.ok)
    #expect(request.model.baseUrl == "https://api.individual.githubcopilot.com")
    #expect(request.model.rank == 0)
    #expect(request.model.label == "")
}

@Test func individualModelOverridesPreserveExtensionCatalogMetadata() throws {
    let cases: [(field: String, value: Any, applied: (Model) -> Bool)] = [
        ("name", "New name", { $0.name == "New name" }),
        ("baseUrl", "https://regional.example.invalid", { $0.baseUrl == "https://regional.example.invalid" }),
        ("reasoning", true, { $0.reasoning }),
        ("input", ["image"], { $0.input == [.image] }),
        ("contextWindow", 300, { $0.contextWindow == 300 }),
        ("maxTokens", 42, { $0.maxTokens == 42 }),
        ("samplingParams", ["top_k": 3], { $0.samplingParams?["top_k"] == AnyCodable(3) }),
        ("samplingParamsByThinkingLevel", ["high": ["top_k": 4]],
         { $0.samplingParamsByThinkingLevel?[.high]?["top_k"] == AnyCodable(4) }),
        ("thinkingLevelMap", ["high": "strong"], { $0.thinkingLevelMap?[.high] == "strong" }),
        ("cost", ["input": 3.5], { $0.cost.input == 3.5 }),
        ("headers", ["X-Test": "value"], { providerHeaderValue($0.headers, name: "X-Test") == "value" }),
        ("compat", ["supportsStore": true], { $0.compat?.supportsStore == true }),
        ("inputLimits", ["maxRequestBytes": 45], { $0.inputLimits?.maxRequestBytes == 45 }),
        ("promptCache", ["short": 150], { $0.promptCache?.short == 150 })
    ]
    let provider = "override-extension"
    let overrides = Dictionary(uniqueKeysWithValues: cases.map { ($0.field, [$0.field: $0.value]) })
    let directory = try directoryWithModels([provider: ["modelOverrides": overrides]])
    defer { try? FileManager.default.removeItem(at: directory) }
    let registry = ModelRegistry(.inMemory(), directory.path, modelsStore: InMemoryModelsStore(), networkEnabled: false)
    #expect(registry.getError() == nil)
    let models = cases.map { HookProviderModel(id: $0.field, rank: -0.5, label: "preset") }
    registry.registerProvider(.init(provider: provider, api: .openAICompletions, baseUrl: catalogURL,
                                    models: models), sourceId: "overrides")
    for item in cases {
        let model = try #require(registry.find(provider, item.field))
        #expect(item.applied(model), "Expected the \(item.field) override")
        #expect(model.rank == -0.5, "Lost rank after the \(item.field) override")
        #expect(model.label == "preset", "Lost label after the \(item.field) override")
    }
}

@Test func customModelJSONIgnoresRankAndLabelAndOverridesPreserveCatalogValues() async throws {
    let provider = "openai"
    let directory = try directoryWithModels([provider: [
        "api": "openai-responses", "baseUrl": "https://regional.example.invalid",
        "models": [["id": "custom", "rank": 9, "label": "ignored"]],
        "modelOverrides": ["gpt-4o": ["name": "Regional", "rank": 10, "label": "ignored"]]
    ]])
    defer { try? FileManager.default.removeItem(at: directory) }
    let cost = ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0)
    let models: [AnyModel] = [
        .chat(.init(id: "gpt-4o", name: "Original", api: .openAIResponses, provider: provider,
                    baseUrl: catalogURL, reasoning: false, input: [.text], cost: cost,
                    contextWindow: 4096, maxTokens: 128, rank: -2.25, label: "catalog")),
        .image(.init(id: "shared", name: "Image", api: .openrouterImages, provider: provider,
                     baseUrl: catalogURL, input: [.text], output: [.image], cost: cost, rank: 0, label: "")),
        .classifier(.init(id: "shared", name: "Classifier", api: .typesafeSystemOne, provider: provider,
                          baseUrl: catalogURL, input: [.text], cost: cost, contextWindow: 512,
                          rank: 4, label: "classifier"))
    ]
    let stored = ModelsStoreEntry(models: models, lastModified: (getBuiltinModelDataGeneratedAt() ?? 0) + 1)
    let registry = ModelRegistry(.inMemory([provider: .apiKey(.init(key: "test-key"))]), directory.path,
                                 modelsStore: InMemoryModelsStore(entries: [provider: stored]), networkEnabled: false)
    let result = await registry.refresh(.init(allowNetwork: false, providers: [provider]))
    #expect(result.errors.isEmpty)
    #expect(registry.getError() == nil)
    let custom = try #require(registry.find(provider, "custom"))
    #expect(custom.rank == nil)
    #expect(custom.label == nil)
    #expect(registry.find(provider, "gpt-4o")?.name == "Regional")
    for original in models {
        let model = try #require(registry.getModelOfType(original.type, provider: provider, modelId: original.id))
        #expect(model.catalog.baseUrl == "https://regional.example.invalid")
        #expect(model.rank == original.rank)
        #expect(model.label == original.label)
    }
}
