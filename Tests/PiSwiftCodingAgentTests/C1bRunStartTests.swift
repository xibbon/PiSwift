import Foundation
import Testing
import PiSwiftAI
import PiSwiftAgent
@testable import PiSwiftCodingAgent

// Run-start tests from v1.3.0 and overlapping prompt tests from v1.8.0.
private actor C1bRunGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private final class C1bRunResources: ResourceLoader {
    func getExtensions() -> ExtensionsResult { ExtensionsResult(paths: [], diagnostics: []) }
    func getSkills() -> (skills: [Skill], diagnostics: [ResourceDiagnostic]) { ([], []) }
    func getPrompts() -> (prompts: [PromptTemplate], diagnostics: [ResourceDiagnostic]) { ([], []) }
    func getThemes() -> (themes: [HookThemeInfo], diagnostics: [ResourceDiagnostic]) { ([], []) }
    func getAgentsFiles() -> [ContextFile] { [] }
    func getSystemPrompt() -> String? { nil }
    func getAppendSystemPrompt() -> [String] { [] }
    func getPathMetadata() -> [String: PathMetadata] { [:] }
    func extendResources(_ paths: ResourceExtensionPaths) {}
    func reload() async {}
}

private enum C1bRunStart: String, Sendable, CaseIterable {
    case user, custom
}

private func c1bRunModel(provider: String = "c1b-test") -> Model {
    Model(id: "c1b-model", name: "C1b", api: .openAIResponses, provider: provider,
          baseUrl: "https://example.invalid", reasoning: false, input: [.text, .image],
          cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
          contextWindow: 100_000, maxTokens: 100)
}

private func c1bRunResponse(_ model: Model, call: Int, toolOnCall: Int?, text: String = "done") -> AssistantMessageEventStream {
    let usesTool = call == toolOnCall
    let content: [ContentBlock] = usesTool
        ? [.toolCall(ToolCall(id: "c1b-call", name: "noop", arguments: [:]))]
        : [.text(TextContent(text: text))]
    let message = AssistantMessage(content: content, api: model.api, provider: model.provider,
        model: model.id, usage: Usage(input: 1, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: 2),
        stopReason: usesTool ? .toolUse : .stop)
    let stream = AssistantMessageEventStream()
    stream.push(.done(reason: message.stopReason, message: message))
    stream.end(message)
    return stream
}

private func c1bRunSession(
    _ api: HookAPI,
    requests: LockedState<[TranscriptContext]>,
    tools: [AgentTool] = [],
    toolOnCall: Int? = nil,
    authenticated: Bool = true,
    promptTemplates: [PromptTemplate] = []
) -> AgentSession {
    let model = c1bRunModel()
    let manager = SessionManager.inMemory()
    let auth = AuthStorage(":memory:")
    if authenticated { auth.setRuntimeApiKey(model.provider, "test") }
    let registry = ModelRegistry(auth)
    let hook = LoadedHook(path: "c1b-run", resolvedPath: "c1b-run", handlers: api.handlers,
        currentHandlers: { api.handlers }, setSendMessageHandler: api.setSendMessageHandler,
        setSendUserMessageHandler: api.setSendUserMessageHandler, isExtension: true)
    let runner = HookRunner([hook], manager.getCwd(), manager, registry)
    let agent = Agent(AgentOptions(
        initialState: AgentState(systemPrompt: "test", model: model, tools: tools),
        convertToLlm: { PiSwiftCodingAgent.convertToLlm($0) },
        streamFn: { model, context, _ in
            let call = requests.withLock { values in values.append(context); return values.count }
            return c1bRunResponse(model, call: call, toolOnCall: toolOnCall)
        }, getApiKey: { _ in "test" }))
    var settings = Settings()
    settings.compaction = CompactionSettingsOverrides(enabled: false)
    settings.retry = RetrySettings(enabled: false)
    settings.images = ImageSettings(autoResize: false, blockImages: false)
    return AgentSession(config: AgentSessionConfig(agent: agent, sessionManager: manager,
        settingsManager: SettingsManager.inMemory(settings), resourceLoader: C1bRunResources(),
        systemPromptOptions: BuildSystemPromptOptions(cwd: manager.getCwd(), contextFiles: [], skills: []),
        promptTemplates: promptTemplates, hookRunner: runner, modelRegistry: registry,
        toolRegistry: Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0) })))
}

private func c1bStartRun(_ session: AgentSession, kind: C1bRunStart, text: String = "starting message") async throws {
    switch kind {
    case .user: try await session.prompt(text)
    case .custom:
        await session.sendHookMessage(HookMessageInput(customType: "start", content: .text(text), display: true),
                                      options: HookSendMessageOptions(triggerTurn: true))
    }
}

private func c1bRunTexts(_ context: TranscriptContext) -> [String] {
    context.messages.flatMap { message -> [String] in
        guard case .user(let user) = message else { return [] }
        switch user.content {
        case .text(let text): return [text]
        case .blocks(let blocks):
            return blocks.compactMap { if case .text(let text) = $0 { return text.text }; return nil }
        }
    }
}

@Test(.timeLimit(.minutes(1))) func c1bCustomRunKeepsPromptAcrossToolRequestsAndTypedPayloads() async throws {
    let api = HookAPI()
    let events = LockedState<[BeforeAgentStartEvent]>([])
    api.on("before_agent_start") { (event: BeforeAgentStartEvent, _: HookContext) in
        events.withLock { $0.append(event) }
        return BeforeAgentStartEventResult(sections: ["extension_rules": "Answer in one word."])
    }
    let tool = AgentTool(label: "Noop", name: "noop", description: "Does nothing", parameters: [:]) { _, _, _, _ in
        AgentToolResult(content: [.text(TextContent(text: "ok"))])
    }
    let requests = LockedState<[TranscriptContext]>([])
    let session = c1bRunSession(api, requests: requests, tools: [tool], toolOnCall: 2)
    defer { session.dispose() }
    let image = ImageContent(data: "c1b-image", mimeType: "image/png")
    try await session.prompt("hello", options: PromptOptions(images: [image]))
    await session.waitForIdle()
    await session.sendHookMessage(HookMessageInput(customType: "task-done", content: .text("background task finished"),
        display: true, details: AnyCodable(["task": "one"])), options: HookSendMessageOptions(triggerTurn: true))
    await session.waitForIdle()

    let contexts = requests.withLock { $0 }
    #expect(contexts.count == 3)
    let prompts = contexts.map { getCurrentSystemPrompt($0.messages) }
    #expect(prompts.allSatisfy { $0.contains("Answer in one word.") })
    #expect(Set(prompts).count == 1)
    let observed = events.withLock { $0 }
    #expect(observed.map(\.messageType) == ["user", "custom"])
    guard observed.count == 2 else { return }
    switch observed[0].payload {
    case .user(let prompt, let images):
        #expect(prompt == "hello")
        #expect(images?.first?.data == image.data)
        #expect(images?.first?.mimeType == image.mimeType)
    case .custom: Issue.record("Expected a user payload")
    }
    switch observed[1].payload {
    case .custom(let message):
        #expect(message.customType == "task-done")
        #expect(message.display)
        #expect(message.details?.value as? [String: String] == ["task": "one"])
        if case .text(let text) = message.content { #expect(text == "background task finished") }
        else { Issue.record("Expected custom text") }
    case .user: Issue.record("Expected a custom payload")
    }
}

@Test(.timeLimit(.minutes(1))) func c1bCustomMessageDuringStartUsesOneRequest() async throws {
    let entered = C1bRunGate()
    let release = C1bRunGate()
    let api = HookAPI()
    api.on("before_agent_start") { (event: BeforeAgentStartEvent, _: HookContext) in
        guard case .custom(let message) = event.payload, message.customType == "start" else { return nil }
        await entered.open()
        await release.wait()
        return nil
    }
    let requests = LockedState<[TranscriptContext]>([])
    let session = c1bRunSession(api, requests: requests)
    defer { session.dispose() }
    let first = Task { try await c1bStartRun(session, kind: .custom, text: "first task") }
    await entered.wait()
    #expect(session.isStreaming)
    #expect(!session.isIdle)
    await session.sendHookMessage(HookMessageInput(customType: "second", content: .text("second task"), display: true),
                                  options: HookSendMessageOptions(triggerTurn: true))
    await release.open()
    try await first.value
    await session.waitForIdle()
    let contexts = requests.withLock { $0 }
    #expect(contexts.count == 1)
    #expect(contexts.first.map(c1bRunTexts) == ["first task", "second task"])
}

@Test(.timeLimit(.minutes(1)), arguments: C1bRunStart.allCases)
private func c1bContextOnlyMessageFromStartHandlerPrecedesStartingMessage(kind: C1bRunStart) async throws {
    let api = HookAPI()
    api.on("before_agent_start") { (_: BeforeAgentStartEvent, _: HookContext) in
        api.sendMessage(HookMessageInput(customType: "note", content: .text("context from handler"), display: true),
                        options: HookSendMessageOptions(triggerTurn: false))
        return nil
    }
    let requests = LockedState<[TranscriptContext]>([])
    let session = c1bRunSession(api, requests: requests)
    defer { session.dispose() }
    try await c1bStartRun(session, kind: kind)
    await session.waitForIdle()
    let contexts = requests.withLock { $0 }
    #expect(contexts.count == 1)
    #expect(contexts.first.map(c1bRunTexts) == ["context from handler", "starting message"])
}

@Test(.timeLimit(.minutes(1)), arguments: C1bRunStart.allCases)
private func c1bAbortDuringStartStopsBeforeFirstRequest(kind: C1bRunStart) async throws {
    let entered = C1bRunGate()
    let release = C1bRunGate()
    let api = HookAPI()
    api.on("before_agent_start") { (_: BeforeAgentStartEvent, _: HookContext) in
        await entered.open()
        await release.wait()
        return nil
    }
    let requests = LockedState<[TranscriptContext]>([])
    let session = c1bRunSession(api, requests: requests)
    defer { session.dispose() }
    let run = Task { try await c1bStartRun(session, kind: kind) }
    await entered.wait()
    let abort = Task { await session.abort() }
    while !session.isRunAbortRequested { await Task.yield() }
    await release.open()
    _ = try? await run.value
    await abort.value
    #expect(requests.withLock { $0.isEmpty })
    guard case .assistant(let last)? = session.messages.last else {
        Issue.record("Expected an aborted assistant message")
        return
    }
    #expect(last.stopReason == .aborted)
    #expect(session.isIdle)
}

@Test(.timeLimit(.minutes(1)), arguments: C1bRunStart.allCases)
private func c1bNextTurnMessagesFollowStartAndPrecedeHandlerMessages(kind: C1bRunStart) async throws {
    let api = HookAPI()
    api.on("before_agent_start") { (_: BeforeAgentStartEvent, _: HookContext) in
        BeforeAgentStartEventResult(message: HookMessageInput(customType: "handler", content: .text("handler message"), display: true))
    }
    let requests = LockedState<[TranscriptContext]>([])
    let session = c1bRunSession(api, requests: requests)
    defer { session.dispose() }
    await session.sendHookMessage(HookMessageInput(customType: "next", content: .text("pending next turn"), display: true),
                                  options: HookSendMessageOptions(deliverAs: .nextTurn))
    try await c1bStartRun(session, kind: kind)
    await session.waitForIdle()
    let contexts = requests.withLock { $0 }
    #expect(contexts.count == 1)
    #expect(contexts.first.map(c1bRunTexts) == ["starting message", "pending next turn", "handler message"])
}

@Test(.timeLimit(.minutes(1))) func c1bUserMessagesRequireDeliveryModeDuringStart() async throws {
    let entered = C1bRunGate()
    let release = C1bRunGate()
    let api = HookAPI()
    api.on("before_agent_start") { (_: BeforeAgentStartEvent, _: HookContext) in
        await entered.open()
        await release.wait()
        return nil
    }
    let requests = LockedState<[TranscriptContext]>([])
    let session = c1bRunSession(api, requests: requests)
    defer { session.dispose() }
    let run = Task { try await session.prompt("starting message") }
    await entered.wait()
    do {
        try await session.sendUserMessage("must reject")
        Issue.record("Expected a delivery mode error")
    } catch let error as AgentSessionError {
        if case .alreadyProcessingQueue = error {} else { Issue.record("Unexpected error: \(error)") }
    } catch { Issue.record("Unexpected error: \(error)") }
    try await session.sendUserMessage("steering message", options: HookSendMessageOptions(deliverAs: .steer))
    try await session.sendUserMessage("follow-up message", options: HookSendMessageOptions(deliverAs: .followUp))
    #expect(session.pendingMessageCount == 2)
    await release.open()
    try await run.value
    await session.waitForIdle()
    let contexts = requests.withLock { $0 }
    let allTexts = contexts.flatMap(c1bRunTexts)
    #expect(allTexts.contains("steering message"))
    #expect(allTexts.contains("follow-up message"))
    #expect(!allTexts.contains("must reject"))
    #expect(session.pendingMessageCount == 0)
}

@Test(.timeLimit(.minutes(1))) func c1bPendingInputAllowsAnotherPromptAndBlocksNavigation() async throws {
    let entered = C1bRunGate()
    let release = C1bRunGate()
    let api = HookAPI()
    api.on("input") { (event: InputEvent, _: HookContext) in
        if event.text == "starting message" {
            await entered.open()
            await release.wait()
            return InputEventResult.handled
        }
        return InputEventResult.continue
    }
    let requests = LockedState<[TranscriptContext]>([])
    let session = c1bRunSession(api, requests: requests)
    defer { session.dispose() }
    let target = session.sessionManager.appendCustomEntry("point", [:])
    let verdicts = LockedState<[PromptDisposition]>([])
    let options = PromptOptions(preflightResult: { verdict in verdicts.withLock { $0.append(verdict) } })
    let run = Task { try await session.prompt("starting message", options: options) }
    await entered.wait()
    #expect(!session.isStreaming)
    #expect(session.isIdle)
    do {
        _ = try await session.navigateTreeChecked(target)
        Issue.record("Expected navigation to fail during input")
    } catch let error as AgentSessionError {
        if case .treeNavigationDuringResponse = error {} else { Issue.record("Unexpected error: \(error)") }
    }
    try await session.prompt("second start", options: options)
    await release.open()
    try await run.value
    await session.waitForIdle()
    let contexts = requests.withLock { $0 }
    #expect(contexts.count == 1)
    #expect(contexts.first.map(c1bRunTexts) == ["second start"])
    #expect(verdicts.withLock { $0 } == [.started, .handled])
    #expect(session.isIdle)
}

@Test(.timeLimit(.minutes(1))) func c1bAuthFailureDuringPreparationResolvesIdleWaiters() async throws {
    let entered = C1bRunGate()
    let release = C1bRunGate()
    let api = HookAPI()
    api.on("input") { (_: InputEvent, _: HookContext) in
        await entered.open()
        await release.wait()
        return InputEventResult.continue
    }
    let requests = LockedState<[TranscriptContext]>([])
    let session = c1bRunSession(api, requests: requests, authenticated: false)
    defer { session.dispose() }
    let run = Task { try await session.prompt("missing auth") }
    await entered.wait()
    #expect(!session.isStreaming)
    #expect(session.isIdle)
    await session.waitForIdle()
    await release.open()
    do {
        try await run.value
        Issue.record("Expected missing authentication")
    } catch let error as AgentSessionError {
        if case .missingApiKeyForProvider(let provider, _) = error { #expect(provider == "c1b-test") }
        else { Issue.record("Unexpected error: \(error)") }
    } catch { Issue.record("Unexpected error: \(error)") }
    await session.waitForIdle()
    #expect(requests.withLock { $0.isEmpty })
    #expect(!session.isStreaming)
    #expect(session.isIdle)
}

@Test(.timeLimit(.minutes(1))) func c1bPlanModeAddsContextOnlyForUserStartPayloads() async throws {
    let api = HookAPI()
    registerPlanModeHook(api)
    api.setFlagValue("plan", .bool(true))
    let context = HookContext(sessionManager: .inMemory(), modelRegistry: ModelRegistry(AuthStorage(":memory:")),
                              model: nil, hasUI: false)
    for handler in api.handlers["session_start"] ?? [] {
        _ = try await handler(SessionStartEvent(reason: .startup), context)
    }
    let handler = try #require(api.handlers["before_agent_start"]?.first)
    let custom = BeforeAgentStartEvent(payload: .custom(message: HookMessage(
        customType: "background", content: .text("task complete"), display: true)))
    let customResult = try await handler(custom, context)
    #expect(customResult == nil)
    let user = BeforeAgentStartEvent(payload: .user(prompt: "make a plan", images: nil))
    let userResult = try await handler(user, context) as? BeforeAgentStartEventResult
    #expect(userResult?.message?.customType == "plan-mode-context")
}

@Test(.timeLimit(.minutes(1)), arguments: C1bRunStart.allCases)
private func c1bMcpStartHandlerAcceptsUserAndCustomPayloads(kind: C1bRunStart) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("c1b-mcp-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let loaded = ExtensionLoader.load(createMcpExtension(options: McpExtensionOptions(agentDir: directory,
        loadConfig: { _ in LoadedMcpConfig(servers: []) })), cwd: directory.path, eventBus: createEventBus())
    let hook = try #require(loaded.hook)
    defer { hook.dispose() }
    let manager = SessionManager.inMemory()
    let runner = HookRunner([hook], directory.path, manager, ModelRegistry(AuthStorage(":memory:")))
    let payload: BeforeAgentStartEvent.Payload
    switch kind {
    case .user: payload = .user(prompt: "hello", images: nil)
    case .custom:
        payload = .custom(message: HookMessage(customType: "background", content: .text("task complete"), display: true))
    }
    let result = await runner.emitBeforeAgentStart(payload)
    #expect(result?.sections.keys.contains(MCP_SERVERS_SECTION) == true)
}

@Test(.timeLimit(.minutes(1))) func c1bBeforeSettleKeepsRunReservedAndQueuesCustomContinuation() async throws {
    let entered = C1bRunGate()
    let release = C1bRunGate()
    let starts = LockedState(0)
    let boundaries = LockedState(0)
    let api = HookAPI()
    api.on("before_agent_start") { (_: BeforeAgentStartEvent, _: HookContext) in
        starts.withLock { $0 += 1 }
        return nil
    }
    api.on("agent_before_settle") { (_: AgentBeforeSettleEvent, _: HookContext) in
        let first = boundaries.withLock { count in count += 1; return count == 1 }
        if first {
            await entered.open()
            await release.wait()
        }
        return nil
    }
    let requests = LockedState<[TranscriptContext]>([])
    let session = c1bRunSession(api, requests: requests)
    defer { session.dispose() }
    let run = Task { try await session.prompt("starting message") }
    await entered.wait()
    #expect(session.isStreaming)
    #expect(!session.isIdle)
    do {
        try await session.prompt("must reject during boundary")
        Issue.record("Expected the concurrent start to fail")
    } catch let error as AgentSessionError {
        if case .alreadyProcessingQueue = error {} else { Issue.record("Unexpected error: \(error)") }
    } catch { Issue.record("Unexpected error: \(error)") }
    await session.sendHookMessage(HookMessageInput(customType: "boundary-note",
        content: .text("custom from boundary"), display: true), options: HookSendMessageOptions(triggerTurn: true))
    #expect(starts.withLock { $0 } == 1)
    #expect(requests.withLock { $0.count } == 1)
    await release.open()
    try await run.value
    await session.waitForIdle()
    let contexts = requests.withLock { $0 }
    #expect(contexts.count == 2)
    #expect(contexts.last.map(c1bRunTexts) == ["starting message", "custom from boundary"])
    #expect(starts.withLock { $0 } == 1)
    #expect(session.isIdle)
}

private enum OverlappingPromptCase: CaseIterable {
    case followUp, simultaneousInputs, missingBehavior, steerLiteralTemplate
}

// v1.8.0 agent-session-prompt.test.ts:505,536,578. Keep the provider open until
// both submissions report a disposition or an error.
@Test(.timeLimit(.minutes(1)), arguments: OverlappingPromptCase.allCases)
private func overlappingPromptPreflights(_ scenario: OverlappingPromptCase) async throws {
    let firstEntered = C1bRunGate(), secondEntered = C1bRunGate()
    let firstRelease = C1bRunGate(), secondRelease = C1bRunGate()
    let responseEntered = C1bRunGate(), responseRelease = C1bRunGate()
    let api = HookAPI()
    let beforeStarts = LockedState(0)
    api.on("before_agent_start") { (_: BeforeAgentStartEvent, _: HookContext) in
        beforeStarts.withLock { $0 += 1 }
        return nil
    }
    api.on("input") { (event: InputEvent, _: HookContext) in
        switch event.text {
        case "first":
            #expect(event.streamingBehavior == nil)
            await firstEntered.open()
            await firstRelease.wait()
        case "second":
            #expect(event.streamingBehavior == nil)
            await secondEntered.open()
            if scenario == .simultaneousInputs { await firstRelease.wait() }
            else { await secondRelease.wait() }
            if scenario == .steerLiteralTemplate { return InputEventResult.transform(text: "/literal") }
        default:
            break
        }
        return InputEventResult.continue
    }

    let requests = LockedState<[TranscriptContext]>([])
    let template = PromptTemplate(name: "literal", description: "", content: "expanded", source: "user", filePath: "/literal.md")
    let session = c1bRunSession(api, requests: requests, promptTemplates: [template])
    defer { session.dispose() }
    session.agent.streamFn = { model, context, _ in
        let call = requests.withLock { $0.append(context); return $0.count }
        await responseEntered.open()
        await responseRelease.wait()
        return c1bRunResponse(model, call: call, toolOnCall: nil, text: call == 1 ? "one" : "two")
    }
    let events = LockedState<[String]>([])
    let unsubscribe = session.subscribe { event in
        if event.type == "agent_start" || event.type == "agent_settled" { events.withLock { $0.append(event.type) } }
    }
    defer { unsubscribe() }
    let firstVerdicts = LockedState<[PromptDisposition]>([])
    let secondVerdicts = LockedState<[PromptDisposition]>([])
    let behavior: HookInputStreamingBehavior? = switch scenario {
    case .followUp, .simultaneousInputs: .followUp
    case .missingBehavior: nil
    case .steerLiteralTemplate: .steer
    }
    let first = Task {
        try await session.submitPrompt("first", options: PromptOptions(streamingBehavior: behavior,
            preflightResult: { verdict in firstVerdicts.withLock { $0.append(verdict) } }))
    }
    await firstEntered.wait()
    let second = Task {
        try await session.submitPrompt("second", options: PromptOptions(expandPromptTemplates: scenario != .steerLiteralTemplate,
            streamingBehavior: behavior, preflightResult: { verdict in secondVerdicts.withLock { $0.append(verdict) } }))
    }
    await secondEntered.wait()
    #expect(!session.isStreaming)
    await firstRelease.open()
    let firstRun = try await first.value
    await responseEntered.wait()

    // The winning prompt already took its next-turn messages. Only the next
    // fresh run can take this one, even if a competing preflight is queued.
    let checkNextTurn = scenario == .followUp || scenario == .missingBehavior
    if checkNextTurn {
        await session.sendHookMessage(HookMessageInput(customType: "note", content: .text("saved note"), display: true),
            options: HookSendMessageOptions(deliverAs: .nextTurn))
    }
    await secondRelease.open()
    let secondResult = await second.result
    await responseRelease.open()
    try await firstRun.value
    switch secondResult {
    case .success(let run):
        #expect(scenario != .missingBehavior)
        try await run.value
    case .failure(let error):
        #expect(scenario == .missingBehavior)
        #expect(error.localizedDescription == "Agent is already processing. Specify streamingBehavior ('steer' or 'followUp') to queue the message.")
    }
    await session.waitForIdle()
    #expect(session.isIdle)
    #expect(events.withLock { $0 } == ["agent_start", "agent_settled"])
    #expect(beforeStarts.withLock { $0 } == 1)
    let firstWon = firstVerdicts.withLock { $0 == [.started] }
    if scenario != .simultaneousInputs { #expect(firstWon) }
    #expect(firstVerdicts.withLock { $0 } == (firstWon ? [.started] : [.queued]))
    let expectedSecond: [PromptDisposition] = scenario == .missingBehavior ? [] : (firstWon ? [.queued] : [.started])
    #expect(secondVerdicts.withLock { $0 } == expectedSecond)

    let transcript = session.messages.compactMap { message -> String? in
        switch message {
        case .user(let user): return contentText(user.content, separator: "")
        case .assistant(let assistant): return contentText(assistant.content, separator: "")
        default: return nil
        }
    }
    let other = scenario == .steerLiteralTemplate ? "/literal" : "second"
    let expected = scenario == .missingBehavior ? ["first", "one"]
        : [firstWon ? "first" : other, "one", firstWon ? other : "first", "two"]
    #expect(transcript == expected)
    #expect(requests.withLock { $0.count } == (scenario == .missingBehavior ? 1 : 2))
    if checkNextTurn {
        #expect(requests.withLock { !$0.flatMap(c1bRunTexts).contains("saved note") })
        try await session.prompt("next run")
        #expect(requests.withLock { $0.last.map(c1bRunTexts)?.suffix(2) } == ["next run", "saved note"])
    }
}

@Test(.timeLimit(.minutes(1))) private func deferredPreparedPromptReportsAuthFailure() async throws {
    let api = HookAPI()
    let inputEntered = C1bRunGate(), releaseInput = C1bRunGate()
    let settling = C1bRunGate(), releaseSettlement = C1bRunGate()
    api.on("input") { (event: InputEvent, _: HookContext) in
        if event.text == "later" {
            await inputEntered.open()
            await releaseInput.wait()
        }
        return InputEventResult.continue
    }
    api.on("agent_settled") { (_: AgentSettledEvent, _: HookContext) in
        await settling.open()
        await releaseSettlement.wait()
        return nil
    }
    let session = c1bRunSession(api, requests: LockedState([]))
    defer { session.dispose() }
    let failures = LockedState<[String]>([])
    let later = Task {
        var options = PromptOptions(preflightResult: { _ in Issue.record("Unexpected acceptance") })
        options.deferredPreflightError = { error in failures.withLock { $0.append(error.localizedDescription) } }
        return try await session.submitPrompt("later", options: options)
    }
    await inputEntered.wait()
    let active = Task { try await session.prompt("first") }
    await settling.wait()
    await releaseInput.open()
    _ = try await later.value
    session.modelRegistry.authStorage.removeRuntimeApiKey("c1b-test")
    await releaseSettlement.open()
    try await active.value
    for _ in 0..<100 where failures.withLock({ $0.isEmpty }) {
        try await Task.sleep(for: .milliseconds(5))
    }
    let expected = AgentSessionError.missingApiKeyForProvider(provider: "c1b-test", authPath: getAuthPath())
    #expect(failures.withLock { $0 } == [expected.localizedDescription])
}
