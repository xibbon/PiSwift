import Foundation
import Testing
import PiSwiftAI
@testable import PiSwiftAgent

@Test func agentMaxTokensCapsLargeModelAndNeverInflatesSmallModel() async throws {
    let seenMaxTokens = LockedState<[Int?]>([])
    let streamFn: StreamFn = { model, _, options in
        seenMaxTokens.withLock { $0.append(options.maxTokens) }
        let stream = AssistantMessageEventStream()
        let reply = AssistantMessage(
            content: [.text(TextContent(text: "ok"))],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: Usage(input: 1, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: 2),
            stopReason: .stop
        )
        stream.push(.start(partial: reply))
        stream.push(.done(reason: .stop, message: reply))
        stream.end(reply)
        return stream
    }

    let largeModel = Model(
        id: "anthropic/claude-sonnet-5.5",
        name: "Sonnet",
        api: .anthropicMessages,
        provider: "openrouter",
        baseUrl: "https://openrouter.ai/api",
        reasoning: false,
        input: [.text],
        cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
        contextWindow: 1_000_000,
        maxTokens: 128_000
    )
    let smallModel = Model(
        id: "small",
        name: "Small",
        api: .openAICompletions,
        provider: "custom",
        baseUrl: "https://example.invalid/v1",
        reasoning: false,
        input: [.text],
        cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
        contextWindow: 16_384,
        maxTokens: 4_096
    )

    let agent = Agent(AgentOptions(
        initialState: AgentState(model: largeModel),
        streamFn: streamFn,
        maxTokens: 8_192
    ))
    try await agent.prompt("First")
    agent.model = smallModel
    try await agent.prompt("Second")
    agent.maxTokens = nil
    agent.model = largeModel
    try await agent.prompt("Third")

    #expect(seenMaxTokens.withLock { $0 } == [8_192, 4_096, nil])
}
