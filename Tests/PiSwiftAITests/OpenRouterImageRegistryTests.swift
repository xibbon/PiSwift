import Foundation
import Testing
@testable import PiSwiftAI

private actor ImageRegistryClient: ProviderHTTPClient {
    var requests: [URLRequest] = []

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        requests.append(request)
        let json = request.url?.path.hasSuffix("/chat/completions") == true
            ? #"{"choices":[{"message":{"content":"done"}}]}"#
            : #"{"data":[{"b64_json":"aGk=","media_type":"image/png"}]}"#
        return ProviderHTTPResponse(statusCode: 200, body: Data(json.utf8))
    }
}

extension ApiRegistryTests {
    // images-models.test.ts: "builtinModels exposes OpenRouter image models under the openrouter provider".
    @Test func openRouterImageRegistryDispatchesByDecodedAPI() async throws {
        let routes: [(String, ImageApi, String)] = [
            ("openrouter-chat-images", .openrouterChatImages, "/v1/chat/completions"),
            ("openrouter-images", .openrouterImages, "/v1/images")
        ]
        #expect(ImagesOptions().sessionId == nil)
        for (name, api, path) in routes {
            let client = ImageRegistryClient()
            let decoded = try JSONDecoder().decode(ImageApi.self, from: JSONEncoder().encode(name))
            #expect(decoded == api)
            let model = ImageModel(id: "same-id", name: "Image", api: decoded, provider: "openrouter",
                baseUrl: "https://example.invalid/v1", input: [.text], output: [.image],
                cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0))
            let context = ImagesContext(input: [.text(TextContent(text: "Draw a circle"))])
            let result = await generateImages(model: model, context: context, options: ImagesOptions(
                sessionId: "session-local", env: ["OPENROUTER_API_KEY": "injected"], httpClient: client))
            #expect(result.stopReason == .stop)
            #expect(result.api == decoded)
            #expect(result.output.count == 1)
            let requests = await client.requests
            try #require(requests.count == 1)
            let request = requests[0]
            #expect(request.url?.absoluteString == "https://example.invalid" + path)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer injected")
            #expect(request.allHTTPHeaderFields?.values.contains("session-local") == false)
            let body = try #require(request.httpBody)
            #expect(!String(decoding: body, as: UTF8.self).contains("session-local"))
        }
    }
}

// model-data-validation.test.ts: "keys chat and image models with the same id separately".
@Test func chatAndImageCatalogKeysPreserveTheOperation() throws {
    let image = openRouterChatImageFixture
    let chat = Model(id: image.id, name: image.name, api: .openAICompletions, provider: image.provider,
        baseUrl: image.baseUrl, reasoning: false, input: [.text], cost: image.cost,
        contextWindow: 4096, maxTokens: 1024)
    let merged = mergeCatalogModels([.chat(chat)], [.image(image)])
    let data = try JSONEncoder().encode(merged)
    let records = try JSONDecoder().decode([AnyModel].self, from: data)
    #expect(records.count == 2)
    #expect(records.contains { $0.id == image.id && $0.type == .chat && hasApi($0, api: Api.openAICompletions) })
    #expect(records.contains { $0.id == image.id && $0.type == .image && hasApi($0, api: ImageApi.openrouterChatImages) })
}
