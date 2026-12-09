import Foundation
import Testing
@testable import PiSwiftAI

private actor GroqRequestClient: ProviderHTTPClient {
    private(set) var requests: [URLRequest] = []

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        requests.append(request)
        let frame = #"data: {"id":"test","created":0,"model":"test","object":"chat.completion.chunk","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"#
        return ProviderHTTPResponse(statusCode: 200, body: Data((frame + "\n\ndata: [DONE]\n\n").utf8))
    }
}

@Suite(.timeLimit(.minutes(1)))
struct CatalogV180DirectTests {
    // v1.8.0 supports-xhigh.test.ts:81–86.
    @Test func haiku45HasNoExtendedThinkingEffort() throws {
        let model = try #require(getModel(provider: "anthropic", modelId: "claude-haiku-4-5"))
        let levels = getSupportedThinkingLevels(model)
        #expect(!levels.contains(.xhigh))
        #expect(!levels.contains(.max))
    }

    // v1.8.0 qwen-token-plan-models.test.ts:122–138, 239–251.
    @Test(arguments: ["qwen-token-plan-individual", "qwen-token-plan-individual-cn"])
    func individualPlansExposeLowEffort(_ provider: String) throws {
        for id in ["deepseek-v4-flash-0731", "deepseek-v4-pro-0813", "glm-5.3", "deepseek-v4-pro"] {
            let model = try #require(getModel(provider: provider, modelId: id))
            let map = try #require(model.thinkingLevelMap)
            #expect(map.keys.contains(.low))
            #expect((map[.low] ?? nil) == (id == "deepseek-v4-pro" ? nil : "low"))
        }
    }

    @Test func nativeDeepSeekMiddleSystemMessages() throws {
        let flash = try #require(getModel(provider: "deepseek", modelId: "deepseek-flash"))
        let pro = try #require(getModel(provider: "deepseek", modelId: "deepseek-v4-pro"))
        #expect(flash.compat?.supportsMidConvoSystemMessages == true)
        #expect(pro.compat?.supportsMidConvoSystemMessages == nil)
    }

    // v1.8.0 openai-completions-tool-choice.test.ts:320–353.
    @Test(arguments: [
        "openai/gpt-oss-120b", "openai/gpt-oss-20b", "openai/gpt-oss-safeguard-20b", "qwen/qwen3.8-27b",
    ])
    func groqOmitsStrictForPreferredToolSchemas(_ id: String) async throws {
        let model = try #require(getModel(provider: "groq", modelId: id))
        #expect(model.api == .openAICompletions)
        #expect(model.compat?.supportsStrictMode == false)
        let tool = AITool(name: "ping", description: "Ping", parameters: [
            "type": AnyCodable("object"),
            "properties": AnyCodable(["required": ["type": "string"], "optional": ["type": "string"]]),
            "required": AnyCodable(["required"]),
        ], constrainedSampling: .jsonSchema(strict: .prefer))
        let client = GroqRequestClient()
        let context = Context(messages: [.user(UserMessage(content: .text("Call ping")))], tools: [tool])
        let result = await streamOpenAICompletions(model: model, context: normalizeContext(context),
            options: OpenAICompletionsOptions(apiKey: "test", httpClient: client)).result()
        #expect(result.stopReason == .stop)
        let requests = await client.requests
        #expect(requests.count == 1)
        let data = try #require(requests.first?.httpBody)
        let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(payload["model"] as? String == id)
        let tools = try #require(payload["tools"] as? [[String: Any]])
        let function = try #require(tools.first?["function"] as? [String: Any])
        #expect(function["name"] as? String == "ping")
        #expect(function["strict"] == nil)
        let schema = try #require(function["parameters"] as? [String: Any])
        #expect(schema["required"] as? [String] == ["required"])
    }
}
