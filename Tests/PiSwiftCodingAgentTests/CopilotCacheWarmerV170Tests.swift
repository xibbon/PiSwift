import Testing
import PiSwiftAI
import PiSwiftCodingAgent

private struct CopilotWarmTimer: Sendable {
    let delay: Int64
    let wake: AsyncStream<Void>.Continuation
}

@Test(.timeLimit(.minutes(1)), arguments: [CacheRetention.short, .long])
func copilotClaudeCacheWarmerUsesTheCatalogLifetime(_ retention: CacheRetention) async throws {
    let model = Model(
        id: "claude-opus-5.5", name: "Claude Opus 5.5", api: .anthropicMessages,
        provider: "github-copilot", baseUrl: "https://api.individual.githubcopilot.com",
        reasoning: true, input: [.text, .image],
        cost: ModelCost(input: 4, output: 20, cacheRead: 0.2, cacheWrite: 5),
        contextWindow: 1_000_000, maxTokens: 128_000,
        compat: OpenAICompat(supportsMidConvoSystemMessages: true, supportsMidConvoToolChanges: true,
            supportsStrictTools: true, forceAdaptiveThinking: true, supportsMidConvoEffort: true),
        promptCache: ModelPromptCache(short: 300, long: 3_600)
    )
    let usage = Usage(input: 0, output: 1, cacheRead: 200_000, cacheWrite: 0, totalTokens: 200_001)
    let reply = AssistantMessage(content: [], api: model.api, provider: model.provider, model: model.id,
        usage: usage, stopReason: .length)
    let session = SessionManager.inMemory()
    session.appendMessage(.assistant(reply))
    let timers = AsyncStream<CopilotWarmTimer>.makeStream()
    let warmed = AsyncStream<UsageEntry>.makeStream()
    let now = LockedState<Int64>(0)
    let calls = LockedState<[SimpleStreamOptions]>([])
    let clock = CacheWarmingClock(nowMs: { now.withLock { $0 } }, sleepMs: { delay in
        let wake = AsyncStream<Void>.makeStream()
        timers.continuation.yield(CopilotWarmTimer(delay: delay, wake: wake.continuation))
        for await _ in wake.stream { break }
        try Task.checkCancellation()
    })
    let warmer = CacheWarmer(stream: { _, _, options in
        calls.withLock { $0.append(options) }
        return reply
    }, sessionManager: session, getMode: { .idle }, onWarmed: { entry in
        warmed.continuation.yield(entry)
    }, clock: clock)
    defer {
        warmer.cancelImmediately()
        timers.continuation.finish()
        warmed.continuation.finish()
    }

    let options = SimpleStreamOptions(env: [:], maxTokens: 1_000, reasoning: .low,
        cacheRetention: retention == .long ? .long : nil, sessionId: "copilot")
    await warmer.start(CacheWarmRequest(model: model, context: Context(messages: []), options: options)) { true }
    if retention == .short { await warmer.onAgentSettled() }

    let delay: Int64 = retention == .short ? 270_000 : 3_240_000
    let status = await warmer.status()
    try #require(status.state == .scheduled)
    #expect(status.nextWarmAt == delay)
    #expect(status.decision?.phase == (retention == .short ? .idle : .streaming))
    var scheduled = timers.stream.makeAsyncIterator()
    let timer = try #require(await scheduled.next())
    #expect(timer.delay == delay)
    #expect(calls.withLock { $0.isEmpty })
    now.withLock { $0 = delay }
    timer.wake.finish()

    var entries = warmed.stream.makeAsyncIterator()
    let entry = try #require(await entries.next())
    let refreshes = calls.withLock { $0 }
    #expect(refreshes.count == 1)
    let refresh = try #require(refreshes.first)
    #expect(refresh.cacheRetention == options.cacheRetention)
    #expect(refresh.maxTokens == 1)
    #expect(refresh.maxRetries == 0)
    #expect(refresh.disableContinuation == true)
    #expect(refresh.sessionId == "copilot")
    #expect(refresh.reasoning == .low)
    #expect(entry.kind == "cache_warm")
    #expect(entry.provider == model.provider)
    #expect(entry.model == model.id)
    #expect(entry.usage.cacheRead == 200_000)
}
