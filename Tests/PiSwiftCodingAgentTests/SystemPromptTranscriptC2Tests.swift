import Foundation
import Testing
import PiSwiftAI
import PiSwiftAgent
@testable import PiSwiftCodingAgent

private func c2Response(_ model: Model, tool: String? = nil) -> AssistantMessageEventStream {
    let stream = AssistantMessageEventStream()
    let content: [ContentBlock] = tool.map { [.toolCall(ToolCall(id: "call", name: $0, arguments: [:]))] }
        ?? [.text(TextContent(text: "ok"))]
    let reason: StopReason = tool == nil ? .stop : .toolUse
    let message = AssistantMessage(content: content, api: model.api,
        provider: model.provider, model: model.id,
        usage: Usage(input: 1, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: 2), stopReason: reason)
    stream.push(.done(reason: reason, message: message))
    stream.end(message)
    return stream
}

private func c2Session(_ manager: SessionManager, requests: LockedState<[TranscriptContext]>,
                       tools: [AgentTool] = [], hooks: [LoadedHook] = [],
                       model: Model = getModel(provider: .openai, modelId: "gpt-4o-mini"),
                       settings: Settings = Settings(),
                       loader: ResourceLoader = TestResourceLoader(),
                       sections: SystemPromptSections? = nil,
                       firstToolCall: String? = nil) -> AgentSession {
    let auth = AuthStorage(":memory:")
    auth.setRuntimeApiKey(model.provider, "test")
    let runner = hooks.isEmpty ? nil : HookRunner(hooks, manager.getCwd(), manager, ModelRegistry(auth))
    let agent = Agent(AgentOptions(initialState: AgentState(systemPrompt: "old", model: model, tools: tools),
        streamFn: { model, context, _ in
            let isFirst = requests.withLock { contexts in
                contexts.append(context)
                return contexts.count == 1
            }
            return c2Response(model, tool: isFirst ? firstToolCall : nil)
        }, getApiKey: { _ in "test" }))
    return AgentSession(config: AgentSessionConfig(agent: agent, sessionManager: manager,
        settingsManager: SettingsManager.inMemory(settings), resourceLoader: loader,
        systemPromptOptions: BuildSystemPromptOptions(cwd: manager.getCwd(), contextFiles: [], skills: [], sections: sections),
        hookRunner: runner,
        modelRegistry: ModelRegistry(auth), toolRegistry: Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0) })))
}

private func c2Tool() -> AgentTool {
    AgentTool(label: "read", name: "read", description: "Read", parameters: [:]) { _, _, _, _ in
        AgentToolResult(content: [.text(TextContent(text: "read"))])
    }
}

@Test(.timeLimit(.minutes(1))) func c2FirstRequestPersistsStructuredHeadAndReloads() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("c2-head-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let manager = SessionManager.create(directory.path, directory.path)
    let file = try #require(manager.newSession(NewSessionOptions(id: "c2-head")))
    let requests = LockedState<[TranscriptContext]>([])
    let session = c2Session(manager, requests: requests, tools: [c2Tool()])
    defer { session.dispose() }
    try await session.prompt("hello")
    let entries = manager.getEntries()
    guard case .message(let first) = try #require(entries.first), case .system(let system) = first.message else {
        Issue.record("Missing leading persisted system message"); return
    }
    #expect(system.sections?.entries.map(\.name) == ["preamble", "tools", "rules", "docs", "model", "cwd"])
    #expect(system.toolsAdded?.map(\.name) == ["read"])
    #expect(requests.withLock { $0.first?.messages.first?.role } == "system")
    let reopened = try SessionManager.open(file)
    #expect(getCurrentSystemPrompt(reopened.buildSessionProjection().messages) == getSystemMessageText(system))
}

private func cc1Model(_ id: String, name: String) -> Model {
    Model(id: id, name: name, api: .openAIResponses, provider: "openai", baseUrl: "https://example.invalid",
        reasoning: false, input: [.text], cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
        contextWindow: 100_000, maxTokens: 4096)
}

@Test func cc1NamesModelBeforeWorkingDirectory() throws {
    let model = SystemPromptModel(id: "qwen/qwen4-35b-a3b", name: "Qwen4 35B A3B", provider: "openrouter")
    let prompt = try buildSystemPrompt(BuildSystemPromptOptions(selectedTools: [], cwd: "/tmp", model: model))
    #expect(prompt.contains("<model>\nYou are powered by the model Qwen4 35B A3B (id: qwen/qwen4-35b-a3b, provider: openrouter).\n</model>\n\n<cwd>"))

    var custom = BuildSystemPromptOptions(customPrompt: "You are Exact.", cwd: "/tmp", model: model)
    custom.model?.name = model.id
    #expect(try buildSystemPrompt(custom) ==
        "You are Exact.\n\n<model>\nYou are powered by the model qwen/qwen4-35b-a3b (provider: openrouter).\n</model>\n\n<cwd>\n/tmp\n</cwd>")
    let skill = Skill(name: "test", description: "Test skill", filePath: "/tmp/test/SKILL.md", baseDir: "/tmp/test", source: "test")
    custom.skills = [skill]
    #expect(try buildSystemPromptSections(custom).entries.map(\.name) == ["preamble", "skills", "model", "cwd"])
    custom.forceSystemPrompt = "Exact forced prompt"
    #expect(try buildSystemPrompt(custom) == "Exact forced prompt")
    #expect(try buildSystemPromptSections(BuildSystemPromptOptions(cwd: "/tmp"))["model"] == nil)
}

@Test func cc1ModelUsesUTF16ForRenderingAndDiff() throws {
    var options = BuildSystemPromptOptions(cwd: "/tmp", model: SystemPromptModel(id: "e\u{301}", name: "é", provider: "test"))
    let original = try buildSystemPromptSections(options)
    #expect(original["model"]?.contains("(id: e\u{301}, provider: test)") == true)
    options.model?.provider = "te\u{301}st"
    let previous = try buildSystemPromptSections(options)
    options.model?.provider = "tést"
    let current = try buildSystemPromptSections(options)
    let patch = try #require(diffSystemPromptSections(previous, current))
    #expect(patch.entries.map(\.name) == ["model"])
    #expect(patch["model"]?.utf16.elementsEqual(try #require(current["model"]).utf16) == true)
}

@Test(.timeLimit(.minutes(1))) func cc1SetModelUpdatesAccessorsAndPatchesOnlyModel() async throws {
    let manager = SessionManager.inMemory()
    let requests = LockedState<[TranscriptContext]>([])
    let first = cc1Model("faux-1", name: "One")
    let second = cc1Model("faux-2", name: "Two")
    let session = c2Session(manager, requests: requests, model: first)
    defer { session.dispose() }
    let initial = "<model>\nYou are powered by the model One (id: faux-1, provider: openai).\n</model>"
    let changed = "<model>\nYou are powered by the model Two (id: faux-2, provider: openai).\n</model>"
    try await session.prompt("one")
    #expect(requests.withLock { $0.first?.messages.first?.transcriptSystemMessage?.sections?["model"] } == initial)

    try await session.setModel(second)
    #expect(try session.systemPrompt.contains(changed))
    #expect(session.getCurrentSystemPromptOptions().model == SystemPromptModel(id: second.id, name: second.name, provider: second.provider))
    #expect(getCurrentSystemPrompt(manager.buildSessionProjection().messages).contains(initial))
    try await session.prompt("two")
    try await session.prompt("three")

    let captured = requests.withLock { $0 }
    #expect(captured.count == 3)
    let updates = captured.map { $0.messages.compactMap(\.transcriptSystemMessage) }
    #expect(updates.map(\.count) == [1, 2, 2])
    #expect(updates.dropFirst().first?.last?.sections == SystemPromptSections([("model", changed)]))
    #expect(try getCurrentSystemPrompt(manager.buildSessionProjection().messages) == session.systemPrompt)
}

@Test(.timeLimit(.minutes(1))) func cc1CycleModelPatchesOnlyModel() async throws {
    let requests = LockedState<[TranscriptContext]>([])
    let first = cc1Model("faux-1", name: "One")
    let second = cc1Model("faux-2", name: "Two")
    let session = c2Session(.inMemory(), requests: requests, model: first)
    defer { session.dispose() }
    session.setScopedModels([ScopedModel(model: first), ScopedModel(model: second)])
    try await session.prompt("one")
    #expect(try await session.cycleModel()?.model.id == second.id)
    try await session.prompt("two")
    let patch = requests.withLock { $0.last?.messages.compactMap(\.transcriptSystemMessage).last?.sections }
    #expect(patch == SystemPromptSections([("model", "<model>\nYou are powered by the model Two (id: faux-2, provider: openai).\n</model>")]))
}

@Test(.timeLimit(.minutes(1))) func beforeAgentStartSeesRequestModelAfterSwitch() async throws {
    let manager = SessionManager.inMemory()
    let requests = LockedState<[TranscriptContext]>([])
    let returnedPrompt = LockedState<String?>(nil)
    let first = cc1Model("faux-1", name: "One")
    let second = cc1Model("faux-2", name: "Two")
    let modelLine = "You are powered by the model Two (id: faux-2, provider: openai)."
    let handler: HookHandler = { value, context in
        _ = try #require(value as? BeforeAgentStartEvent)
        let options = context.getSystemPromptOptions()
        #expect(options.model == SystemPromptModel(id: second.id, name: second.name, provider: second.provider))
        #expect(context.getSystemPrompt()?.contains(modelLine) == true)
        let extended = try buildSystemPrompt(options) + "\nextended"
        returnedPrompt.withLock { $0 = extended }
        return BeforeAgentStartEventResult(systemPrompt: extended)
    }
    let hook = LoadedHook(path: "prompt", resolvedPath: "prompt", handlers: ["before_agent_start": [handler]])
    let session = c2Session(manager, requests: requests, hooks: [hook], model: first)
    defer { session.dispose() }
    try await session.setModel(second)
    try await session.prompt("which model?")

    let request = try #require(requests.withLock { $0.first })
    let head = try #require(request.messages.first?.transcriptSystemMessage)
    let prompt = getSystemMessageText(head)
    #expect(prompt == (try #require(returnedPrompt.withLock { $0 })))
    #expect(prompt.contains(modelLine))
    #expect(!prompt.contains("model One"))
    let response = try #require(manager.buildSessionProjection().messages.last)
    guard case .assistant(let assistant) = response else {
        Issue.record("Missing response from the request model")
        return
    }
    #expect(assistant.model == second.id)
}

@Test(.timeLimit(.minutes(1)), arguments: ["before_agent_start", "turn_end"]) func cc1ExtensionSwitchPatchesNextRequest(
    _ switchEvent: String
) async throws {
    let requests = LockedState<[TranscriptContext]>([])
    let first = cc1Model("faux-1", name: "One")
    let second = cc1Model("faux-2", name: "Two")
    let api = HookAPI()
    let changes = LockedState(0)
    let handler: HookHandler = { _, ctx in
        let count = changes.withLock { count in
            count += 1
            return count
        }
        guard count == (switchEvent == "before_agent_start" ? 2 : 1) else { return nil }
        #expect(await api.setModel(second))
        #expect(ctx.getSystemPromptOptions().model?.id == second.id)
        #expect(ctx.getSystemPrompt()?.contains("model Two (id: faux-2, provider: openai).") == true)
        return nil
    }
    let hook = LoadedHook(path: "cc1", resolvedPath: "cc1", handlers: [switchEvent: [handler]],
        setSetModelHandler: api.setSetModelHandler)
    let session = c2Session(.inMemory(), requests: requests, tools: [c2Tool()], hooks: [hook], model: first,
        firstToolCall: switchEvent == "turn_end" ? "read" : nil)
    defer { session.dispose() }
    try await session.prompt("one")
    if switchEvent == "before_agent_start" { try await session.prompt("two") }
    let captured = requests.withLock { $0 }
    #expect(captured.count == 2)
    #expect(captured.last?.messages.compactMap(\.transcriptSystemMessage).last?.sections ==
        SystemPromptSections([("model", "<model>\nYou are powered by the model Two (id: faux-2, provider: openai).\n</model>")]))
}

@Test(.timeLimit(.minutes(1))) func cc1HostModelSectionOverridesGeneratedIdentity() async throws {
    let manager = SessionManager.inMemory()
    let requests = LockedState<[TranscriptContext]>([])
    let session = c2Session(manager, requests: requests, model: cc1Model("faux-1", name: "One"),
        sections: SystemPromptSections([("model", "Host identity.")]))
    defer { session.dispose() }
    try await session.prompt("one")
    try await session.setModel(cc1Model("faux-2", name: "Two"))
    try await session.prompt("two")
    let systems = manager.buildSessionProjection().messages.compactMap(\.transcriptSystemMessage)
    #expect(systems.count == 1)
    #expect(systems.first?.sections?.entries.map(\.name) == ["preamble", "tools", "rules", "docs", "model", "cwd"])
    #expect(systems.first?.sections?["model"] == "<model>\nHost identity.\n</model>")
}

@Test(.timeLimit(.minutes(1))) func cc1ResumeAddsModelWithoutRewritingOldHead() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cc1-old-head-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let manager = SessionManager.create(directory.path, directory.path)
    let file = try #require(manager.newSession(NewSessionOptions(id: "cc1-old-head")))
    let options = BuildSystemPromptOptions(selectedToolNames: [], cwd: directory.path)
    let head = AgentMessage.system(try buildSystemPromptState(options))
    manager.appendMessage(head)
    manager.appendMessage(.user(UserMessage(content: .text("old request"))))

    let reopened = try SessionManager.open(file)
    let requests = LockedState<[TranscriptContext]>([])
    let session = c2Session(reopened, requests: requests, model: cc1Model("faux-1", name: "One"))
    defer { session.dispose() }
    #expect(reopened.buildSessionProjection().messages.compactMap(\.transcriptSystemMessage).count == 1)
    try await session.prompt("next request")

    let replay = reopened.buildSessionProjection().messages
    let systems = replay.compactMap(\.transcriptSystemMessage)
    #expect(systems.count == 2)
    let savedHead = try #require(systems.first)
    #expect(encodeAgentMessageJSON(.system(savedHead)).serialized() == encodeAgentMessageJSON(head).serialized())
    #expect(systems.last?.sections == SystemPromptSections([("model",
        "<model>\nYou are powered by the model One (id: faux-1, provider: openai).\n</model>")]))
    #expect(getCurrentSystemMessage(replay)?.sections?.entries.suffix(2).map(\.name) == ["cwd", "model"])
    let reloaded = try SessionManager.open(file)
    #expect(getCurrentSystemPrompt(reloaded.buildSessionProjection().messages) == getCurrentSystemPrompt(replay))
    let request = try #require(requests.withLock { $0.first })
    #expect(getCurrentSystemPrompt(request.messages) == getCurrentSystemPrompt(replay))
}

@Test(.timeLimit(.minutes(1))) func c2ProviderUsesCanonicalProjectionAfterDirectAgentMutation() async throws {
    let manager = SessionManager.inMemory()
    let requests = LockedState<[TranscriptContext]>([])
    let session = c2Session(manager, requests: requests)
    defer { session.dispose() }
    try await session.prompt("original")
    let user = try #require(manager.getEntries().first { entry in
        if case .message(let value) = entry { return value.message.role == "user" }
        return false
    })
    _ = try manager.appendContextEdit(user.id, .text("canonical"))
    session.agent.messages = [.user(UserMessage(content: .text("corrupt")))]
    try await session.prompt("second")
    let recorded = requests.withLock { $0 }
    #expect(recorded.count == 2)
    let text = recorded[1].messages.compactMap { message -> String? in
        if case .user(let user) = message, case .text(let value) = user.content { return value }
        return nil
    }
    #expect(text.contains("canonical"))
    #expect(!text.contains("corrupt"))
}

@Test func c2SectionDiffPreservesPrefixAndRemovesCustomSection() throws {
    let base = BuildSystemPromptOptions(cwd: "/tmp", contextFiles: [], skills: [],
        sections: SystemPromptSections([("plan_mode", "Plan only")]))
    let first = try buildSystemPromptSections(base)
    var second = base
    second.sections = SystemPromptSections([("plan_mode", "Execute")])
    let changed = diffSystemPromptSections(first, try buildSystemPromptSections(second))
    #expect(changed?.entries.map(\.name) == ["plan_mode"])
    #expect(changed?["plan_mode"] == "<plan_mode>\nExecute\n</plan_mode>")
    let removed = diffSystemPromptSections(first, try buildSystemPromptSections(BuildSystemPromptOptions(cwd: "/tmp", contextFiles: [], skills: [])))
    #expect(removed?.entries.first?.name == "plan_mode")
    #expect(removed?.entries.first?.value == nil)
    let unchangedPrefix = try buildSystemPromptSections(second).entries.prefix(5).map(\.value)
    #expect(first.entries.prefix(5).map(\.value) == unchangedPrefix)
}

@Test(.timeLimit(.minutes(1))) func c2ForcedPromptIsOnlyAtProviderHead() async throws {
    let manager = SessionManager.inMemory()
    let requests = LockedState<[TranscriptContext]>([])
    let count = LockedState(0)
    let handler: HookHandler = { _, _ in
        let turn = count.withLock { value -> Int in value += 1; return value }
        return turn == 2 ? BeforeAgentStartEventResult(systemPrompt: "Exact forced prompt") : nil
    }
    let hook = LoadedHook(path: "c2", resolvedPath: "c2", handlers: ["before_agent_start": [handler]])
    let session = c2Session(manager, requests: requests, hooks: [hook])
    defer { session.dispose() }
    try await session.prompt("one")
    try await session.prompt("two")
    try await session.prompt("three")
    let recorded = requests.withLock { $0 }
    #expect(recorded.count == 3)
    #expect(getCurrentSystemPrompt(recorded[1].messages) == "Exact forced prompt")
    #expect(getCurrentSystemPrompt(recorded[2].messages) != "Exact forced prompt")
    #expect(!manager.buildSessionProjection().messages.contains { message in
        if case .system(let system) = message { return getSystemMessageText(system).contains("Exact forced prompt") }
        return false
    })
}

@Test(.timeLimit(.minutes(1))) func c2ToolRemovalReplaysAcrossBranchAndKeepsRequestPrefix() async throws {
    let manager = SessionManager.inMemory()
    let requests = LockedState<[TranscriptContext]>([])
    let model = getModel(provider: .anthropic, modelId: "claude-fable-5")
    #expect(model.compat?.supportsMidConvoSystemMessages == true)
    let session = c2Session(manager, requests: requests, tools: [c2Tool()], model: model)
    defer { session.dispose() }
    try await session.prompt("first")
    let firstAssistant = try #require(manager.getEntries().first { entry in
        if case .message(let value) = entry { return value.message.role == "assistant" }
        return false
    })
    session.setActiveToolsByName([])
    try await session.prompt("second")
    let systems = manager.buildSessionProjection().messages.compactMap(\.transcriptSystemMessage)
    #expect(systems.count == 2)
    #expect(systems[1].toolsRemoved?.map(\.name) == ["read"])
    #expect(systems[1].sections?.entries.map(\.name) == ["tools", "rules"])
    let contexts = requests.withLock { $0 }
    guard case .system(let initial)? = contexts[0].messages.first,
          case .system(let cached)? = contexts[1].messages.first else {
        Issue.record("Expected provider system heads"); return
    }
    #expect(encodeAgentMessageJSON(.system(initial)).serialized() == encodeAgentMessageJSON(.system(cached)).serialized())
    let result = await session.navigateTree(firstAssistant.id)
    #expect(!result.cancelled)
    #expect(session.getActiveToolNames() == ["read"])
    #expect(getCurrentTools(manager.buildSessionProjection().messages).map(\.name) == ["read"])
}

@Test func c2AddingSkillOnlyPatchesSkillsSection() throws {
    let skill = Skill(name: "new", description: "New skill", filePath: "/tmp/new/SKILL.md", baseDir: "/tmp/new", source: "test")
    let original = try buildSystemPromptSections(BuildSystemPromptOptions(cwd: "/tmp", contextFiles: [], skills: []))
    let added = try buildSystemPromptSections(BuildSystemPromptOptions(cwd: "/tmp", contextFiles: [], skills: [skill]))
    let patch = diffSystemPromptSections(original, added)
    #expect(patch?.entries.map(\.name) == ["skills"])
    #expect(patch?["skills"]?.contains("<name>new</name>") == true)
    #expect(isValidSystemPromptSectionName("plan_mode"))
    #expect(!isValidSystemPromptSectionName("preamble"))
    #expect(!isValidSystemPromptSectionName("Bad Name"))
}

@Test func c2StructuredPromptRendersExactSectionOrder() throws {
    let options = BuildSystemPromptOptions(customPrompt: "Exact preamble", selectedToolNames: ["custom"],
        appendSystemPrompt: "Extra", cwd: "C:\\work", contextFiles: [ContextFile(path: "/tmp/AGENTS.md", content: "Rules")],
        skills: [], toolSnippets: ["custom": "Do custom work"],
        sections: SystemPromptSections([("zeta", "Z"), ("alpha", "A")]))
    let sections = try buildSystemPromptSections(options)
    #expect(sections.entries.map(\.name) == ["preamble", "addendum", "project_context", "cwd", "zeta", "alpha"])
    #expect(sections["preamble"] == "Exact preamble")
    #expect(sections["cwd"] == "<cwd>\nC:/work\n</cwd>")
    #expect(try buildSystemPrompt(options) == sections.entries.compactMap(\.value).joined(separator: "\n\n"))
    #expect(try buildSystemPrompt(BuildSystemPromptOptions(cwd: "/tmp", forceSystemPrompt: "forced")) == "forced")
}

@Test func c2InvalidCustomSectionNameThrows() {
    for name in ["preamble", "Bad Name", "1first", "éclair"] {
        let options = BuildSystemPromptOptions(cwd: "/tmp", contextFiles: [], skills: [],
            sections: SystemPromptSections([(name, "invalid")]))
        do {
            _ = try buildSystemPromptSections(options)
            Issue.record("Expected an invalid section name error for \(name)")
        } catch let error as SystemPromptError {
            #expect(error == .invalidSectionName(name))
            #expect(error.localizedDescription == "Invalid system prompt section name: \(name)")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}

@Test(.timeLimit(.minutes(1))) func c2TreeNavigationWaitsForActiveCompaction() async throws {
    let manager = SessionManager.inMemory()
    let requests = LockedState<[TranscriptContext]>([])
    let started = LockedState(false)
    let released = LockedState(false)
    let handler: HookHandler = { event, _ in
        guard let event = event as? SessionBeforeCompactEvent else { return nil }
        started.withLock { $0 = true }
        while !released.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(1)) }
        return SessionBeforeCompactResult(compaction: CompactionResult(summary: "short",
            firstKeptEntryId: event.preparation.firstKeptEntryId,
            tokensBefore: event.preparation.tokensBefore))
    }
    let hook = LoadedHook(path: "c2-compact", resolvedPath: "c2-compact", handlers: ["session_before_compact": [handler]])
    var settings = Settings()
    settings.compaction = CompactionSettingsOverrides(enabled: true, reserveTokens: 100, keepRecentTokens: 1)
    let session = c2Session(manager, requests: requests, hooks: [hook], settings: settings)
    defer { session.dispose() }
    try await session.prompt("first")
    try await session.prompt("second")
    let target = try #require(manager.getEntries().first { entry in
        if case .message(let value) = entry { return value.message.role == "assistant" }
        return false
    })
    let originalLeaf = manager.getLeafId()
    let task = Task { try await session.compact() }
    let deadline = Date().addingTimeInterval(5)
    while !started.withLock({ $0 }) && Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
    #expect(started.withLock { $0 })
    let navigation = await session.navigateTree(target.id)
    #expect(navigation.cancelled)
    #expect(manager.getLeafId() == originalLeaf)
    released.withLock { $0 = true }
    _ = try await task.value
}

@Test(.timeLimit(.minutes(1))) func c2LegacyBeforeStartAppendIsRemovedOnNextRun() async throws {
    let manager = SessionManager.inMemory()
    let requests = LockedState<[TranscriptContext]>([])
    let count = LockedState(0)
    let handler: HookHandler = { _, _ in
        let turn = count.withLock { value -> Int in value += 1; return value }
        return turn == 1 ? BeforeAgentStartEventResult(systemPromptAppend: "Temporary rule") : nil
    }
    let hook = LoadedHook(path: "c2-append", resolvedPath: "c2-append", handlers: ["before_agent_start": [handler]])
    let session = c2Session(manager, requests: requests, hooks: [hook])
    defer { session.dispose() }
    try await session.prompt("first")
    try await session.prompt("second")
    let recorded = requests.withLock { $0 }
    #expect(getCurrentSystemPrompt(recorded[0].messages).contains("Temporary rule"))
    #expect(!getCurrentSystemPrompt(recorded[1].messages).contains("Temporary rule"))
    let systems = manager.buildSessionProjection().messages.compactMap(\.transcriptSystemMessage)
    #expect(systems.last?.sections?.entries.contains { $0.name == "addendum" && $0.value == nil } == true)
}

@Test(.timeLimit(.minutes(1))) func c2ResumedSessionReplaysHeadWithoutDuplicate() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("c2-resume-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let manager = SessionManager.create(directory.path, directory.path)
    let file = try #require(manager.newSession(NewSessionOptions(id: "c2-resume")))
    let firstRequests = LockedState<[TranscriptContext]>([])
    let first = c2Session(manager, requests: firstRequests, tools: [c2Tool()])
    try await first.prompt("first")
    first.dispose()
    let firstHead = try #require(manager.buildSessionProjection().messages.first?.transcriptSystemMessage)

    let reopened = try SessionManager.open(file)
    let nextRequests = LockedState<[TranscriptContext]>([])
    let resumed = c2Session(reopened, requests: nextRequests, tools: [c2Tool()])
    defer { resumed.dispose() }
    #expect(resumed.getActiveToolNames() == ["read"])
    try await resumed.prompt("second")
    let systems = reopened.getEntries().filter { entry in
        if case .message(let value) = entry { return value.message.role == "system" }
        return false
    }
    #expect(systems.count == 1)
    guard case .system(let requestHead)? = nextRequests.withLock({ $0.first?.messages.first }) else {
        Issue.record("Expected resumed request head"); return
    }
    #expect(encodeAgentMessageJSON(.system(requestHead)).serialized() == encodeAgentMessageJSON(.system(firstHead)).serialized())
}

@Test(.timeLimit(.minutes(1))) func c2LegacySessionAddsPromptAtFirstNewRequest() async throws {
    let manager = SessionManager.inMemory()
    manager.appendMessage(.user(UserMessage(content: .text("legacy"))))
    let requests = LockedState<[TranscriptContext]>([])
    let session = c2Session(manager, requests: requests)
    defer { session.dispose() }
    #expect(manager.buildSessionProjection().messages.map(\.role) == ["user"])
    try await session.prompt("new")
    #expect(manager.buildSessionProjection().messages.map(\.role).prefix(3) == ["user", "system", "user"])
    #expect(requests.withLock { $0.first?.messages.contains { $0.role == "system" } } == true)
}

@Test func c2OversizedTrailingToolResultKeepsLatestValidCut() throws {
    let manager = SessionManager.inMemory()
    let model = getModel(provider: .openai, modelId: "gpt-4o-mini")
    func assistant(_ content: [ContentBlock], _ reason: StopReason = .stop) -> AgentMessage {
        .assistant(AssistantMessage(content: content, api: model.api, provider: model.provider, model: model.id,
            usage: Usage(input: 1, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: 2), stopReason: reason))
    }
    manager.appendMessage(.user(UserMessage(content: .text("old history"))))
    manager.appendMessage(assistant([.text(TextContent(text: "old answer"))]))
    manager.appendMessage(.user(UserMessage(content: .text("read large file"))))
    let callID = manager.appendMessage(assistant([.toolCall(ToolCall(id: "call-1", name: "read", arguments: [:]))], .toolUse))
    manager.appendMessage(.toolResult(ToolResultMessage(toolCallId: "call-1", toolName: "read",
        content: [.text(TextContent(text: String(repeating: "x", count: 8000)))], isError: false)))
    let path = manager.getBranch()
    let cut = findCutPoint(path, 0, path.count, 1000)
    #expect(cut.firstKeptEntryIndex == 3)
    #expect(cut.turnStartIndex == 2)
    #expect(cut.isSplitTurn)
    let preparation = try #require(prepareCompaction(path, CompactionSettings(enabled: true, reserveTokens: 0, keepRecentTokens: 1000)))
    #expect(preparation.firstKeptEntryId == callID)
}

private final class C2SkillLoader: ResourceLoader {
    private let skills = LockedState<[Skill]>([])
    func add(_ skill: Skill) { skills.withLock { $0.append(skill) } }
    func getExtensions() -> ExtensionsResult { ExtensionsResult(paths: [], diagnostics: []) }
    func getSkills() -> (skills: [Skill], diagnostics: [ResourceDiagnostic]) { (skills.withLock { $0 }, []) }
    func getPrompts() -> (prompts: [PromptTemplate], diagnostics: [ResourceDiagnostic]) { ([], []) }
    func getThemes() -> (themes: [HookThemeInfo], diagnostics: [ResourceDiagnostic]) { ([], []) }
    func getAgentsFiles() -> [ContextFile] { [] }
    func getSystemPrompt() -> String? { nil }
    func getAppendSystemPrompt() -> [String] { [] }
    func getPathMetadata() -> [String: PathMetadata] { [:] }
    func extendResources(_ paths: ResourceExtensionPaths) {}
    func reload() async {}
}

@Test(.timeLimit(.minutes(1))) func c2AddingSkillPersistsOnlySkillsPatch() async throws {
    let manager = SessionManager.inMemory()
    let requests = LockedState<[TranscriptContext]>([])
    let loader = C2SkillLoader()
    let session = c2Session(manager, requests: requests, tools: [c2Tool()], loader: loader)
    defer { session.dispose() }
    try await session.prompt("before")
    loader.add(Skill(name: "new", description: "New skill", filePath: "/tmp/new/SKILL.md", baseDir: "/tmp/new", source: "test"))
    await session.reload()
    try await session.prompt("after")
    let systems = manager.buildSessionProjection().messages.compactMap(\.transcriptSystemMessage)
    #expect(systems.count == 2)
    #expect(systems[1].sections?.entries.map(\.name) == ["skills"])
    #expect(systems[1].sections?["skills"]?.contains("<name>new</name>") == true)
}
