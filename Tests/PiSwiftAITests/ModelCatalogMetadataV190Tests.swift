import Foundation
import Testing
@testable import PiSwiftAI

private let cost = ModelCost(input: 1, output: 2, cacheRead: 0, cacheWrite: 0)

private func chat(rank: Double?, label: String?) -> Model {
    Model(id: "claude-haiku-4-5", name: "Claude Haiku 4.5 (latest)", api: .anthropicMessages,
          provider: "anthropic", baseUrl: "https://example.test", reasoning: false,
          input: [.text], cost: cost, contextWindow: 1000, maxTokens: 100,
          compat: OpenAICompat(allowedFallbackModels: [.init(provider: "anthropic", model: "fallback", cost: cost)]),
          rank: rank, label: label)
}

private func classifier(rank: Double?, label: String?) -> ClassifierModel {
    ClassifierModel(id: "classifier", name: "Classifier", api: .cloudflareWorkersAISystemOne,
                    provider: "cloudflare-workers-ai", baseUrl: "https://example.test/{CLOUDFLARE_ACCOUNT_ID}",
                    input: [.text], cost: cost, contextWindow: 1000, rank: rank, label: label)
}

@Test(arguments: [nil, 0, -2.5, 1.25] as [Double?], [nil, "", "preset"] as [String?])
func catalogMetadataRoundTrips(rank: Double?, label: String?) throws {
    let image = ImageModel(id: "image", name: "Image", api: .openrouterImages, provider: "openrouter",
                           baseUrl: "https://example.test", input: [.text], output: [.image],
                           cost: cost, rank: rank, label: label)
    let models: [AnyModel] = [.chat(chat(rank: rank, label: label)), .image(image),
                              .classifier(classifier(rank: rank, label: label))]
    for model in models {
        let data = try JSONEncoder().encode(model)
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(fields.keys.contains("rank") == (rank != nil))
        #expect(fields.keys.contains("label") == (label != nil))
        #expect(fields["rank"] as? Double == rank)
        #expect(fields["label"] as? String == label)
        let decoded = try JSONDecoder().decode(AnyModel.self, from: data)
        #expect(decoded.rank == rank)
        #expect(decoded.label == label)
    }
}

@Test func chatMetadataDecodesFromVersion180() throws {
    let data = Data("""
        {"id":"m","name":"M","api":"openai-responses","provider":"openai","baseUrl":"https://example.test",
         "reasoning":false,"input":["text"],"cost":{"input":1,"output":2,"cacheRead":0,"cacheWrite":0},
         "contextWindow":1000,"maxTokens":100}
        """.utf8)
    let model = try JSONDecoder().decode(Model.self, from: data)
    #expect(model.rank == nil)
    #expect(model.label == nil)
}

@Test func chatModelCopiesPreserveCatalogMetadata() {
    let model = chat(rank: -1.5, label: "preset")
    let corrected = applyingModelNameCorrection(model)
    #expect(corrected.name == "Claude Haiku 4.5")
    let fallback = anthropicUsageModel(model, servingModel: "fallback")
    #expect(fallback.id == "fallback")
    let relocated = model.with(baseUrl: "https://updated.test")
    #expect(relocated.baseUrl == "https://updated.test")
    for copy in [corrected, fallback, relocated] {
        #expect(copy.rank == -1.5)
        #expect(copy.label == "preset")
    }
    let resolved = resolveCloudflareModel(classifier(rank: 0, label: ""), env: ["CLOUDFLARE_ACCOUNT_ID": "account"])
    #expect(resolved.baseUrl == "https://example.test/account")
    #expect(resolved.rank == 0)
    #expect(resolved.label == "")
}

@Test func mistralInitializerPreservesCatalogMetadata() {
    let model = Model(id: "m", name: "M", api: .mistralConversations, provider: "mistral",
                      baseUrl: "https://example.test", reasoning: false, input: [.text], cost: cost,
                      contextWindow: 1000, maxTokens: 100, compat: MistralConversationsCompat(),
                      rank: 0, label: "")
    #expect(model.rank == 0)
    #expect(model.label == "")
}

private struct PersonalizationClient: ProviderHTTPClient {
    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        let data = Data(#"{"data":[{"id":"claude-haiku-4-5","context_length":456}]}"#.utf8)
        return ProviderHTTPResponse(statusCode: 200, body: data)
    }
}

@Test func openRouterPersonalizationPreservesCatalogMetadata() async throws {
    let models = try await personalizeOpenRouterCatalog([.chat(chat(rank: 1.5, label: "preset"))],
        credential: "key", client: PersonalizationClient())
    guard case .chat(let model) = models.first else {
        Issue.record("Missing chat model")
        return
    }
    #expect(model.contextWindow == 456)
    #expect(model.rank == 1.5)
    #expect(model.label == "preset")
}

extension ApiRegistryTests {
    @Test func fauxRegistrationPreservesCatalogMetadata() throws {
        let registration = registerFauxProvider(.init(api: Api.piVirtual.rawValue, models: [
            .init(id: "m", rank: 0, label: ""), .init(id: "n")
        ]))
        defer { registration.unregister() }
        let model = try #require(registration.getModel(id: "m"))
        #expect(model.rank == 0)
        #expect(model.label == "")
        let other = try #require(registration.getModel(id: "n"))
        #expect(other.rank == nil)
        #expect(other.label == nil)
    }
}

private struct ExistingCatalogEntry: CatalogModel {
    let id = "m"
    let name = "M"
    let provider: Provider = "custom"
    let baseUrl = "https://example.test"
    let input: [ModelInput] = [.text]
    let inputLimits: ModelInputLimits? = nil
    let cost = ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0)
    let headers: ProviderHeaders? = nil
}

@Test func existingCatalogConformerGetsDefaultMetadata() {
    let entry: any CatalogModel = ExistingCatalogEntry()
    #expect(entry.rank == nil)
    #expect(entry.label == nil)
}
