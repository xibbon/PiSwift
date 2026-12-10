import Foundation
import Testing
@testable import PiSwiftAI

private actor ScriptedHTTPClient: ProviderHTTPClient {
    private var responses: [ProviderHTTPResponse]
    private var requests: [URLRequest] = []

    init(_ responses: [ProviderHTTPResponse]) {
        self.responses = responses
    }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        requests.append(request)
        if responses.isEmpty {
            return ProviderHTTPResponse(statusCode: 500, body: Data(#"{"error":{"message":"no scripted response"}}"#.utf8))
        }
        return responses.removeFirst()
    }

    func capturedBodies() -> [Data] {
        requests.compactMap(\.httpBody)
    }
}

private func decodePayloads(_ bodies: [Data]) throws -> [[String: Any]] {
    try bodies.map { body in
        try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    }
}

private func anthropic402Response(requested: Int = 128_000, affordable: Int = 2_188) -> ProviderHTTPResponse {
    let body = """
    {"type":"error","error":{"type":"billing_error","message":"This request requires more credits, or fewer max_tokens. You requested up to \(requested) tokens, but can only afford \(affordable).","error_type":"payment_required"}}
    """
    return ProviderHTTPResponse(statusCode: 402, headers: ["content-type": "application/json"], body: Data(body.utf8))
}

private func openAI402Response(requested: Int = 128_000, affordable: Int = 2_188) -> ProviderHTTPResponse {
    let body = """
    {"error":{"message":"This request requires more credits, or fewer max_tokens. You requested up to \(requested) tokens, but can only afford \(affordable). To increase, visit https://openrouter.ai/settings/credits","code":402}}
    """
    return ProviderHTTPResponse(statusCode: 402, headers: ["content-type": "application/json"], body: Data(body.utf8))
}

private func anthropicSuccessSSE(text: String = "OK") throws -> ProviderHTTPResponse {
    let events: [[String: Any]] = [
        ["type": "message_start", "message": [
            "type": "message", "role": "assistant", "content": [], "id": "msg-or-1", "model": "anthropic/claude-sonnet-5.5",
            "usage": ["input_tokens": 20, "output_tokens": 0],
        ]],
        ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
        ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": text]],
        ["type": "content_block_stop", "index": 0],
        ["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": ["output_tokens": 3]],
        ["type": "message_stop"],
    ]
    var body = Data()
    for event in events {
        body.append(Data("event: \(event["type"] as? String ?? "error")\ndata: ".utf8))
        body.append(try JSONSerialization.data(withJSONObject: event))
        body.append(Data("\n\n".utf8))
    }
    return ProviderHTTPResponse(statusCode: 200, headers: ["content-type": "text/event-stream"], body: body)
}

private func completionsSuccessSSE(text: String = "OK") throws -> ProviderHTTPResponse {
    let frames: [[String: Any]] = [
        ["id": "chatcmpl-or-1", "object": "chat.completion.chunk", "created": 0, "model": "anthropic/claude-sonnet-5.5",
         "choices": [["index": 0, "delta": ["content": text], "finish_reason": NSNull()]]],
        ["id": "chatcmpl-or-1", "object": "chat.completion.chunk", "created": 0, "model": "anthropic/claude-sonnet-5.5",
         "choices": [["index": 0, "delta": [:], "finish_reason": "stop"]]],
    ]
    var body = Data()
    for frame in frames {
        body.append(Data("data: ".utf8))
        body.append(try JSONSerialization.data(withJSONObject: frame))
        body.append(Data("\n\n".utf8))
    }
    body.append(Data("data: [DONE]\n\n".utf8))
    return ProviderHTTPResponse(statusCode: 200, headers: ["content-type": "text/event-stream"], body: body)
}

private func responsesSuccessSSE(text: String = "OK") throws -> ProviderHTTPResponse {
    let events: [[String: Any]] = [
        ["type": "response.output_item.added", "output_index": 0, "item": [
            "type": "message", "id": "msg_1", "role": "assistant", "status": "in_progress", "content": [],
        ]],
        ["type": "response.output_text.delta", "output_index": 0, "content_index": 0, "delta": text],
        ["type": "response.output_item.done", "output_index": 0, "item": [
            "type": "message", "id": "msg_1", "role": "assistant", "status": "completed",
            "content": [["type": "output_text", "text": text]],
        ]],
        ["type": "response.completed", "response": [
            "id": "resp_or_1", "status": "completed",
            "usage": ["input_tokens": 10, "output_tokens": 2, "total_tokens": 12],
        ]],
    ]
    var body = Data()
    for event in events {
        body.append(Data("event: \(event["type"] as? String ?? "message")\ndata: ".utf8))
        body.append(try JSONSerialization.data(withJSONObject: event))
        body.append(Data("\n\n".utf8))
    }
    return ProviderHTTPResponse(statusCode: 200, headers: ["content-type": "text/event-stream"], body: body)
}

private func makeOpenRouterAnthropicModel(
    provider: String = "openrouter",
    baseUrl: String = "https://openrouter.ai/api",
    maxTokens: Int = 128_000,
    adaptive: Bool = true
) -> Model {
    Model(
        id: "anthropic/claude-sonnet-5.5",
        name: "Anthropic: Claude Sonnet 5.5",
        api: .anthropicMessages,
        provider: provider,
        baseUrl: baseUrl,
        reasoning: true,
        input: [.text],
        cost: ModelCost(input: 2, output: 10, cacheRead: 0.1, cacheWrite: 2.5),
        contextWindow: 1_000_000,
        maxTokens: maxTokens,
        compat: adaptive ? OpenAICompat(supportsTemperature: false, forceAdaptiveThinking: true) : nil
    )
}

@Test func openRouterCreditLimitParserMatchesAnthropicAndOpenAIFormats() {
    let model = makeOpenRouterAnthropicModel()
    let anthropicError = StreamError.providerRequest(
        statusCode: 402,
        headers: nil,
        message: #"{"type":"error","error":{"type":"billing_error","message":"This request requires more credits, or fewer max_tokens. You requested up to 128000 tokens, but can only afford 2188.","error_type":"payment_required"}}"#
    )
    let parsedAnthropic = parseOpenRouterCreditLimitError(anthropicError, model: model, currentMaxTokens: 128_000)
    #expect(parsedAnthropic?.requestedMaxTokens == 128_000)
    #expect(parsedAnthropic?.affordableMaxTokens == 2_188)

    let openAIError = StreamError.providerRequest(
        statusCode: 402,
        headers: nil,
        message: #"{"error":{"message":"This request requires more credits, or fewer max_tokens. You requested up to 128,000 tokens, but can only afford 2,188.","code":402}}"#
    )
    let parsedOpenAI = parseOpenRouterCreditLimitError(openAIError, model: model, currentMaxTokens: 128_000)
    #expect(parsedOpenAI?.requestedMaxTokens == 128_000)
    #expect(parsedOpenAI?.affordableMaxTokens == 2_188)

    let nonOpenRouter = makeOpenRouterAnthropicModel(provider: "anthropic", baseUrl: "https://api.anthropic.com")
    #expect(parseOpenRouterCreditLimitError(anthropicError, model: nonOpenRouter, currentMaxTokens: 128_000) == nil)

    let non402 = StreamError.providerRequest(statusCode: 400, headers: nil, message: #"{"error":{"message":"You requested up to 128000 tokens, but can only afford 2188."}}"#)
    #expect(parseOpenRouterCreditLimitError(non402, model: model, currentMaxTokens: 128_000) == nil)

    #expect(parseOpenRouterCreditLimitError(anthropicError, model: model, currentMaxTokens: 2_000) == nil)
}

@Test func openRouterAnthropic402RetriesOnceWithAffordableMaxTokens() async throws {
    let client = ScriptedHTTPClient([
        anthropic402Response(requested: 128_000, affordable: 2_188),
        try anthropicSuccessSSE(text: "Recovered"),
    ])
    let model = makeOpenRouterAnthropicModel(adaptive: true)
    let context = Context(messages: [.user(UserMessage(content: .text("Hi")))])
    let message = await (try streamSimple(
        model: model,
        context: context,
        options: SimpleStreamOptions(apiKey: "or-key", httpClient: client, reasoning: .medium, maxRetries: 0)
    )).result()

    #expect(message.stopReason == .stop)
    let payloads = try decodePayloads(await client.capturedBodies())
    #expect(payloads.count == 2)
    #expect(payloads[0]["max_tokens"] as? Int == 128_000)
    #expect(payloads[1]["max_tokens"] as? Int == 2_188)
    let diagnostic = try #require(message.diagnostics?.first { $0.type == "openrouter_credit_limit_fallback" })
    #expect(diagnostic.details["requestedMaxTokens"] == AnyCodable(128_000))
    #expect(diagnostic.details["appliedMaxTokens"] == AnyCodable(2_188))
}

@Test func openRouterAnthropic402ClampsAndDisablesExplicitThinkingBudget() async throws {
    let clampedClient = ScriptedHTTPClient([
        anthropic402Response(requested: 64_000, affordable: 3_000),
        try anthropicSuccessSSE(text: "Clamped thinking"),
    ])
    let model = makeOpenRouterAnthropicModel(maxTokens: 64_000, adaptive: false)
    let context = Context(messages: [.user(UserMessage(content: .text("Hi")))])
    let clampedMessage = await streamAnthropic(
        model: model,
        context: normalizeContext(context),
        options: AnthropicOptions(
            maxTokens: 64_000,
            apiKey: "or-key",
            httpClient: clampedClient,
            thinkingEnabled: true,
            thinkingBudgetTokens: 8_192,
            maxRetries: 0
        )
    ).result()

    #expect(clampedMessage.stopReason == .stop)
    let clampedPayloads = try decodePayloads(await clampedClient.capturedBodies())
    #expect(clampedPayloads.count == 2)
    #expect(clampedPayloads[1]["max_tokens"] as? Int == 3_000)
    let clampedThinking = try #require(clampedPayloads[1]["thinking"] as? [String: Any])
    #expect(clampedThinking["budget_tokens"] as? Int == 1_976)

    let droppedClient = ScriptedHTTPClient([
        anthropic402Response(requested: 64_000, affordable: 1_500),
        try anthropicSuccessSSE(text: "No thinking"),
    ])
    let droppedMessage = await streamAnthropic(
        model: model,
        context: normalizeContext(context),
        options: AnthropicOptions(
            maxTokens: 64_000,
            apiKey: "or-key",
            httpClient: droppedClient,
            thinkingEnabled: true,
            thinkingBudgetTokens: 8_192,
            maxRetries: 0
        )
    ).result()

    #expect(droppedMessage.stopReason == .stop)
    let droppedPayloads = try decodePayloads(await droppedClient.capturedBodies())
    #expect(droppedPayloads.count == 2)
    #expect(droppedPayloads[1]["max_tokens"] as? Int == 1_500)
    let droppedThinking = try #require(droppedPayloads[1]["thinking"] as? [String: Any])
    #expect(droppedThinking["type"] as? String == "disabled")
    #expect(droppedThinking["budget_tokens"] == nil)
}

@Test func openRouterAnthropic402DoesNotLoopOnRepeated402() async throws {
    let client = ScriptedHTTPClient([
        anthropic402Response(requested: 128_000, affordable: 2_188),
        anthropic402Response(requested: 2_188, affordable: 500),
    ])
    let model = makeOpenRouterAnthropicModel()
    let context = Context(messages: [.user(UserMessage(content: .text("Hi")))])
    let message = await (try streamSimple(
        model: model,
        context: context,
        options: SimpleStreamOptions(apiKey: "or-key", httpClient: client, maxRetries: 0)
    )).result()

    #expect(message.stopReason == .error)
    let payloads = try decodePayloads(await client.capturedBodies())
    #expect(payloads.count == 2)
}

@Test func openRouterCompletionsCustomProvider402RetriesWithAffordableTokens() async throws {
    let client = ScriptedHTTPClient([
        openAI402Response(requested: 16_384, affordable: 2_188),
        try completionsSuccessSSE(text: "Done"),
    ])
    let customOpenRouterModel = Model(
        id: "anthropic/claude-sonnet-5.5",
        name: "Test 2",
        api: .openAICompletions,
        provider: "test-2",
        baseUrl: "https://openrouter.ai/api/v1",
        reasoning: false,
        input: [.text],
        cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
        contextWindow: 128_000,
        maxTokens: 16_384,
        compat: OpenAICompat(thinkingFormat: .openrouter)
    )
    let context = Context(messages: [.user(UserMessage(content: .text("Hi")))])
    let message = await (try streamSimple(
        model: customOpenRouterModel,
        context: context,
        options: SimpleStreamOptions(apiKey: "or-key", httpClient: client, maxRetries: 0)
    )).result()

    #expect(message.stopReason == .stop)
    let payloads = try decodePayloads(await client.capturedBodies())
    #expect(payloads.count == 2)
    #expect(payloads[0]["max_completion_tokens"] as? Int == 16_384)
    #expect(payloads[1]["max_completion_tokens"] as? Int == 2_188)
    #expect(message.diagnostics?.contains { $0.type == "openrouter_credit_limit_fallback" } == true)
}

@Test func openRouterResponses402RetriesAndEnforcesMinimum16Tokens() async throws {
    let client = ScriptedHTTPClient([
        openAI402Response(requested: 32_768, affordable: 2_188),
        try responsesSuccessSSE(text: "Responses OK"),
    ])
    let model = Model(
        id: "openai/gpt-5",
        name: "OpenRouter GPT-5",
        api: .openAIResponses,
        provider: "openrouter",
        baseUrl: "https://openrouter.ai/api/v1",
        reasoning: false,
        input: [.text],
        cost: ModelCost(input: 1, output: 2, cacheRead: 0, cacheWrite: 0),
        contextWindow: 128_000,
        maxTokens: 32_768
    )
    let context = Context(messages: [.user(UserMessage(content: .text("Hi")))])
    let message = await (try streamSimple(
        model: model,
        context: context,
        options: SimpleStreamOptions(apiKey: "or-key", httpClient: client, maxRetries: 0)
    )).result()

    #expect(message.stopReason == .stop)
    let payloads = try decodePayloads(await client.capturedBodies())
    #expect(payloads.count == 2)
    #expect(payloads[0]["max_output_tokens"] as? Int == 32_768)
    #expect(payloads[1]["max_output_tokens"] as? Int == 2_188)

    let tinyClient = ScriptedHTTPClient([
        openAI402Response(requested: 32_768, affordable: 8),
    ])
    let failed = await (try streamSimple(
        model: model,
        context: context,
        options: SimpleStreamOptions(apiKey: "or-key", httpClient: tinyClient, maxRetries: 0)
    )).result()
    #expect(failed.stopReason == .error)
    #expect(await tinyClient.capturedBodies().count == 1)
}
