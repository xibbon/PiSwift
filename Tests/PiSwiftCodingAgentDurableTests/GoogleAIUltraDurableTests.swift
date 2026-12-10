import Foundation
import PiSwiftAI
import PiSwiftChord
import PiSwiftCodingAgent
@testable import PiSwiftCodingAgentDurable
import PiSwiftDurable
import Testing

private let ultraID = "google-ai-ultra"

private func ultraStorage() -> AuthStorage {
    let storage = AuthStorage.inMemory([
        ultraID: .oauth(.init(access: "durable-token", refresh: "test-refresh", expires: 4_102_444_800_000)),
        "github-copilot": .oauth(.init(access: "test", refresh: nil, expires: nil, availableModelIds: [])),
    ])
    storage.setGoogleAIUltraClient(.init(clientId: "test-client.apps.googleusercontent.com", clientSecret: "test-secret"))
    return storage
}

private func ultraRegistry() -> ModelRegistry {
    ModelRegistry(ultraStorage(), modelsStore: InMemoryCodingAgentModelsStore(), networkEnabled: false)
}

@Test func durableSessionUsesHostCredentialStore() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let dependencies = OpenDurableDependencies.live(authStorage: ultraStorage())
    let runtime = try await dependencies.makeModels(directory.path)
    #expect(runtime.available.contains { $0.provider == ultraID && $0.id == "gemini-4-hydrogen" })
}

private actor UltraInferenceHTTP: ProviderHTTPClient {
    private(set) var requests: [URLRequest] = []

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        requests.append(request)
        let frame = #"data: {"event_type":"interaction.completed","interaction":{"status":"completed"}}"#
        return ProviderHTTPResponse(statusCode: 200, body: Data(frame.utf8))
    }
}

@Test func codemodeAndDurableChatSendBearerAtEachRequest() async throws {
    let registry = ultraRegistry()
    let models = await RegistryCodemodeModels.create(registry: registry)
    let model = try #require(models.getModel(provider: ultraID, modelId: "gemini-4-hydrogen"))
    let http = UltraInferenceHTTP()
    let context = Context(messages: [.user(UserMessage(content: .text("Hello")))])
    let options = SimpleStreamOptions(httpClient: http)
    let first = await models.streamSimple(model: model, context: context, options: options).result()
    #expect(first.stopReason == .stop)
    registry.authStorage.set(ultraID, credential: .oauth(.init(access: "new-token", refresh: "test-refresh",
                                                                expires: 4_102_444_800_000)))
    let second = await models.completeSimple(model: model, context: context, options: options)
    #expect(second.stopReason == .stop)
    await registry.logout(ultraID)
    let stale = await models.completeSimple(model: model, context: context,
        options: .init(httpClient: http, headers: ["Authorization": "Bearer durable-token"]))
    #expect(stale.stopReason == .error)
    let requests = await http.requests
    #expect(requests.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer durable-token", "Bearer new-token"])
    for request in requests {
        #expect(request.url?.path.hasSuffix("/interactions:createPerUserQuota") == true)
        #expect(request.url?.query == nil)
        #expect(request.value(forHTTPHeaderField: "DPoP") == nil)
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == nil)
    }
}

// The plan has chat models only. These extension operations check the same adapters
// with a provider that implements deferred, classifier, and image requests.
private func expectUltraAuth(apiKey: String?, headers: ProviderHeaders?) {
    #expect(apiKey == nil)
    #expect(providerHeaderValue(headers, name: "Authorization") == "Bearer durable-token")
}

@Test func codemodeNonChatOperationsForwardHeaderOnlyCredentials() async throws {
    let registry = ultraRegistry()
    registry.registerProvider(HookProviderConfig(provider: ultraID, api: .googleInteractions,
        baseUrl: "https://fixture.invalid", images: [.openrouterImages: { model, _, options in
            expectUltraAuth(apiKey: options?.apiKey, headers: options?.headers)
            return AssistantImages(api: model.api, provider: model.provider, model: model.id, stopReason: .stop)
        }], classifiers: [.typesafeSystemOne: { model, _, options in
            expectUltraAuth(apiKey: options?.apiKey, headers: options?.headers)
            return ClassifierResult(api: model.api, provider: model.provider, model: model.id, answers: [:], stopReason: .stop)
        }], models: [.image(.init(id: "image", api: .openrouterImages)),
                     .classifier(.init(id: "classify", api: .typesafeSystemOne, contextWindow: 512))]),
        sourceId: "ultra-test-operations")
    let models = await RegistryCodemodeModels.create(registry: registry)
    let image = try #require(models.getModelOfType(.image, provider: ultraID, id: "image"))
    let classifier = try #require(models.getModelOfType(.classifier, provider: ultraID, id: "classify"))
    guard case .image(let imageModel) = image, case .classifier(let classifierModel) = classifier else {
        Issue.record("Unexpected model type")
        return
    }
    let result = try await models.generateImages(model: imageModel, context: .init(input: []), operation: .background)
    #expect(result.stopReason == .stop)
    let classified = try await models.classify(model: classifierModel, context: .init(state: [:], questions: [:]),
                                               operation: .background)
    #expect(classified.stopReason == .stop)
}

extension RegistryDeferredModelsTests {
    @Test func codemodeAndDurableDeferredOperationsForwardHeaderOnlyCredentials() async throws {
        let registry = ultraRegistry()
        let models = await RegistryCodemodeModels.create(registry: registry)
        let faux = registerFauxProvider(.init(api: Api.piVirtual.rawValue, provider: ultraID, deferred: .init()))
        defer { faux.unregister() }
        let original = try #require(getApiProvider(.piVirtual))
        let model = try #require(faux.models.first)
        registerApiProvider(ApiProvider(api: .piVirtual, stream: original.stream, streamSimple: original.streamSimple,
            fetchDeferred: { model, _, options in
                expectUltraAuth(apiKey: options?.apiKey, headers: options?.headers)
                let stream = AssistantMessageEventStream()
                let answer = AssistantMessage(content: [], api: model.api, provider: model.provider, model: model.id,
                    usage: .init(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0), stopReason: .stop)
                stream.end(answer)
                return stream
            }, cancelDeferred: { _, _, options in
                expectUltraAuth(apiKey: options?.apiKey, headers: options?.headers)
            }), sourceId: faux.sourceId)
        let handle = DeferredHandle(provider: ultraID, modelId: model.id, api: model.api.rawValue, id: "deferred")
        let result = await models.fetchDeferred(model: model, handle: handle, options: .init())
        #expect(result.stopReason == .stop)
        try await models.cancelDeferred(model: model, handle: handle, options: .init())
    }
}
