import Foundation
import Testing
@testable import PiSwiftAI

private actor V170RequestClient: ProviderHTTPClient {
    private var lastRequest: URLRequest?

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        lastRequest = request
        let frame = "data: {\"id\":\"test\",\"created\":0,\"model\":\"test\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n"
        return ProviderHTTPResponse(statusCode: 200, body: Data(frame.utf8))
    }

    func request() -> URLRequest? { lastRequest }
}

private func v170Model(id: String, provider: String, baseUrl: String, reasoning: Bool,
                       compat: OpenAICompat, thinkingLevelMap: ThinkingLevelMap? = nil) -> Model {
    Model(id: id, name: id, api: .openAICompletions, provider: provider,
          baseUrl: baseUrl, reasoning: reasoning, input: [.text],
          cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
          contextWindow: 262_144, maxTokens: 65_536, compat: compat,
          thinkingLevelMap: thinkingLevelMap)
}

private func v170Request(model: Model, messages: [Message], effort: ThinkingLevel? = nil,
                         maxTokens: Int? = nil, sessionId: String? = nil,
                         headers: ProviderHeaders? = nil, env: [String: String]? = nil) async throws -> URLRequest {
    let client = V170RequestClient()
    let options = OpenAICompletionsOptions(env: env, maxTokens: maxTokens, apiKey: "test",
        httpClient: client, reasoningEffort: effort, cacheRetention: sessionId == nil ? nil : .short,
        sessionId: sessionId, headers: headers)
    _ = await streamOpenAICompletions(model: model,
        context: normalizeContext(Context(messages: messages)), options: options).result()
    return try #require(await client.request())
}

private func v170Payload(model: Model, messages: [Message], effort: ThinkingLevel? = nil,
                         maxTokens: Int? = nil) async throws -> [String: Any] {
    let request = try await v170Request(model: model, messages: messages, effort: effort, maxTokens: maxTokens)
    let body = try #require(request.httpBody)
    return try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
}

private func v170AntLingModel(format: OpenAICompatThinkingFormat, reasoning: Bool = true) -> Model {
    v170Model(id: "Ling-3.1-flash", provider: "ant-ling", baseUrl: "https://api.ant-ling.com/v1",
        reasoning: reasoning,
        compat: OpenAICompat(supportsStore: false, supportsReasoningEffort: false,
            maxTokensField: .maxTokens, thinkingFormat: format, supportsStrictMode: true,
            supportsLongCacheRetention: false),
        thinkingLevelMap: [.off: "off", .minimal: nil, .low: nil, .medium: nil,
                           .high: "high", .xhigh: nil, .max: nil])
}

// openai-completions-tool-choice.test.ts: sends identical requests for the deprecated ant-ling format and deepseek.
@Test(.timeLimit(.minutes(1)), arguments: [nil, ThinkingLevel.high] as [ThinkingLevel?])
func v170AntLingAliasSendsIdenticalRequests(effort: ThinkingLevel?) async throws {
    #expect(OpenAICompatThinkingFormat(rawValue: "ant-ling") == .antLing)
    #expect(try JSONDecoder().decode(OpenAICompatThinkingFormat.self, from: Data(#""ant-ling""#.utf8)) == .antLing)
    let messages: [Message] = [.user(UserMessage(content: .text("Hi")))]
    let legacy = try await v170Payload(model: v170AntLingModel(format: .antLing), messages: messages, effort: effort)
    let deepseek = try await v170Payload(model: v170AntLingModel(format: .deepseek), messages: messages, effort: effort)
    #expect(try JSONSerialization.data(withJSONObject: legacy, options: [.sortedKeys]) ==
        JSONSerialization.data(withJSONObject: deepseek, options: [.sortedKeys]))
}

// openai-completions-tool-choice.test.ts: toggles Ant Ling thinking on or off for every thinking level.
@Test(.timeLimit(.minutes(1))) func v170AntLingTogglesThinking() async throws {
    let model = v170AntLingModel(format: .deepseek)
    #expect(getSupportedThinkingLevels(model) == [.off, .high])
    for level in [ThinkingLevel.minimal, .low, .medium, .high, .xhigh] {
        let body = try await v170Payload(model: model,
            messages: [.user(UserMessage(content: .text("Hi")))], effort: level)
        #expect((body["thinking"] as? [String: String]) == ["type": "enabled"])
        #expect(body["reasoning_effort"] == nil)
    }
    let off = try await v170Payload(model: model,
        messages: [.user(UserMessage(content: .text("Hi")))], maxTokens: 123)
    #expect((off["thinking"] as? [String: String]) == ["type": "disabled"])
    #expect(off["reasoning_effort"] == nil)
    #expect(off["store"] == nil)
    #expect(off["max_tokens"] as? Int == 123)
    #expect(off["max_completion_tokens"] == nil)
}

// openai-completions-tool-choice.test.ts: uses Ant Ling compatibility metadata.
@Test(.timeLimit(.minutes(1))) func v170AntLingNonReasoningOmitsThinking() async throws {
    let body = try await v170Payload(model: v170AntLingModel(format: .deepseek, reasoning: false),
        messages: [.user(UserMessage(content: .text("Hi")))], effort: .high)
    #expect(body["thinking"] == nil)
    #expect(body["reasoning_effort"] == nil)
}

private func v170CloudflareMessages(model: Model) -> [Message] {
    let assistant = AssistantMessage(
        content: [.toolCall(ToolCall(id: "tool-1", name: "bash", arguments: ["command": AnyCodable("true")]))],
        api: model.api, provider: model.provider, model: model.id,
        usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
        stopReason: .toolUse)
    return [
        .user(UserMessage(content: .text("Run the command"))),
        .assistant(assistant),
        .toolResult(ToolResultMessage(toolCallId: "tool-1", toolName: "bash",
            content: [.text(TextContent(text: "ok"))], isError: false)),
        .user(UserMessage(content: .text("Thanks"))),
    ]
}

// openai-completions-non-null-assistant-content.test.ts: sends %s tool-call-only assistant content as %j.
@Test(.timeLimit(.minutes(1)), arguments: [
    ("@cf/ibm-granite/granite-4.0-h-micro", true),
    ("@cf/meta/llama-3.3-70b-instruct-fp8-fast", true),
    ("@cf/openai/gpt-oss-120b", true),
    ("@cf/openai/gpt-oss-20b", true),
    ("@cf/zai-org/glm-5.3", false),
])
func v170CloudflareToolOnlyAssistantContent(id: String, nonNull: Bool) async throws {
    let model = v170Model(id: id, provider: "cloudflare-workers-ai",
        baseUrl: "https://api.cloudflare.com/client/v4/accounts/test/ai/v1", reasoning: false,
        compat: OpenAICompat(supportsStore: false, requiresNonNullAssistantContent: nonNull,
            supportsStrictMode: true, supportsLongCacheRetention: false))
    let body = try await v170Payload(model: model, messages: v170CloudflareMessages(model: model))
    let messages = try #require(body["messages"] as? [[String: Any]])
    #expect(messages.map { $0["role"] as? String } == ["user", "assistant", "tool", "user"])
    let assistant = messages[1]
    #expect((assistant["tool_calls"] as? [[String: Any]])?.first?["id"] as? String == "tool-1")
    if nonNull {
        #expect(assistant["content"] as? String == "")
    } else {
        #expect(assistant["content"] is NSNull)
    }
}

// The Swift Z.AI raw request path applies the same non-null assistant-content rule.
@Test(.timeLimit(.minutes(1))) func v170RawRequestKeepsToolOnlyAssistantContentNonNull() async throws {
    let model = v170Model(id: "raw-test", provider: "zai", baseUrl: "https://example.invalid/v1",
        reasoning: false, compat: OpenAICompat(requiresNonNullAssistantContent: true, thinkingFormat: .zai))
    let body = try await v170Payload(model: model, messages: v170CloudflareMessages(model: model))
    let messages = try #require(body["messages"] as? [[String: Any]])
    #expect(messages[1]["content"] as? String == "")
    #expect((messages[1]["tool_calls"] as? [[String: Any]])?.first?["id"] as? String == "tool-1")
}

private func v170GatewayModel() -> Model {
    v170Model(id: "workers-ai/@cf/zai-org/glm-5.3", provider: "cloudflare-ai-gateway",
        baseUrl: "https://gateway.ai.cloudflare.com/v1/{CLOUDFLARE_ACCOUNT_ID}/{CLOUDFLARE_GATEWAY_ID}/compat",
        reasoning: true,
        compat: OpenAICompat(supportsStore: false, supportsReasoningEffort: false,
            maxTokensField: .maxTokens, supportsLongCacheRetention: false,
            sendSessionAffinityHeaders: true))
}

private let v170GatewayEnv = ["CLOUDFLARE_ACCOUNT_ID": "account-id", "CLOUDFLARE_GATEWAY_ID": "gateway-id"]

// openai-completions-empty-tools.test.ts:168, conservative fields for the changed GLM 5.3 model.
@Test(.timeLimit(.minutes(1))) func v170GatewayUsesConservativeFields() async throws {
    let request = try await v170Request(model: v170GatewayModel(),
        messages: [.user(UserMessage(content: .text("hi")))], effort: .high,
        maxTokens: 1234, env: v170GatewayEnv)
    let body = try #require(request.httpBody)
    let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    #expect(payload["max_tokens"] as? Int == 1234)
    #expect(payload["max_completion_tokens"] == nil)
    #expect(payload["reasoning_effort"] == nil)
    #expect(payload["store"] == nil)
}

// openai-completions-empty-tools.test.ts:205, resolves the changed GLM 5.3 gateway model URL.
@Test(.timeLimit(.minutes(1))) func v170GatewayResolvesBaseURL() async throws {
    let request = try await v170Request(model: v170GatewayModel(),
        messages: [.user(UserMessage(content: .text("hi")))], env: v170GatewayEnv)
    #expect(request.url?.absoluteString ==
        "https://gateway.ai.cloudflare.com/v1/account-id/gateway-id/compat/chat/completions")
}

// openai-completions-empty-tools.test.ts:238, sends session affinity for the changed GLM 5.3 model.
@Test(.timeLimit(.minutes(1))) func v170GatewaySendsSessionAffinity() async throws {
    let request = try await v170Request(model: v170GatewayModel(),
        messages: [.user(UserMessage(content: .text("hi")))], sessionId: "session-1", env: v170GatewayEnv)
    #expect(request.value(forHTTPHeaderField: "session_id") == "session-1")
    #expect(request.value(forHTTPHeaderField: "x-client-request-id") == "session-1")
    #expect(request.value(forHTTPHeaderField: "x-session-affinity") == "session-1")
}
