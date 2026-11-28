import Foundation
import Testing
@testable import PiSwiftAI

private actor CopilotCacheClient: ProviderHTTPClient {
    private let response: Data
    private(set) var requests: [URLRequest] = []

    init(api: Api) {
        if api == .anthropicMessages {
            let events = [
                ("message_start", #"{"type":"message_start","message":{"type":"message","role":"assistant","id":"msg_1","model":"claude-opus-5.5","content":[],"usage":{"input_tokens":10,"output_tokens":0,"cache_read_input_tokens":200000}}}"#),
                ("content_block_start", #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":"answer"}}"#),
                ("content_block_stop", #"{"type":"content_block_stop","index":0}"#),
                ("message_delta", #"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}"#),
                ("message_stop", #"{"type":"message_stop"}"#),
            ]
            response = Data(events.map { "event: \($0.0)\ndata: \($0.1)\n\n" }.joined().utf8)
        } else {
            let events = [
                #"{"type":"response.created","response":{"id":"resp_1"}}"#,
                #"{"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"msg_1","role":"assistant","status":"in_progress","content":[]}}"#,
                #"{"type":"response.output_item.done","output_index":0,"item":{"type":"message","id":"msg_1","role":"assistant","status":"completed","content":[{"type":"output_text","text":"answer","annotations":[]}]}}"#,
                #"{"type":"response.completed","response":{"id":"resp_1","status":"completed"}}"#,
            ]
            response = Data(events.map { "data: \($0)\n\n" }.joined().utf8)
        }
    }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        requests.append(request)
        return ProviderHTTPResponse(statusCode: 200, body: response)
    }
}

private extension AnyCodable {
    var arrayValue: [AnyCodable]? { (value as? [Any])?.map(AnyCodable.init) }
    var objectValue: [String: AnyCodable]? { (value as? [String: Any])?.mapValues(AnyCodable.init) }
    var stringValue: String? { value as? String }
}

// The v1.7.0 catalog values that control these requests.
private func copilotClaude(_ id: String = "claude-opus-5.5") -> Model {
    let opus = id == "claude-opus-5.5"
    return Model(
        id: id, name: opus ? "Claude Opus 5.5" : "Claude Sonnet 5.5",
        api: .anthropicMessages, provider: "github-copilot",
        baseUrl: "https://api.individual.githubcopilot.com", reasoning: true, input: [.text, .image],
        cost: opus ? ModelCost(input: 4, output: 20, cacheRead: 0.2, cacheWrite: 5)
            : ModelCost(input: 2, output: 10, cacheRead: 0.1, cacheWrite: 2.5),
        contextWindow: 1_000_000, maxTokens: 128_000,
        compat: OpenAICompat(supportsTemperature: false, supportsMidConvoSystemMessages: true,
            supportsMidConvoToolChanges: true, supportsStrictTools: true,
            forceAdaptiveThinking: true, supportsMidConvoEffort: true),
        thinkingLevelMap: opus ? [.off: nil, .minimal: nil, .low: "low", .medium: "medium",
            .high: "high", .xhigh: "xhigh", .max: "max"] : [.off: nil, .xhigh: "xhigh", .max: "max"],
        promptCache: ModelPromptCache(short: 300, long: 3_600)
    )
}

private func copilotResponses(_ id: String, compat: OpenAICompat) -> Model {
    Model(
        id: id, name: id, api: .openAIResponses, provider: "github-copilot",
        baseUrl: "https://api.individual.githubcopilot.com", reasoning: true, input: [.text, .image],
        cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
        contextWindow: 1_000_000, maxTokens: 128_000, compat: compat
    )
}

private func copilotUser(_ text: String) -> Message {
    .user(UserMessage(content: .text(text)))
}

private func copilotTool(_ name: String) -> AITool {
    AITool(name: name, description: name, parameters: ["type": AnyCodable("object")])
}

private func copilotPayload(_ request: URLRequest) throws -> [String: AnyCodable] {
    try JSONDecoder().decode([String: AnyCodable].self, from: #require(request.httpBody))
}

private func copilotAnthropicEffort(_ effort: String) -> AnyCodable {
    AnyCodable(["role": "system", "content": [String](), "output_config": ["effort": effort]])
}

private func copilotResponsesEffort(_ effort: String) -> AnyCodable {
    AnyCodable(["type": "configuration_update", "reasoning": ["effort": effort]])
}

@Test(.timeLimit(.minutes(1)))
func copilotClaudeKeepsEffortAndToolsInTheConversation() async throws {
    let model = copilotClaude()
    let client = CopilotCacheClient(api: model.api)
    let user = copilotUser("First request")
    let first = normalizeContext(Context(systemPrompt: "Initial instructions", messages: [user], tools: [copilotTool("alpha")]))
    let reply = await streamAnthropic(model: model, context: first,
        options: AnthropicOptions(apiKey: "copilot-token", httpClient: client, cacheRetention: .short,
            sessionId: "test-session", thinkingEnabled: true, effort: .high, maxRetries: 0)).result()
    #expect(reply.stopReason == .stop)
    #expect(reply.providerThinkingLevel == "high")

    let update = Message.system(SystemMessage(content: .text("Use the new tool"), toolsAdded: [copilotTool("beta")],
        toolsRemoved: [ToolReference(name: "alpha")], timestamp: 1))
    let second = normalizeContext(Context(systemPrompt: "Initial instructions",
        messages: [user, .assistant(reply), update], tools: [copilotTool("alpha")]))
    let changedReply = await streamAnthropic(model: model, context: second,
        options: AnthropicOptions(apiKey: "copilot-token", httpClient: client, cacheRetention: .short,
            sessionId: "test-session", thinkingEnabled: true, effort: .low, maxRetries: 0)).result()
    #expect(changedReply.stopReason == .stop)
    #expect(changedReply.providerThinkingLevel == "low")

    let requests = await client.requests
    try #require(requests.count == 2)
    let initial = try copilotPayload(requests[0])
    let changed = try copilotPayload(requests[1])
    let initialMessages = try #require(initial["messages"]?.arrayValue)
    let messages = try #require(changed["messages"]?.arrayValue)
    try #require(messages.count == 5)
    #expect(initialMessages.last == copilotAnthropicEffort("high"))
    #expect(messages[1] == copilotAnthropicEffort("high"))
    #expect(messages[2].objectValue?["role"] == AnyCodable("assistant"))
    #expect(messages[4] == copilotAnthropicEffort("low"))
    #expect(changed["output_config"] == AnyCodable(["effort": "low"]))
    #expect(changed["output_config"] == initial["output_config"])
    #expect(changed["system"] == initial["system"])
    #expect(changed["tools"] == initial["tools"])
    #expect(changed["tools"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue }
        == ["alpha", "__pi_deferred_placeholder__"])
    #expect(changed["thread"] == nil)

    let updateItem = try #require(messages[3].objectValue)
    #expect(updateItem["role"] == AnyCodable("system"))
    let blocks = try #require(updateItem["content"]?.arrayValue)
    try #require(blocks.count == 3)
    #expect(blocks.compactMap { $0.objectValue?["type"]?.stringValue } == ["text", "tool_removal", "tool_addition"])
    #expect(blocks[1].objectValue?["tool"] == AnyCodable(["type": "tool_reference", "name": "alpha"]))
    let addition = try #require(blocks[2].objectValue)
    #expect(addition["tool"]?.objectValue?["type"] == AnyCodable("tool_definition"))
    #expect(addition["tool"]?.objectValue?["definition"]?.objectValue?["name"] == AnyCodable("beta"))
    #expect(addition["cache_control"] == AnyCodable(["type": "ephemeral"]))

    let betas = Set(requests[1].value(forHTTPHeaderField: "anthropic-beta")?.split(separator: ",").map(String.init) ?? [])
    #expect(betas == ["mid-conversation-output-config-2026-07-01", "thinking-binding-controls-2026-08-01",
        "inline-tools-2026-09-15"])
    #expect(requests[1].value(forHTTPHeaderField: "Authorization") == "Bearer copilot-token")
    #expect(requests[1].value(forHTTPHeaderField: "x-api-key") == nil)
}

@Test(.timeLimit(.minutes(1)), arguments: [CacheRetention.short, .long, .none])
func copilotClaudeReplayUsesOneTokenAndTheRequestedCacheTier(_ retention: CacheRetention) async throws {
    let model = copilotClaude()
    let client = CopilotCacheClient(api: model.api)
    let context = normalizeContext(Context(systemPrompt: "Keep these instructions",
        messages: [copilotUser("Repeat the request")], tools: [copilotTool("alpha")]))
    let original = SimpleStreamOptions(maxTokens: 1_000, apiKey: "copilot-token", httpClient: client,
        reasoning: .low, cacheRetention: retention, sessionId: "test-session")
    let replay = CacheWarmingPolicy.getCacheWarmingRequestOptions(original, signal: CancellationToken())
    let result = await streamAnthropic(model: model, context: context,
        options: mapAnthropicSimpleOptions(model: model, context: context, options: replay, apiKey: "copilot-token")).result()
    #expect(result.stopReason == .stop)
    #expect(result.usage.output == 1)

    let request = try #require(await client.requests.first)
    let payload = try copilotPayload(request)
    #expect(payload["max_tokens"] == AnyCodable(1))
    #expect(payload["thinking"]?.objectValue?["type"] == AnyCodable("adaptive"))
    #expect(payload["messages"]?.arrayValue?.last == copilotAnthropicEffort("low"))
    #expect(payload["thread"] == nil)
    let controls: [String: String]? = switch retention {
    case .short: ["type": "ephemeral"]
    case .long: ["type": "ephemeral", "ttl": "1h"]
    case .none: nil
    }
    let expected = controls.map(AnyCodable.init)
    #expect(payload["system"]?.arrayValue?.first?.objectValue?["cache_control"] == expected)
    #expect(payload["tools"]?.arrayValue?.first?.objectValue?["cache_control"] == expected)
    #expect(payload["messages"]?.arrayValue?.first?.objectValue?["content"]?.arrayValue?.last?
        .objectValue?["cache_control"] == expected)
}

@Test(.timeLimit(.minutes(1)))
func copilotSonnet55UsesAdaptiveThinkingWhenNoEffortIsRequested() async throws {
    let model = copilotClaude("claude-sonnet-5.5")
    #expect(!getSupportedThinkingLevels(model).contains(.off))
    let client = CopilotCacheClient(api: model.api)
    let context = normalizeContext(Context(messages: [copilotUser("Test")]))
    _ = await streamAnthropic(model: model, context: context,
        options: mapAnthropicSimpleOptions(model: model, context: context,
            options: SimpleStreamOptions(httpClient: client, maxRetries: 0), apiKey: "copilot-token")).result()
    let request = try #require(await client.requests.first)
    let payload = try copilotPayload(request)
    #expect(payload["thinking"]?.objectValue?["type"] == AnyCodable("adaptive"))
    #expect(payload["messages"]?.arrayValue?.last == copilotAnthropicEffort("high"))
}

@Test(.timeLimit(.minutes(1)), arguments: [
    "gpt-6-astra", "gpt-6-luna", "gpt-6-sol", "gpt-6.1-sol", "gpt-6.1-terra",
    "gpt-6.2-astra", "gpt-6.2-sol", "gpt-5.6-sol",
])
func copilotResponsesKeepsGPT6EffortInTheConversation(_ id: String) async throws {
    let updates = id != "gpt-5.6-sol"
    let model = copilotResponses(id, compat: OpenAICompat(supportsOpenAIGrammarTools: true,
        supportsMidConvoSystemMessages: true, supportsStrictMode: true, supportsAdditionalTools: true,
        supportsMidConvoEffort: updates ? true : nil))
    let client = CopilotCacheClient(api: model.api)
    let user = copilotUser("First request")
    let first = await streamOpenAIResponses(model: model, context: normalizeContext(Context(messages: [user])),
        options: OpenAIResponsesOptions(apiKey: "copilot-token", httpClient: client, cacheRetention: .short,
            reasoningEffort: .high, sessionId: "test-session", maxRetries: 0)).result()
    let second = await streamOpenAIResponses(model: model, context: normalizeContext(Context(
        messages: [user, .assistant(first), copilotUser("Second request")])),
        options: OpenAIResponsesOptions(apiKey: "copilot-token", httpClient: client, cacheRetention: .short,
            reasoningEffort: .low, sessionId: "test-session", maxRetries: 0)).result()
    #expect(first.stopReason == .stop)
    #expect(second.stopReason == .stop)
    #expect(first.providerThinkingLevel == (updates ? "high" : nil))
    #expect(second.providerThinkingLevel == (updates ? "low" : nil))

    let requests = await client.requests
    try #require(requests.count == 2)
    let initial = try copilotPayload(requests[0])
    let changed = try copilotPayload(requests[1])
    let initialInput = try #require(initial["input"]?.arrayValue)
    let input = try #require(changed["input"]?.arrayValue)
    #expect(Array(input.prefix(initialInput.count)) == initialInput)
    #expect(initial["reasoning"]?.objectValue?["effort"] == AnyCodable(updates ? "medium" : "high"))
    #expect(changed["reasoning"]?.objectValue?["effort"] == AnyCodable(updates ? "medium" : "low"))
    #expect(input.filter { $0.objectValue?["type"] == AnyCodable("configuration_update") }
        == (updates ? [copilotResponsesEffort("high"), copilotResponsesEffort("low")] : []))
    #expect(changed["prompt_cache_key"] == AnyCodable("test-session"))
    #expect(changed["prompt_cache_options"] == nil)
    #expect(requests[1].value(forHTTPHeaderField: "X-Initiator") == "user")
}

@Test(.timeLimit(.minutes(1)), arguments: [
    "gpt-5.3-codex", "mai-code-1.1-flash", "mai-code-2", "mai-code-2-flash", "grok-4.7",
])
func copilotResponsesSendsSupportedSystemUpdatesInPlace(_ id: String) async throws {
    let inPlace = id != "grok-4.7"
    let model = copilotResponses(id, compat: OpenAICompat(supportsMidConvoSystemMessages: inPlace ? true : nil,
        supportsStrictMode: true))
    let client = CopilotCacheClient(api: model.api)
    let context = normalizeContext(Context(systemPrompt: "Initial instructions", messages: [
        copilotUser("First request"), .system(SystemMessage(content: .text("New instructions"), timestamp: 1)),
    ]))
    let result = await streamOpenAIResponses(model: model, context: context,
        options: OpenAIResponsesOptions(apiKey: "copilot-token", httpClient: client, maxRetries: 0)).result()
    #expect(result.stopReason == .stop)
    let request = try #require(await client.requests.first)
    let payload = try copilotPayload(request)
    let input = try #require(payload["input"]?.arrayValue)
    #expect(input.compactMap { $0.objectValue?["role"]?.stringValue } == (inPlace
        ? ["developer", "user", "developer"] : ["developer", "user"]))
    #expect(input.first?.objectValue?["content"] == AnyCodable(inPlace
        ? "Initial instructions" : "Initial instructions\n\nNew instructions"))
    if inPlace {
        #expect(input.last?.objectValue?["content"] == AnyCodable("New instructions"))
        #expect(request.value(forHTTPHeaderField: "X-Initiator") == "agent")
    }
    #expect(payload["instructions"] == nil)
    #expect(request.url?.path == "/responses")
    #expect(request.value(forHTTPHeaderField: "Openai-Intent") == "conversation-edits")
}
