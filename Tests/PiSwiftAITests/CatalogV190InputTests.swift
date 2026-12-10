import Foundation
import Testing
@testable import PiSwiftAI

private actor CatalogInputClient: ProviderHTTPClient {
    let response: ProviderHTTPResponse
    private(set) var requestBody: Data?

    init(status: Int, body: String) {
        response = ProviderHTTPResponse(statusCode: status, body: Data(body.utf8))
    }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        requestBody = request.httpBody
        return response
    }
}

@Suite(.timeLimit(.minutes(1)))
struct CatalogV190InputTests {
    @Test func openCodeSonnetOmitsMidConversationSystemMessagesFlag() throws {
        let model = try #require(getModel(provider: "opencode", modelId: "claude-sonnet-4-6"))
        #expect(model.compat?.supportsMidConvoSystemMessages == nil)
    }

    @Test func openRouterMistralReportsContextOverflow() async throws {
        let model = try #require(getModel(provider: "openrouter", modelId: "mistralai/mistral-large-2512"))
        let message = "This model's maximum context length is 262144 tokens."
        let client = CatalogInputClient(status: 400, body: #"{"error":{"message":"\#(message)"}}"#)
        let result = try await streamSimple(model: model,
            context: Context(messages: [.user(UserMessage(content: .text("Hi")))]),
            options: SimpleStreamOptions(apiKey: "test", httpClient: client)).result()
        #expect(result.stopReason == .error)
        #expect(result.errorMessage?.contains(message) == true)
        #expect(isContextOverflow(result, contextWindow: model.contextWindow))
    }

    @Test(arguments: ["qwen-token-plan", "qwen-token-plan-cn"], [
        "deepseek-v4-pro", "glm-5.1", "glm-5.2", "kimi-k2.6", "kimi-k2.7-code",
        "qwen3.6-flash", "qwen3.6-plus", "qwen3.7-max", "qwen3.7-plus", "qwen3.8-flash", "qwen3.8-max",
    ])
    func qwenTeamModelsSendThinkingFields(provider: String, id: String) async throws {
        let model = try #require(getModel(provider: provider, modelId: id))
        let chunk = #"{"id":"test","object":"chat.completion.chunk","created":0,"model":"\#(id)","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"#
        let client = CatalogInputClient(status: 200, body: "data: \(chunk)\n\ndata: [DONE]\n\n")
        let result = try await streamSimple(model: model,
            context: Context(messages: [.user(UserMessage(content: .text("Hi")))]),
            options: SimpleStreamOptions(apiKey: "test", httpClient: client, reasoning: .high)).result()
        #expect(result.stopReason == .stop, "\(result.errorMessage ?? "")")
        let body = try #require(await client.requestBody)
        let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(payload["enable_thinking"] as? Bool == true)
        #expect(payload["thinking"] == nil)

        if ["deepseek-v4-pro", "glm-5.1", "glm-5.2"].contains(id) {
            let map = try #require(model.thinkingLevelMap)
            for level in [ModelThinkingLevel.minimal, .low, .medium, .xhigh] {
                #expect(map.keys.contains(level))
                #expect((map[level] ?? nil) == nil)
            }
            #expect((map[.high] ?? nil) == "high")
            #expect((map[.max] ?? nil) == "max")
            #expect(payload["reasoning_effort"] as? String == "high")
        }
    }
}
