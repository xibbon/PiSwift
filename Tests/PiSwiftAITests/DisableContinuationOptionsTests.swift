import Testing
@testable import PiSwiftAI

// Keep the original budget-based thinking and context limits for the mock session.
let sonnet45TestModel = Model(
    id: "claude-sonnet-4-5", name: "Claude Sonnet 4.5", api: .anthropicMessages,
    provider: "anthropic", baseUrl: "https://api.anthropic.com", reasoning: true, input: [.text, .image],
    cost: ModelCost(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75),
    contextWindow: 200_000, maxTokens: 64_000, compat: OpenAICompat(supportsStrictTools: true),
    inputLimits: ModelInputLimits(maxRequestBytes: 33_554_432, images: ModelImageInputLimits(
        resize: ModelImageResizeOptions(maxWidth: 2000, maxHeight: 2000, maxBytes: 4_718_592, jpegQuality: 80),
        maxPerRequest: 100)),
    promptCache: ModelPromptCache(short: 300, long: 3600)
)

@Test(arguments: [nil, false, true] as [Bool?])
func anthropicSimpleOptionsPreserveContinuationControl(_ disabled: Bool?) {
    let model = sonnet45TestModel
    let context = normalizeContext(Context(messages: [.user(UserMessage(content: .text("hello")))]))
    for reasoning: ReasoningEffort? in [nil, .high] {
        let mapped = mapAnthropicSimpleOptions(model: model, context: context,
            options: SimpleStreamOptions(reasoning: reasoning, disableContinuation: disabled), apiKey: "test")
        #expect(mapped.disableContinuation == disabled)
    }
}

@Test func bedrockSimpleOptionsPreserveSession() {
    let model = Model(id: "anthropic.claude-test", name: "Claude", api: .bedrockConverseStream,
        provider: KnownProvider.amazonBedrock.rawValue, baseUrl: "", reasoning: true, input: [.text],
        cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0), contextWindow: 200_000, maxTokens: 8192)
    for reasoning: ReasoningEffort? in [nil, .high] {
        let mapped = mapBedrockSimpleOptions(model: model,
            options: SimpleStreamOptions(reasoning: reasoning, sessionId: "session"))
        #expect(mapped.sessionId == "session")
    }
}
