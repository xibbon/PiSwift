import Foundation
import Testing
import PiSwiftAI
import PiSwiftCodingAgent
import PiSwiftDurable
import PiSwiftDurableTesting
@testable import PiSwiftCodingAgentDurable

private final class RecordingDurableModels: DurableModels, @unchecked Sendable {
    let models: [Model]
    private let lock = NSLock()
    private var captured: [Int?] = []

    init(models: [Model]) {
        self.models = models
    }

    func getAvailableSnapshot() -> [Model] { models }

    func getModel(provider: String, modelId: String) -> Model? {
        models.first { $0.provider == provider && $0.id == modelId }
    }

    func streamSimple(model: Model, context: PiSwiftAI.Context, options: SimpleStreamOptions) -> AssistantMessageEventStream {
        lock.withLock { captured.append(options.maxTokens) }
        let stream = AssistantMessageEventStream()
        let reply = AssistantMessage(
            content: [.text(TextContent(text: "ok"))],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: Usage(input: 5, output: 2, cacheRead: 0, cacheWrite: 0, totalTokens: 7),
            stopReason: .stop
        )
        stream.push(.start(partial: reply))
        stream.push(.done(reason: .stop, message: reply))
        stream.end(reply)
        return stream
    }

    func capturedMaxTokens() -> [Int?] {
        lock.withLock { captured }
    }
}

@Test func harnessSettingsForwardsAndClampsMaxTokensInDurableGeneration() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("piswift-durable-maxtokens-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    // Legacy JSON without maxTokens still decodes cleanly.
    let legacy = try JSONDecoder().decode(ConversationStreamOptions.self, from: Data(#"{"timeoutMs":5000}"#.utf8))
    #expect(legacy.maxTokens == nil)
    #expect(legacy.timeoutMs == 5_000)

    let settingsManager = SettingsManager.create(dir.path, dir.path, projectTrusted: false)
    settingsManager.setMaxTokens(8_192)
    let resolved = harnessSettings(from: settingsManager).resolve()
    #expect(resolved.stream.maxTokens == 8_192)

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
        id: "custom-small",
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

    let models = RecordingDurableModels(models: [largeModel, smallModel])
    let storage = try await SqliteStorage.open(path: dir.appendingPathComponent("durable.sqlite").path)
    let harness = try await Harness.open(
        storage: storage,
        options: HarnessOptions(
            models: models,
            registry: createRegistry(),
            settings: harnessSettings(from: settingsManager)
        ),
        context: .background
    )
    defer { Task { try? await harness.close(context: .background) } }

    let root = try await harness.root(
        options: .init(agent: AgentChange(model: .set(ModelRef(provider: "openrouter", modelId: "anthropic/claude-sonnet-5.5")))),
        context: .background
    )
    _ = try await root.submit(.input(content: .text("first")), context: .background)
    try await eventually {
        models.capturedMaxTokens().count == 1
    }

    try await root.configure(
        change: AgentChange(model: .set(ModelRef(provider: "custom", modelId: "custom-small"))),
        context: .background
    )
    _ = try await root.submit(.input(content: .text("second")), context: .background)
    try await eventually {
        models.capturedMaxTokens().count == 2
    }

    #expect(models.capturedMaxTokens() == [8_192, 4_096])
}
