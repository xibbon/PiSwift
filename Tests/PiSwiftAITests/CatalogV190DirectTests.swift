import Foundation
import Testing
@testable import PiSwiftAI

private struct UltraCatalogRow {
    let id: String
    let name: String
    let levels: [ModelThinkingLevel]
}

private let ultraRows = [
    UltraCatalogRow(id: "gemini-3.5-flash-lite", name: "Gemini 3.5 Flash-Lite", levels: [.minimal, .low, .medium, .high]),
    UltraCatalogRow(id: "gemini-4-carbon", name: "Gemini 4 Carbon", levels: [.low, .medium, .high]),
    UltraCatalogRow(id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen", levels: [.low, .medium, .high, .xhigh]),
    UltraCatalogRow(id: "gemini-4-neon", name: "Gemini 4 Neon", levels: [.low, .medium, .high, .xhigh]),
]

private func checkUltraModel(_ model: Model, against row: UltraCatalogRow) throws {
    #expect(model.id == row.id)
    #expect(model.name == row.name)
    #expect(model.provider == "google-ai-ultra")
    #expect(model.api == .googleInteractions)
    #expect(model.baseUrl == "https://generativelanguage.googleapis.com/v1beta")
    #expect(model.reasoning)
    #expect(model.input == [.text, .image])
    #expect(model.cost == ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0))
    #expect(model.contextWindow == 1_048_576)
    #expect(model.maxTokens == 65_536)
    let resize = ModelImageResizeOptions(maxWidth: 2000, maxHeight: 2000, maxBytes: 4_718_592, jpegQuality: 80)
    let images = ModelImageInputLimits(resize: resize, maxPerRequest: 3600)
    #expect(model.inputLimits == ModelInputLimits(maxRequestBytes: 104_857_600, images: images))

    #expect(getSupportedThinkingLevels(model) == row.levels)
    let map = try #require(model.thinkingLevelMap)
    #expect(Set(map.keys) == Set(ModelThinkingLevel.allCases))
    for level in ModelThinkingLevel.allCases {
        let expected = row.levels.contains(level) ? level.rawValue : nil
        #expect((map[level] ?? nil) == expected)
        if let effort = level.thinkingLevel {
            #expect(mappedThinkingLevel(model: model, level: effort) == expected)
        } else {
            #expect(mappedOffThinkingLevel(model: model) == nil)
        }
    }
}

@Suite struct CatalogV190DirectTests {
    @Test func ultraModelsMatchPlanCatalog() throws {
        #expect(getModels(provider: .googleAIUltra).map(\.id).sorted() == ultraRows.map(\.id))
        for row in ultraRows {
            try checkUltraModel(getModel(provider: .googleAIUltra, modelId: row.id), against: row)
        }
    }

    @Test func ultraProviderReturnsPlanCatalog() throws {
        let client = GoogleAIUltraClient(clientId: "fixture-client", clientSecret: "fixture-secret")
        let models = googleAIUltraProvider(client: client).models.sorted { $0.id < $1.id }
        #expect(models.map(\.id) == ultraRows.map(\.id))
        for (model, row) in zip(models, ultraRows) {
            try checkUltraModel(model, against: row)
        }
    }

    @Test func newChatModelsExposeProviderSettings() throws {
        let fireworks = try #require(getModel(provider: "fireworks", modelId: "accounts/fireworks/routers/glm-5p3-flex-spot"))
        #expect(fireworks.api == .openAICompletions)
        #expect(fireworks.contextWindow == 1_048_573)
        #expect(fireworks.maxTokens == 262_144)
        #expect(fireworks.compat?.sendSessionAffinityHeaders == true)
        #expect(fireworks.cost == ModelCost(input: 0.35, output: 1.1, cacheRead: 0.065, cacheWrite: 0))

        let flint = try #require(getModel(provider: "opencode", modelId: "flint-v1.1-free"))
        #expect(flint.api == .openAICompletions)
        #expect(flint.contextWindow == 262_144)
        #expect(flint.maxTokens == 262_144)
        #expect(flint.compat?.maxTokensField == .maxTokens)

        let muse = try #require(getModel(provider: "opencode-go", modelId: "muse-ember-1.1-free"))
        #expect(muse.api == .openAIResponses)
        #expect(muse.contextWindow == 1_048_576)
        #expect(muse.maxTokens == 270_000)
        #expect(muse.compat?.sessionAffinityFormat == .openaiNosession)

        for provider in ["qwen-token-plan", "qwen-token-plan-cn"] {
            let kimi = try #require(getModel(provider: provider, modelId: "kimi-k3.1-pro"))
            #expect(kimi.api == .openAICompletions)
            #expect(kimi.contextWindow == 1_048_576)
            #expect(kimi.maxTokens == 1_048_576)
            #expect(kimi.compat?.thinkingFormat == .qwen)
        }
    }

    @Test func retiredChatModelsAreAbsent() {
        #expect(getModel(provider: "opencode", modelId: "flint-40b-free") == nil)
        #expect(getModel(provider: "openrouter", modelId: "tencent/hy4-preview") == nil)
    }
}

private actor UltraCatalogHTTPClient: ProviderHTTPClient {
    private(set) var requests: [URLRequest] = []

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        requests.append(request)
        let done = #"data: {"event_type":"interaction.completed","interaction":{"status":"completed"}}"#
        return ProviderHTTPResponse(statusCode: 200, body: Data((done + "\n\n").utf8))
    }
}

// This suite serializes tests that change the process-wide stream registry.
extension ApiRegistryTests {
    @Test func streamSimpleUsesUltraCatalogModel() async throws {
        let model = getModel(provider: .googleAIUltra, modelId: "gemini-4-carbon")
        let client = UltraCatalogHTTPClient()
        let options = SimpleStreamOptions(httpClient: client, reasoning: .max, headers: ["Authorization": "Bearer fixture"])
        let context = Context(messages: [.user(UserMessage(content: .text("Hello")))])
        let result = try await streamSimple(model: model, context: context, options: options).result()
        #expect(result.stopReason == .stop)
        #expect(result.api == .googleInteractions)
        #expect(result.model == model.id)

        let requests = await client.requests
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions:createPerUserQuota")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        let data = try #require(request.httpBody)
        let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(payload["model"] as? String == model.id)
        let config = try #require(payload["generation_config"] as? [String: Any])
        #expect(config["thinking_level"] as? String == "high")
    }
}
