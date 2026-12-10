import Foundation
import Testing
import PiSwiftAI
@testable import PiSwiftAgent

@Test(arguments: [nil, 0, -1.5] as [Double?], [nil, "", "preset"] as [String?])
func proxyRequestEncodesCatalogMetadata(rank: Double?, label: String?) throws {
    let model = Model(id: "m", name: "M", api: .openAIResponses, provider: "openai",
                      baseUrl: "https://example.test", reasoning: false, input: [.text],
                      cost: ModelCost(input: 1, output: 2, cacheRead: 0, cacheWrite: 0),
                      contextWindow: 1000, maxTokens: 100, rank: rank, label: label)
    let data = try encodeProxyRequestPayload(model: model, context: normalizeContext(Context(messages: [])),
        options: ProxyStreamOptions(authToken: "token", proxyUrl: "https://proxy.test"))
    let request = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let payload = try #require(request["model"] as? [String: Any])
    #expect(payload.keys.contains("rank") == (rank != nil))
    #expect(payload.keys.contains("label") == (label != nil))
    #expect(payload["rank"] as? Double == rank)
    #expect(payload["label"] as? String == label)
}
