import Foundation
import Testing
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodemodeDiscovery
@testable import PiSwiftCodingAgent

// v1.9.0 core/agent-session.ts:1605–1610. Include registered tools outside the active loadout.
@Test func cc2GetAllToolsReportsEffectiveOutputSchemas() async throws {
    let input = DiscoverySchema(try OrderedJSON.parse(#"{"type":"object","properties":{"z":{},"a":{}}}"#))
    let output = DiscoverySchema(try OrderedJSON.parse(#"{"type":"object","required":["answer"]}"#))
    let apiBox = LockedState<HookAPI?>(nil)
    let extensionFactory = InlineExtension(name: "schemas") { api in
        apiBox.withLock { $0 = api }
        try api.registerTool(CustomTool(name: "lookup", label: "Lookup", description: "Look up an answer",
            execute: { _, _, _, _, _ in AgentToolResult(content: []) }, defaultActive: false,
            discoveryInputSchema: input, discoveryOutputSchema: output)).get()
    }
    let result = try await createAgentSession(CreateAgentSessionOptions(
        cwd: "/tmp", agentDir: "/tmp/schemas-\(UUID().uuidString)", authStorage: .inMemory(),
        model: sonnet45TestModel, offline: true, resourceLoader: TestResourceLoader(), hooks: [],
        inlineExtensions: [extensionFactory], sessionManager: .inMemory(), settingsManager: .inMemory()))
    defer { result.session.dispose() }

    let api = try #require(apiBox.withLock { $0 })
    let tools = api.getAllTools()
    let builtin = try #require(tools.first { $0.name == "bash" })
    let textTool = try #require(tools.first { $0.name == "write" })
    let lookup = try #require(tools.first { $0.name == "lookup" })
    #expect(builtin.outputSchema == createBashTool(cwd: "/tmp").outputSchema)
    #expect(builtin.outputSchema?["type"] == AnyCodable("object"))
    #expect(textTool.outputSchema == nil)
    #expect(!api.getActiveTools().contains("lookup"))
    #expect(lookup.outputSchema == ["type": AnyCodable("object"), "required": AnyCodable(["answer"])])
    #expect(lookup.discoveryInputSchema === input)
    #expect(lookup.discoveryOutputSchema === output)

    let replacement = ["type": AnyCodable("number")]
    try api.registerTool(CustomTool(name: "bash", label: "Replacement", description: "Return a number",
        parameters: ["type": AnyCodable("object")], execute: { _, _, _, _, _ in AgentToolResult(content: []) }, outputSchema: replacement)).get()
    let installed = try #require(api.getAllTools().first { $0.name == "bash" })
    #expect(installed.outputSchema == replacement)
}

// v1.9.0 core/extensions/runner.ts:1444–1472. Each handler sees the edits for this run.
@Test(.timeLimit(.minutes(1))) func cc2LaterHandlerSeesSectionWritesAndRemovalsForThisRun() async throws {
    let base = SystemPromptSections([("original", "base value"), ("kept", "keep")])
    let first: HookHandler = { value, _ in
        let event = try #require(value as? BeforeAgentStartEvent)
        #expect(event.sections == base)
        guard case .user(let prompt, _) = event.payload, prompt == "first" else { return nil }
        return BeforeAgentStartEventResult(sections: ["codemode": "Script tools", "original": nil])
    }
    let second: HookHandler = { value, _ in
        let event = try #require(value as? BeforeAgentStartEvent)
        if case .user(let prompt, _) = event.payload, prompt == "first" {
            #expect(event.sections == SystemPromptSections([("kept", "keep"), ("codemode", "Script tools")]))
            return BeforeAgentStartEventResult(sections: ["later": event.sections["codemode"]])
        }
        #expect(event.sections == base)
        return nil
    }
    let manager = SessionManager.inMemory()
    let auth = AuthStorage(":memory:")
    auth.setRuntimeApiKey(sonnet45TestModel.provider, "test")
    let registry = ModelRegistry(auth)
    let hooks = [
        LoadedHook(path: "first", resolvedPath: "first", handlers: ["before_agent_start": [first]]),
        LoadedHook(path: "second", resolvedPath: "second", handlers: ["before_agent_start": [second]])
    ]
    let runner = HookRunner(hooks, manager.getCwd(), manager, registry)
    let agent = Agent(AgentOptions(initialState: AgentState(model: sonnet45TestModel), streamFn: { model, _, _ in
        let message = AssistantMessage(content: [.text(TextContent(text: "ok"))], api: model.api,
            provider: model.provider, model: model.id, usage: Usage(input: 1, output: 1, cacheRead: 0,
                cacheWrite: 0, totalTokens: 2), stopReason: .stop)
        let stream = AssistantMessageEventStream()
        stream.push(.done(reason: .stop, message: message))
        stream.end(message)
        return stream
    }, getApiKey: { _ in "test" }))
    let session = AgentSession(config: AgentSessionConfig(agent: agent, sessionManager: manager,
        settingsManager: .inMemory(), resourceLoader: TestResourceLoader(),
        systemPromptOptions: BuildSystemPromptOptions(sections: base), hookRunner: runner, modelRegistry: registry))
    defer { session.dispose() }
    try await session.prompt("first")
    #expect(session.getCurrentSystemPromptOptions().sections?["later"] == "Script tools")
    try await session.prompt("second")
    #expect(session.getCurrentSystemPromptOptions().sections == base)
}
