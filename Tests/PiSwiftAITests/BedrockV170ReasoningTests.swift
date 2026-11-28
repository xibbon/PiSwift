import Foundation
import Testing
@testable import PiSwiftAI

private let effortLevels: [ModelThinkingLevel] = [.low, .medium, .high, .xhigh, .max]

private func bedrockModel(
    _ id: String, replay: Bool? = nil, levels: ThinkingLevelMap? = nil, reasoning: Bool = true
) -> Model {
    Model(id: id, name: id, api: .bedrockConverseStream, provider: "amazon-bedrock",
        baseUrl: "https://bedrock-v170.invalid", reasoning: reasoning, input: [.text],
        cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0), contextWindow: 200_000,
        maxTokens: 4096, compat: replay.map { OpenAICompat(supportsReasoningReplay: $0) },
        thinkingLevelMap: levels)
}

private func bedrockPayload(
    _ model: Model, reasoning: ThinkingLevel? = nil, messages: [Message] = [.user(UserMessage(content: .text("Hello")))]
) throws -> [String: AnyCodable] {
    let (_, data) = try buildBedrockRequest(model: model, context: Context(messages: messages),
        options: BedrockOptions(env: [:], reasoning: reasoning, cacheRetention: CacheRetention.none), region: "us-east-1")
    return try JSONDecoder().decode([String: AnyCodable].self, from: data)
}

private func makeAssistant(_ model: Model, _ content: [ContentBlock], stopReason: StopReason = .stop) -> Message {
    .assistant(AssistantMessage(content: content, api: model.api, provider: model.provider, model: model.id,
        usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0), stopReason: stopReason))
}

private func toolTurn(_ model: Model, thinking: [ThinkingContent]) -> [Message] {
    let call = ToolCall(id: "tool-1", name: "read", arguments: ["path": AnyCodable("a.txt")])
    return [
        .user(UserMessage(content: .text("Read the file"))),
        makeAssistant(model, thinking.map(ContentBlock.thinking) + [.toolCall(call)], stopReason: .toolUse),
        .toolResult(ToolResultMessage(toolCallId: call.id, toolName: call.name,
            content: [.text(TextContent(text: "hello"))], isError: false)),
    ]
}

@Suite("Bedrock v1.7.0 reasoning replay")
struct BedrockV170ReasoningReplayTests {
    @Test(arguments: [nil, true] as [Bool?])
    func replaysEarlierNonClaudeReasoningByDefault(_ replay: Bool?) throws {
        let model = bedrockModel("amazon.nova-2-lite-v1:0", replay: replay)
        let payload = try bedrockPayload(model, messages: toolTurn(model, thinking: [
            ThinkingContent(thinking: "I should read it."),
        ]))
        let messages = try #require(payload["messages"]?.value as? [[String: Any]])
        let assistant = try #require(messages.dropFirst().first)
        let content = try #require(assistant["content"] as? [[String: Any]])
        let expected: [[String: Any]] = [
            ["reasoningContent": ["reasoningText": ["text": "I should read it."]]],
            ["toolUse": ["toolUseId": "tool-1", "name": "read", "input": ["path": "a.txt"]]],
        ]
        #expect(AnyCodable(content) == AnyCodable(expected))
    }

    @Test(arguments: ["global.moonshotai.kimi-k3", "us.moonshotai.kimi-k3.1"])
    func dropsAllEarlierKimiReasoningAcrossTurns(_ id: String) throws {
        let model = bedrockModel(id, replay: false)
        let thinking = [
            ThinkingContent(thinking: "I should read it."),
            ThinkingContent(thinking: "Signed reasoning", thinkingSignature: "opaque-signature"),
            ThinkingContent(thinking: "[Reasoning redacted]", thinkingSignature: "AQID", redacted: true),
        ]
        let history = toolTurn(model, thinking: thinking) + [
            makeAssistant(model, [.thinking(thinking[1]), .text(TextContent(text: "I read the file."))]),
            .user(UserMessage(content: .text("Continue"))),
            makeAssistant(model, [.thinking(thinking[2])]),
            .user(UserMessage(content: .text("What did it say?"))),
        ]
        let payload = try bedrockPayload(model, messages: history)
        let expected: [[String: Any]] = [
            ["role": "user", "content": [["text": "Read the file"]]],
            ["role": "assistant", "content": [
                ["toolUse": ["toolUseId": "tool-1", "name": "read", "input": ["path": "a.txt"]]],
            ]],
            ["role": "user", "content": [
                ["toolResult": ["toolUseId": "tool-1", "content": [["text": "hello"]], "status": "success"]],
            ]],
            ["role": "assistant", "content": [["text": "I read the file."]]],
            ["role": "user", "content": [["text": "Continue"]]],
            ["role": "user", "content": [["text": "What did it say?"]]],
        ]
        #expect(payload["messages"] == AnyCodable(expected))
    }

    @Test(arguments: [true, false])
    func replaysReasoningSignaturesOnlyForClaude(_ claude: Bool) throws {
        let model = bedrockModel(claude ? "us.anthropic.claude-sonnet-4-6" : "amazon.nova-2-lite-v1:0")
        let payload = try bedrockPayload(model, messages: [makeAssistant(model, [
            .thinking(ThinkingContent(thinking: "Signed reasoning", thinkingSignature: "sig")),
            .thinking(ThinkingContent(thinking: "Unsigned reasoning")),
        ])])
        let expected: [[String: Any]] = claude ? [
            ["reasoningContent": ["reasoningText": ["text": "Signed reasoning", "signature": "sig"]]],
            ["text": "Unsigned reasoning"],
        ] : [
            ["reasoningContent": ["reasoningText": ["text": "Signed reasoning"]]],
            ["reasoningContent": ["reasoningText": ["text": "Unsigned reasoning"]]],
        ]
        #expect(payload["messages"] == AnyCodable([["role": "assistant", "content": expected]]))
    }
}

private func bedrockEffortModel(_ id: String, reasoning: Bool = true) -> Model {
    let isKimi = id.contains("kimi-k3.1")
    var map: ThinkingLevelMap = [.off: isKimi ? "none" : nil, .minimal: nil]
    for level in effortLevels { map[level] = level.rawValue }
    return bedrockModel(id, replay: isKimi ? false : nil, levels: map, reasoning: reasoning)
}

@Suite("Bedrock v1.7.0 flat reasoning effort")
struct BedrockV170FlatReasoningTests {
    private static let ids = [
        "global.moonshotai.kimi-k3.1", "in.moonshotai.kimi-k3.1", "us.moonshotai.kimi-k3.1",
        "global.zai.glm-5.3", "us.zai.glm-5.3",
    ]

    @Test(arguments: ids)
    func offersTheModelEffortLevels(_ id: String) {
        let expected: [ModelThinkingLevel] = id.contains("kimi-k3.1") ? [.off] + effortLevels : effortLevels
        #expect(getSupportedThinkingLevels(bedrockEffortModel(id)) == expected)
    }

    @Test(arguments: ids, [.off, .minimal] + effortLevels)
    func sendsOnlyTheMappedFlatEffort(_ id: String, _ level: ModelThinkingLevel) throws {
        let expected: String?
        switch level {
        case .off: expected = id.contains("kimi-k3.1") ? "none" : nil
        case .minimal: expected = nil
        default: expected = level.rawValue
        }
        let payload = try bedrockPayload(bedrockEffortModel(id), reasoning: level.thinkingLevel)
        #expect(payload["additionalModelRequestFields"] == expected.map { AnyCodable(["reasoning_effort": $0]) })
    }

    @Test(arguments: ["global.moonshotai.kimi-k3", "global.moonshotai.kimi-k3.1", "amazon.nova-2-lite-v1:0", "us.xai.grok-4.7"])
    func omitsEffortWhenTheModelListsNoValues(_ id: String) throws {
        let model = bedrockModel(id)
        #expect(try bedrockPayload(model, reasoning: .medium)["additionalModelRequestFields"] == nil)
        #expect(try bedrockPayload(model)["additionalModelRequestFields"] == nil)
    }

    @Test func omitsEffortWhenTheModelDoesNotSupportReasoning() throws {
        let model = bedrockEffortModel("global.moonshotai.kimi-k3.1", reasoning: false)
        #expect(try bedrockPayload(model, reasoning: .medium)["additionalModelRequestFields"] == nil)
        #expect(try bedrockPayload(model)["additionalModelRequestFields"] == nil)
    }
}

extension ApiRegistryTests {
    @Test(.timeLimit(.minutes(1)), arguments: [ThinkingLevel.minimal, .high])
    func simpleBedrockStreamKeepsTheRequestedLevel(_ level: ThinkingLevel) async throws {
        resetApiProviders()
        defer { resetApiProviders() }
        let model = bedrockEffortModel("global.moonshotai.kimi-k3.1")
        let signal = CancellationToken()
        let captured = LockedState<String?>(nil)
        let options = SimpleStreamOptions(env: ["AWS_BEARER_TOKEN_BEDROCK": "fixture-token"], signal: signal,
            reasoning: level, onPayload: { payload in
                captured.withLock { $0 = payload.json }
                signal.cancel()
                return nil
            })
        let context = Context(messages: [.user(UserMessage(content: .text("Hello")))])
        let result = try await streamSimple(model: model, context: context, options: options).result()
        #expect(result.stopReason == .aborted)
        let json = try #require(captured.withLock { $0 })
        let body = try JSONDecoder().decode([String: AnyCodable].self, from: Data(json.utf8))
        let expected = level == .high ? AnyCodable(["reasoning_effort": "high"]) : nil
        #expect(body["additionalModelRequestFields"] == expected)
    }
}
