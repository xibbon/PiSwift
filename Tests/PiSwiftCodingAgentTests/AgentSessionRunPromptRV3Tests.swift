import Foundation
import Testing
import PiSwiftAI
import PiSwiftAgent
@testable import PiSwiftCodingAgent

private struct RunPromptRequest: Sendable {
    let model: Model
    let context: TranscriptContext
    let sessionPrompt: String?

    var prompt: String { getCurrentSystemPrompt(context.messages) }
    var systems: [SystemMessage] { context.messages.compactMap(\.transcriptSystemMessage) }
}

private struct RunPromptFixture {
    let session: AgentSession
    let runner: HookRunner
    let requests: LockedState<[RunPromptRequest]>

    init(manager: SessionManager = .inMemory(), model: Model, registry: ModelRegistry? = nil,
         beforeStart: HookHandler? = nil, failsFirst: Bool = false) {
        let auth = AuthStorage(":memory:")
        auth.setRuntimeApiKey("openai", "test")
        let registry = registry ?? ModelRegistry(auth)
        let hooks = beforeStart.map {
            [LoadedHook(path: "rv3", resolvedPath: "rv3", handlers: ["before_agent_start": [$0]])]
        } ?? []
        let runner = HookRunner(hooks, manager.getCwd(), manager, registry)
        let requests = LockedState<[RunPromptRequest]>([])
        let readSessionPrompt = LockedState<(@Sendable () throws -> String?)?>(nil)
        let tool = AgentTool(label: "Read", name: "read", description: "Read", parameters: [:]) { _, _, _, _ in
            AgentToolResult(content: [.text(TextContent(text: "read"))])
        }
        let agent = Agent(AgentOptions(
            initialState: AgentState(systemPrompt: "", model: model, tools: [tool]),
            streamFn: { model, context, _ in
                let readPrompt = readSessionPrompt.withLock { $0 }
                let request = RunPromptRequest(model: model, context: context, sessionPrompt: try? readPrompt?())
                let call = requests.withLock { recorded in
                    recorded.append(request)
                    return recorded.count
                }
                let failed = failsFirst && call == 1
                let callsTool = failsFirst && call == 2
                let content: [ContentBlock] = callsTool
                    ? [.toolCall(ToolCall(id: "read-1", name: "read", arguments: [:]))]
                    : [.text(TextContent(text: "answer"))]
                let message = AssistantMessage(content: content, api: model.api, provider: model.provider, model: model.id,
                    usage: Usage(input: 1, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: 2),
                    stopReason: failed ? .error : callsTool ? .toolUse : .stop,
                    errorMessage: failed ? "Test response failed" : nil)
                let stream = AssistantMessageEventStream()
                if failed {
                    stream.push(.error(reason: .error, error: message))
                } else {
                    stream.push(.done(reason: message.stopReason, message: message))
                }
                stream.end(message)
                return stream
            }, getApiKey: { _ in "test" }))
        var settings = Settings()
        settings.compaction = CompactionSettingsOverrides(enabled: false)
        settings.retry = RetrySettings(enabled: false)
        let session = AgentSession(config: AgentSessionConfig(agent: agent, sessionManager: manager,
            settingsManager: SettingsManager.inMemory(settings), resourceLoader: TestResourceLoader(),
            systemPromptOptions: BuildSystemPromptOptions(customPrompt: "Base prompt.", cwd: manager.getCwd()),
            hookRunner: runner, modelRegistry: registry, toolRegistry: [tool.name: tool]))
        readSessionPrompt.withLock { $0 = { [weak session] in try session?.systemPrompt } }
        self.session = session
        self.runner = runner
        self.requests = requests
    }
}

private func runPromptModel(_ id: String, _ name: String) -> Model {
    Model(id: id, name: name, api: .openAIResponses, provider: "openai", baseUrl: "https://example.invalid",
        reasoning: false, input: [.text], cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
        contextWindow: 100_000, maxTokens: 4096)
}

@Test(.timeLimit(.minutes(1))) func rv3ContinuationPatchesModelOnFirstRequest() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rv3-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let manager = SessionManager.create(directory.path, directory.path)
    let file = try #require(manager.newSession(NewSessionOptions(id: "rv3")))
    let first = runPromptModel("one", "One")
    let second = runPromptModel("two", "Two")
    let fixture = RunPromptFixture(manager: manager, model: first, failsFirst: true)
    let session = fixture.session
    defer { session.dispose() }

    try await session.prompt("fail on One")
    try await session.setModel(second)
    await #expect(throws: AgentError.lastMessageAssistant) { try await session.continue() }
    await session.waitForIdle()
    #expect(manager.buildSessionProjection().messages.compactMap(\.transcriptSystemMessage).count == 1)
    try #require(session.dropTrailingErroredAssistant())
    try await session.continue()
    await session.waitForIdle()

    let requests = fixture.requests.withLock { $0 }
    try #require(requests.count == 3)
    #expect(requests.map { $0.model.id } == [first.id, second.id, second.id])
    #expect(requests[0].prompt.contains("powered by the model One"))
    #expect(requests[1].prompt.contains("powered by the model Two"))
    #expect(!requests[1].prompt.contains("powered by the model One"))
    #expect(requests[1].prompt == requests[1].sessionPrompt)
    #expect(requests[2].prompt == requests[2].sessionPrompt)
    #expect(requests.map { $0.systems.count } == [1, 2, 2])

    let patch = SystemPromptSections([("model", "<model>\nYou are powered by the model Two (id: two, provider: openai).\n</model>")])
    #expect(requests[1].systems.last?.sections == patch)
    let messages = manager.buildSessionProjection().messages
    let systems = messages.compactMap(\.transcriptSystemMessage)
    #expect(systems.count == 2)
    #expect(systems.last?.sections == patch)
    let reopened = try SessionManager.open(file)
    let replay = reopened.buildSessionProjection().messages
    #expect(replay.compactMap(\.transcriptSystemMessage).map(\.sections) == systems.map(\.sections))
    #expect(getCurrentSystemMessage(replay)?.sections == getCurrentSystemMessage(requests[1].context.messages)?.sections)
}

@Test(.timeLimit(.minutes(1))) func rv3PublicOptionsExcludeHookForceAndAppend() async throws {
    let starts = LockedState(0)
    let fixture = RunPromptFixture(model: runPromptModel("one", "One"), beforeStart: { _, _ in
        let first = starts.withLock { $0 += 1; return $0 == 1 }
        return first ? BeforeAgentStartEventResult(systemPromptAppend: "Hook append", systemPrompt: "FORCED") : nil
    })
    let session = fixture.session
    defer { session.dispose() }
    let base = try session.systemPrompt

    try await session.prompt("with the hook prompt")
    let request = try #require(fixture.requests.withLock { $0.first })
    #expect(request.prompt == "FORCED")
    #expect(request.sessionPrompt == "FORCED")
    let options = session.getCurrentSystemPromptOptions()
    #expect(options.forceSystemPrompt == nil)
    #expect(options.appendSystemPrompt == nil)
    let hookOptions = fixture.runner.createCommandContext().getSystemPromptOptions()
    #expect(hookOptions.forceSystemPrompt == nil)
    #expect(hookOptions.appendSystemPrompt == nil)
    #expect(try buildSystemPrompt(hookOptions) == base)
    #expect(try session.systemPrompt == base)

    try await session.prompt("fresh prompt")
    let fresh = try #require(fixture.requests.withLock { $0.last })
    #expect(fresh.prompt == base)
    #expect(fresh.sessionPrompt == base)
}

@Test(.timeLimit(.minutes(1))) func rv3ContinuationKeepsPlanAndClearsHookForceAndAppend() async throws {
    let starts = LockedState(0)
    let fixture = RunPromptFixture(model: runPromptModel("one", "One"), beforeStart: { _, _ in
        let first = starts.withLock { $0 += 1; return $0 == 1 }
        return first ? BeforeAgentStartEventResult(systemPromptAppend: "Hook append", systemPrompt: "FORCED",
                                                   sections: ["plan": "Plan first."]) : nil
    }, failsFirst: true)
    let session = fixture.session
    defer { session.dispose() }
    let base = try session.systemPrompt

    try await session.prompt("start with a plan")
    try #require(session.dropTrailingErroredAssistant())
    #expect(try session.systemPrompt == base)
    try await session.continue()
    await session.waitForIdle()

    let requests = fixture.requests.withLock { $0 }
    try #require(requests.count == 3)
    #expect(requests[0].prompt == "FORCED")
    let hasPlan = requests.dropFirst().map { $0.prompt.contains("<plan>\nPlan first.\n</plan>") }
    #expect(hasPlan == [true, true])
    #expect(!requests[1].prompt.contains("FORCED"))
    #expect(!requests[1].prompt.contains("Hook append"))
    #expect(requests[1].sessionPrompt == requests[1].prompt)
    #expect(requests[2].sessionPrompt == requests[2].prompt)
    let updates = session.sessionManager.buildSessionProjection().messages.compactMap(\.transcriptSystemMessage)
    #expect(updates.flatMap { $0.sections?.entries ?? [] }.filter { $0.name == "plan" }.count == 1)

    try await session.prompt("start a new prompt without a plan")
    #expect(starts.withLock { $0 } == 2)
    let fresh = try #require(fixture.requests.withLock { $0.last })
    #expect(fresh.prompt == base)
    #expect(fresh.systems.last?.sections?.entries.contains { $0.name == "plan" && $0.value == nil } == true)
}

@Test(.timeLimit(.minutes(1))) func rv3VirtualModelPromptNamesTheRouter() async throws {
    let auth = AuthStorage(":memory:")
    auth.setRuntimeApiKey("openai", "test")
    let registry = ModelRegistry(auth)
    let physical = getModel(provider: .openai, modelId: "gpt-4o-mini")
    try registry.registerVirtualModel(VirtualModelDefinition(
        provider: "router", id: "auto", name: "Auto", thinkingLevels: [.off],
        contextWindow: 50_000, maxTokens: 4096, route: { _ in
            ModelRoute(model: physical, thinkingLevel: .off)
        }), sourceId: "rv3")
    let router = try #require(registry.find("router", "auto"))
    let fixture = RunPromptFixture(model: router, registry: registry)
    defer { fixture.session.dispose() }

    try await fixture.session.prompt("route this request")
    let request = try #require(fixture.requests.withLock { $0.first })
    #expect(request.model.id == physical.id)
    #expect(fixture.session.agent.state.model.id == router.id)
    #expect(getCurrentSystemMessage(request.context.messages)?.sections?["model"] ==
        "<model>\nYou are powered by the model Auto (id: auto, provider: router).\n</model>")
}
