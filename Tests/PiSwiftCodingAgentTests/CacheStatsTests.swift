import Testing
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent

private func cacheStatsAssistant(timestamp: Int64, input: Int, cacheRead: Int) -> AssistantMessage {
    AssistantMessage(
        content: [.text(TextContent(text: "response"))],
        api: .openAIResponses,
        provider: "openai",
        model: "gpt-4o-mini",
        usage: Usage(
            input: input,
            output: 20,
            cacheRead: cacheRead,
            cacheWrite: 0,
            totalTokens: input + cacheRead + 20,
            cost: UsageCost(input: Double(input) / 1_000_000, cacheRead: Double(cacheRead) / 10_000_000)
        ),
        stopReason: .stop,
        timestamp: timestamp
    )
}

@Test func cacheStatsReportsSignificantRebilledPromptTokens() throws {
    let first = cacheStatsAssistant(timestamp: 1_000, input: 1_000, cacheRead: 9_000)
    let second = cacheStatsAssistant(timestamp: 1_000 + CACHE_TTL_MS, input: 10_000, cacheRead: 0)
    let entries: [SessionEntry] = [
        .message(SessionMessageEntry(id: "first", timestamp: "2026-01-01T00:00:00Z", message: .assistant(first))),
        .message(SessionMessageEntry(id: "second", parentId: "first", timestamp: "2026-01-01T00:05:00Z", message: .assistant(second))),
    ]

    let registry = ModelRegistry(AuthStorage(":memory:"))
    let misses = collectCacheMisses(entries, modelRegistry: registry)
    let miss = try #require(misses["second"])
    #expect(miss.missedTokens == 10_000)
    #expect(miss.idleMs == CACHE_TTL_MS)
    #expect(computeCacheWaste(entries, modelRegistry: registry).missCount == 1)
}

@Test func cacheStatsResetsAtCompactionBoundary() {
    let first = cacheStatsAssistant(timestamp: 1_000, input: 1_000, cacheRead: 9_000)
    let second = cacheStatsAssistant(timestamp: 2_000, input: 10_000, cacheRead: 0)
    let entries: [SessionEntry] = [
        .message(SessionMessageEntry(id: "first", timestamp: "2026-01-01T00:00:00Z", message: .assistant(first))),
        .compaction(CompactionEntry(id: "compact", parentId: "first", timestamp: "2026-01-01T00:00:01Z", summary: "summary", firstKeptEntryId: "first", tokensBefore: 10_000)),
        .message(SessionMessageEntry(id: "second", parentId: "compact", timestamp: "2026-01-01T00:00:02Z", message: .assistant(second))),
    ]

    #expect(computeCacheWaste(entries, modelRegistry: ModelRegistry(AuthStorage(":memory:"))).missCount == 0)
}

@Test func cacheStatsUsesOnlyCacheWarmUsageAsRefresh() throws {
    let first = cacheStatsAssistant(timestamp: 0, input: 1_000, cacheRead: 9_000)
    let miss = cacheStatsAssistant(timestamp: 600_000, input: 10_000, cacheRead: 0)
    let refreshUsage = Usage(
        input: 0, output: 1, cacheRead: 10_000, cacheWrite: 0, totalTokens: 10_001
    )
    func entries(kind: String) -> [SessionEntry] {
        [
            .message(SessionMessageEntry(id: "first", timestamp: "1970-01-01T00:00:00Z", message: .assistant(first))),
            .usage(UsageEntry(
                id: "refresh", parentId: "first", timestamp: "1970-01-01T00:08:20Z",
                kind: kind, provider: "openai", model: "gpt-4o-mini", usage: refreshUsage
            )),
        ]
    }
    let registry = ModelRegistry(AuthStorage(":memory:"))
    let warmed = try #require(detectCacheMiss(entries(kind: "cache_warm"), message: miss, modelRegistry: registry))
    let other = try #require(detectCacheMiss(entries(kind: "custom_operation"), message: miss, modelRegistry: registry))
    #expect(warmed.idleMs == 100_000)
    #expect(other.idleMs == 600_000)
}

private func servedModelAssistant(timestamp: Int64, cacheWrite: Int, cost: Double) -> AssistantMessage {
    AssistantMessage(
        content: [], api: .anthropicMessages, provider: "github-copilot",
        model: "claude-opus-5.5", responseModel: "claude-opus-5-5",
        usage: Usage(input: 0, output: 10, cacheRead: 0, cacheWrite: cacheWrite,
                     totalTokens: cacheWrite + 10, cost: UsageCost(cacheWrite: cost)),
        stopReason: .stop, timestamp: timestamp
    )
}

@Test(arguments: [false, true]) func cacheStatsUsesServedModelForWarmAndAssistant(_ warmed: Bool) throws {
    let first = servedModelAssistant(timestamp: 0, cacheWrite: 100_000, cost: 0.375)
    let current = servedModelAssistant(timestamp: 600_000, cacheWrite: 110_000, cost: 0.4125)
    var entries: [SessionEntry] = [
        .message(SessionMessageEntry(id: "first", timestamp: "1970-01-01T00:00:00Z", message: .assistant(first))),
    ]
    if warmed {
        entries.append(.usage(UsageEntry(
            id: "warm", parentId: "first", timestamp: "1970-01-01T00:08:20Z", kind: "cache_warm",
            provider: first.provider, model: "claude-opus-5-5",
            usage: Usage(input: 0, output: 0, cacheRead: 100_000, cacheWrite: 0, totalTokens: 100_000)
        )))
    }
    let registry = ModelRegistry(AuthStorage(":memory:"))
    let miss = try #require(detectCacheMiss(entries, message: current, modelRegistry: registry))
    #expect(miss.missedTokens == 100_000)
    #expect(!miss.modelChanged)
    let configured = try #require(registry.find(current.provider, current.model))
    #expect(registry.find(current.provider, "claude-opus-5-5") == nil)
    #expect(abs(miss.missedCost - (0.375 - configured.cost.cacheRead / 10)) < 0.000_001)
}
