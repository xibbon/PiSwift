import Foundation
import Testing
import PiSwiftAI
import PiSwiftAgent
import class PiSwiftCodemodeDiscovery.DiscoverySchema
@testable import PiSwiftCodingAgent

private let v104ReadGuideline = "Use read to examine files instead of cat or sed."

private func v104HiddenPrompt(_ hidden: [String]) throws -> String {
    try buildSystemPrompt(.init(selectedToolNames: ["read", "bash", "run"], contextFiles: [],
        skills: [Skill(name: "sample", description: "Sample skill", filePath: "/skills/sample/SKILL.md",
                       baseDir: "/skills/sample", source: "test")],
        toolSnippets: ["read": "Read files", "bash": "Run commands", "run": "Run a task"],
        toolGuidelines: ["read": ["Use read for files."], "run": ["Prefer run."]], hiddenTools: hidden))
}

// v1.0.4 #10343: system-prompt.test.ts, hidden tools.
@Test func codemodeV104HiddenToolsLeaveListAndRules() throws {
    let prompt = try v104HiddenPrompt(["read", "bash"])
    #expect(prompt.contains("<tools>\n- run: Run a task\n"))
    #expect(!prompt.contains("- read: "))
    #expect(!prompt.contains("Use read for files."))
    #expect(!prompt.contains("Use bash for file operations"))
    #expect(prompt.contains("- Prefer run."))
}

// v1.0.4 #10343: system-prompt.test.ts, hidden reader skills hint.
@Test func codemodeV104SkillsNameOnlyDeclaredReaders() throws {
    #expect(try v104HiddenPrompt(["read", "bash"]).contains("\nLoad a skill's file when the task matches its description."))
    #expect(try v104HiddenPrompt(["read"]).contains("Use bash to load a skill's file"))
    #expect(try v104HiddenPrompt([]).contains("Use the read tool to load a skill's file"))
    let noReader = try buildSystemPrompt(.init(selectedToolNames: ["run"], contextFiles: [],
        skills: [Skill(name: "sample", description: "Sample skill", filePath: "/skills/sample/SKILL.md",
                       baseDir: "/skills/sample", source: "test")]))
    #expect(!noReader.contains("<available_skills>"))
    #expect(BuildSystemPromptOptions(hiddenTools: ["read", "bash"]).hiddenTools == ["bash", "read"])
}

private func v104PromptTool(_ name: String, description: String = "Tool description") -> AgentTool {
    AgentTool(label: name, name: name, description: description, parameters: [:]) { _, _, _, _ in
        AgentToolResult(content: [])
    }
}

// v1.0.4 #10343: toCodemodeDeclaration trims and drops blanks, but keeps duplicates.
@Test func codemodeV104DeclarationsCarryGuidelines() {
    let tool = v104PromptTool("sample", description: "  Tool description \n")
    let guidelines = ["  Use sample. \n", "  ", "Use sample.", "\n Keep output short.\t"]
    let declaration = CodemodeDeclaration(tool: tool, guidelines: guidelines)
    #expect(declaration.description == "Tool description\n\n- Use sample.\n- Use sample.\n- Keep output short.")
    #expect(CodemodeDeclaration(tool: tool).description == tool.description)
    #expect(CodemodeDeclaration(tool: tool, guidelines: ["\n", " "]).description == tool.description)
    let description = createCodemodeDescription([tool], options: .init(inlineBudget: nil,
        guidelines: ["sample": guidelines]))
    #expect(description.contains("- Use sample.\n- Use sample.\n- Keep output short."))
    #expect(createCodemodeDescription([tool], options: .init(inlineBudget: nil, guidelines: ["sample": [" "]])) ==
            createCodemodeDescription([tool], options: .init(inlineBudget: nil)))
    #expect(!createCodemodeDescription([tool], options: .init(inlineBudget: 0, guidelines: ["sample": guidelines])).contains("### `sample`"))
}

// v1.0.4 #10343: prepareCodemodeLoadout asks only for listed tools' guidelines.
@Test func codemodeV104LoadoutReadsListedGuidelinesOnly() {
    let direct = v104PromptTool("direct")
    let code = v104PromptTool("code")
    let deferred = v104PromptTool("deferred")
    let codemode = v104PromptTool("codemode")
    let requested = LockedState<[String]>([])
    let loadout = ToolLoadout(declared: [direct, codemode], callable: [direct, code, deferred, codemode],
        registered: [direct, code, deferred, codemode],
        getExposure: { $0 == "code" ? .codemode : $0 == "deferred" ? .deferred : .direct },
        getNamespace: { _ in nil }, getPromptGuidelines: { name in
            requested.withLock { $0.append(name) }
            return ["Use \(name)."]
        })
    let changes = prepareCodemodeLoadout(loadout)
    // v1.9.0 tool.ts:167–190,210–229. The prompt hook reads the guidelines.
    #expect(requested.withLock { $0.isEmpty })
    #expect(changes.descriptions?["codemode"] == nil)
    let infos = [direct, code, deferred].map {
        ToolInfo(name: $0.name, description: $0.description,
                 promptGuidelines: ["Use \($0.name)."], exposure: loadout.getExposure($0.name))
    }
    let section = createCodemodeSection(infos, active: ["direct"], mode: .on, budget: 3000) ?? ""
    #expect(section.contains("- Use code."))
    #expect(!section.contains("- Use deferred."))
    #expect(!section.contains("- Use direct."))
    #expect(ToolLoadout(declared: [], callable: [], registered: [], getExposure: { _ in .direct },
                       getNamespace: { _ in nil }).getPromptGuidelines("missing").isEmpty)
}

private func v104PromptResponse(_ model: Model, script: String?, toolName: String = "codemode",
                                arguments: [String: AnyCodable] = [:]) -> AssistantMessageEventStream {
    let stream = AssistantMessageEventStream()
    let content: [ContentBlock] = script.map {
        [.toolCall(ToolCall(id: "guidelines", name: toolName, arguments: toolName == "codemode" ? ["code": AnyCodable($0)] : arguments))]
    } ?? [.text(TextContent(text: "done"))]
    let message = AssistantMessage(content: content, api: model.api, provider: model.provider, model: model.id,
        usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
        stopReason: script == nil ? .stop : .toolUse)
    stream.push(.done(reason: message.stopReason, message: message))
    stream.end(message)
    return stream
}

// v1.9.0 agent-session-codemode.test.ts:344, “lists hidden direct tools with their guidelines whatever the budget, and shows them through api()”.
@Test(.timeLimit(.minutes(1))) func codemodeV104SessionDescribesUnlistedBuiltInGuidelines() async throws {
    let model = getModel(provider: .openai, modelId: "gpt-4o-mini")
    let auth = AuthStorage(":memory:")
    auth.setRuntimeApiKey(model.provider, "test")
    let settings = SettingsManager.inMemory()
    settings.setCodemodeMode(.only)
    settings.setCodemodeInlineBudget(0)
    // C1 U3: SDK tool-list validation now throws.
    let created = try await createAgentSession(CreateAgentSessionOptions(authStorage: auth, model: model,
        offline: true, toolNames: ["read", "codemode"], resourceLoader: TestResourceLoader(),
        inlineExtensions: [createCodemodeExtension()], sessionManager: .inMemory(), settingsManager: settings))
    let session = created.session
    defer { session.dispose() }
    #expect(session.agent.tools.first { $0.name == "codemode" }?.description.contains("### `read`") == false)
    #expect(session.getAllTools().first { $0.name == "read" }?.promptGuidelines == [v104ReadGuideline])
    #expect(session.getCurrentSystemPromptOptions().hiddenTools == ["read"])
    let requests = LockedState<[TranscriptContext]>([])
    let count = LockedState(0)
    session.agent.streamFn = { model, context, _ in
        requests.withLock { $0.append(context) }
        let current = count.withLock { $0 += 1; return $0 }
        return v104PromptResponse(model, script: current == 1 ? "text(await describeTool('read')); text(await searchTools('read')); text(ALL_TOOLS); text(await api('read'));" : nil)
    }
    try await session.prompt("go")
    let result = try #require(session.messages.compactMap { message -> ToolResultMessage? in
        if case .toolResult(let result) = message, result.toolName == "codemode" { return result }
        return nil
    }.last)
    #expect(!result.isError)
    let text = result.content.compactMap { if case .text(let block) = $0 { return block.text }; return nil }
    // Upstream v1.1.0: adjacent text() output joins in one content block.
    // v1.9.0 agent-session-codemode.test.ts:344–359.
    let output = text.joined(separator: "\n")
    #expect(output.components(separatedBy: "- " + v104ReadGuideline).count - 1 == 4)
    #expect(output.contains("// - " + v104ReadGuideline))
    let request = try #require(requests.withLock { $0.first })
    let section = try #require(getCurrentSystemMessage(request.messages)?.sections?["codemode"])
    #expect(section.contains("### `read`"))
    #expect(section.contains("- " + v104ReadGuideline))
    let rest = getCurrentSystemPrompt(request.messages).replacingOccurrences(of: section, with: "")
    #expect(!rest.contains(v104ReadGuideline))
}

// v1.0.4 #10343: getAllTools reports rules for every registered built-in tool.
// C1 U3: propagate the SDK error; authorized follow-up test edit.
@Test func codemodeV104AllToolsReportBuiltInGuidelines() async throws {
    let auth = AuthStorage(":memory:")
    // C1 U3: SDK tool-list validation now throws.
    let created = try await createAgentSession(CreateAgentSessionOptions(authStorage: auth,
        model: getModel(provider: .openai, modelId: "gpt-4o-mini"), offline: true,
        toolNames: ["read", "bash", "edit", "write"], resourceLoader: TestResourceLoader(),
        sessionManager: .inMemory(), settingsManager: .inMemory()))
    let session = created.session
    defer { session.dispose() }
    #expect(session.getAllTools().first { $0.name == "read" }?.promptGuidelines == [v104ReadGuideline])
    #expect(session.getAllTools().first { $0.name == "bash" }?.promptGuidelines ==
            ["You can inspect PI_* environment variables for current model and session details."])
    #expect(session.getAllTools().first { $0.name == "write" }?.promptGuidelines ==
            ["Use write only for new files or complete rewrites."])
    // v1.5.2 C-SESS 705d047cb, core/tools/edit.ts:41-45: edit now has two guidelines.
    #expect(session.getAllTools().first { $0.name == "edit" }?.promptGuidelines?.count == 2)
}

// v1.0.4 #10343: ToolLoadout guidelines use the normalized session snapshot.
@Test func codemodeV104SessionNormalizesGuidelineSnapshot() {
    let observed = LockedState<[String: [String]]>([:])
    let tool = v104PromptTool("sample")
    let definition = CustomTool(name: "sample", label: "sample", description: "Sample",
        execute: { _, _, _, _, _ in AgentToolResult(content: []) },
        promptGuidelines: ["  First. ", " ", "First.", "\nSecond.\n"],
        prepareLoadout: { loadout in
            observed.withLock { $0 = ["sample": loadout.getPromptGuidelines("sample"),
                                       "read": loadout.getPromptGuidelines("read"),
                                       "missing": loadout.getPromptGuidelines("missing")] }
            return nil
        })
    let agent = Agent(AgentOptions(initialState: AgentState(tools: [tool])))
    let read = v104PromptTool("read")
    let session = AgentSession(config: .init(agent: agent, sessionManager: .inMemory(), settingsManager: .inMemory(),
        resourceLoader: TestResourceLoader(),
        systemPromptOptions: .init(toolGuidelines: ["read": [" Override read. ", "Override read."]]),
        modelRegistry: ModelRegistry(AuthStorage(":memory:")),
        toolRegistry: ["sample": tool, "read": read], toolDefinitions: ["sample": definition]))
    defer { session.dispose() }
    session.setActiveToolsByName(["sample", "read"])
    #expect(observed.withLock { $0["sample"] } == ["First.", "Second."])
    #expect(observed.withLock { $0["read"] } == ["Override read."])
    #expect(observed.withLock { $0["missing"] } == [])
}

private func cc2Session(_ names: [String], mode: CodemodeMode = .on,
                        extensions: [InlineExtension]) async throws -> AgentSession {
    let model = getModel(provider: .openai, modelId: "gpt-4o-mini")
    let auth = AuthStorage(":memory:")
    auth.setRuntimeApiKey(model.provider, "test")
    let settings = SettingsManager.inMemory()
    settings.setCodemodeMode(mode)
    let session = try await createAgentSession(.init(authStorage: auth, model: model, offline: true,
        resourceLoader: TestResourceLoader(),
        inlineExtensions: [createCodemodeExtension()] + extensions,
        sessionManager: .inMemory(), settingsManager: settings)).session
    session.setActiveToolsByName(names)
    return session
}

private func cc2Tool(_ name: String, description: String = "Echo text back.\n\nSecond paragraph.",
                     exposure: ToolExposure = .direct, namespace: ToolNamespace? = nil) -> CustomTool {
    CustomTool(name: name, label: name, description: description, parameters: ["type": AnyCodable("object")],
               execute: { _, _, _, _, _ in AgentToolResult(content: []) }, exposure: exposure, namespace: namespace)
}

// v1.9.0 agent-session-codemode.test.ts:155–202.
@Test("presents callable tools per codemode.mode")
func cc2CallableToolsPerMode() async throws {
    let ext = InlineExtension(name: "stats") { api in
        try api.registerTool(cc2Tool("echo")).get()
        var stats = cc2Tool("stats", description: "Return structured stats")
        stats.outputSchema = ["type": AnyCodable("object"), "properties": AnyCodable([
            "files": ["type": "number"], "names": ["type": "array", "items": ["type": "string"]]
        ]), "required": AnyCodable(["files", "names"])]
        try api.registerTool(stats).get()
    }
    let session = try await cc2Session(["read", "echo", "stats", "codemode"], extensions: [ext])
    defer { session.dispose() }
    let requests = LockedState<[TranscriptContext]>([])
    session.agent.streamFn = { model, context, _ in
        requests.withLock { $0.append(context) }
        return v104PromptResponse(model, script: nil)
    }
    try await session.prompt("on")
    let on = getCurrentTools(try #require(requests.withLock { $0.last }).messages)
    #expect(on.first { $0.name == "stats" }?.description ==
        "Return structured stats\n\nCodemode: `tools.stats(args)` resolves to `{ files, names }`.")
    #expect(on.first { $0.name == "echo" }?.description == "Echo text back.\n\nSecond paragraph.")
    #expect(getCurrentSystemMessage(session.messages)?.sections?["codemode"] == nil)
    let fixed = try #require(on.first { $0.name == "codemode" }?.description)
    session.settingsManager.setCodemodeMode(.only)
    session.setActiveToolsByName(["read", "echo", "codemode"])
    try await session.prompt("only")
    let section = try #require(getCurrentSystemMessage(session.messages)?.sections?["codemode"])
    #expect(section.contains("### `echo`"))
    #expect(!section.contains("### `stats`"))
    #expect(section.contains("- " + v104ReadGuideline))
    let only = getCurrentTools(try #require(requests.withLock { $0.last }).messages)
    #expect(only.map(\.name) == ["codemode"])
    #expect(only.first?.description == fixed)
    session.setActiveToolsByName(["echo"])
    try await session.prompt("plain")
    #expect(getCurrentSystemMessage(session.messages)?.sections?["codemode"] == nil)
    #expect(getCurrentTools(session.messages).first?.description == "Echo text back.\n\nSecond paragraph.")
}

// v1.9.0 agent-session-codemode.test.ts:205.
@Test("keeps a direct tool activated during a run declared in mode only until the codemode section lists it")
func cc2MidRunActivation() async throws {
    let ext = InlineExtension(name: "activation") { api in
        try api.registerTool(cc2Tool("echo")).get()
        var activate = cc2Tool("activate", description: "Activate echo.", exposure: .modelOnly)
        activate.execute = { _, _, _, _, _ in
            api.setActiveTools(api.getActiveTools() + ["echo"])
            return AgentToolResult(content: [.text(TextContent(text: "ok"))])
        }
        try api.registerTool(activate).get()
    }
    let session = try await cc2Session(["activate", "codemode"], mode: .only, extensions: [ext])
    defer { session.dispose() }
    let requests = LockedState<[TranscriptContext]>([])
    session.agent.streamFn = { model, context, _ in
        let count = requests.withLock { $0.append(context); return $0.count }
        return v104PromptResponse(model, script: count == 1 ? "" : nil, toolName: "activate")
    }
    try await session.prompt("go")
    let during = try #require(requests.withLock { $0.last })
    #expect(getCurrentTools(during.messages).contains { $0.name == "echo" })
    #expect(getCurrentSystemMessage(during.messages)?.sections?["codemode"] == nil)
    try await session.prompt("next")
    #expect(getCurrentSystemMessage(session.messages)?.sections?["codemode"]?.contains("### `echo`") == true)
    let next = try #require(requests.withLock { $0.last })
    #expect(!getCurrentTools(next.messages).contains { $0.name == "echo" })
}

// v1.9.0 agent-session-codemode.test.ts:236. The section uses the default budget.
@Test("lists the namespaces of codemode and deferred tools, and names only the codemode tools")
func cc2DeferredNamespaceSection() async throws {
    let ext = InlineExtension(name: "notes") { api in
        try api.registerTool(cc2Tool("note_add", exposure: .codemode)).get()
        try api.registerTool(cc2Tool("note_find", exposure: .deferred,
            namespace: .init(name: "notes", description: "Shared notes"))).get()
    }
    let session = try await cc2Session(["codemode"], extensions: [ext])
    defer { session.dispose() }
    session.agent.streamFn = { model, _, _ in v104PromptResponse(model, script: nil) }
    try await session.prompt("go")
    #expect(getCurrentSystemMessage(session.messages)?.sections?["codemode"] == """
        <codemode>
        Tools scripts can call: note_add
        Namespaces of tools scripts can call; a namespace is not a tool, api("<namespace>") shows its tools:
        - notes: Shared notes
        </codemode>
        """)
}

@Test func cc2ReplacementCodemodeWritesNoSection() async throws {
    let ext = InlineExtension(name: "replacement") { api in
        try api.registerTool(cc2Tool("codemode", description: "Replacement")).get()
        try api.registerTool(cc2Tool("note_add", exposure: .codemode)).get()
    }
    let session = try await cc2Session(["codemode"], extensions: [ext])
    defer { session.dispose() }
    session.agent.streamFn = { model, _, _ in v104PromptResponse(model, script: nil) }
    try await session.prompt("go")
    #expect(getCurrentTools(session.messages).first { $0.name == "codemode" }?.description == "Replacement")
    #expect(getCurrentSystemMessage(session.messages)?.sections?["codemode"] == nil)
}

// v1.9.0 tool.ts:162–165. Loading a deferred tool changes the declarations during a run.
@Test func cc2ToolSearchKeepsThePromptSnapshot() async throws {
    let notes = InlineExtension(name: "notes") { api in
        try api.registerTool(cc2Tool("note_find", description: "Find notes.", exposure: .deferred,
                                     namespace: .init(name: "notes"))).get()
    }
    let session = try await cc2Session(["codemode", "tool_search"], mode: .only,
                                       extensions: [createToolSearchExtension(), notes])
    defer { session.dispose() }
    let requests = LockedState<[TranscriptContext]>([])
    session.agent.streamFn = { model, context, _ in
        let count = requests.withLock { $0.append(context); return $0.count }
        return v104PromptResponse(model, script: count == 1 ? "" : nil,
                                  toolName: "tool_search", arguments: ["query": AnyCodable("notes")])
    }
    try await session.prompt("go")
    let turns = requests.withLock { $0 }
    try #require(turns.count == 2)
    #expect(!getCurrentTools(turns[0].messages).contains { $0.name == "note_find" })
    #expect(getCurrentTools(turns[1].messages).contains { $0.name == "note_find" })
    let writes = turns[1].messages.compactMap { $0.transcriptSystemMessage?.sections?["codemode"] }
    #expect(writes == ["""
        <codemode>
        Namespaces of tools scripts can call; a namespace is not a tool, api("<namespace>") shows its tools:
        - notes
        </codemode>
        """])
}

// MC1 §5 and v1.9.0 codemode/src/discovery.ts:621–641. Keep the same node through registration and execution.
@Test func cc2ApiRetainsSchemaOrderAndSharedContentIdentity() async throws {
    let item = DiscoverySchema(try .parse(#"{"title":"McpContent","type":"object","properties":{"text":{"type":"string"}}}"#))
    let content = DiscoverySchema(object: [("type", DiscoverySchema(.string("array"))), ("items", item)])
    let input = DiscoverySchema(try .parse(#"{"type":"object","properties":{"z":{"type":"string"},"a":{"type":"number"}}}"#))
    let tools = InlineExtension(name: "ordered") { api in
        for name in ["find", "add"] {
            var tool = cc2Tool(name, exposure: .codemode, namespace: .init(name: "notes"))
            tool.discoveryInputSchema = input
            tool.discoveryOutputSchema = DiscoverySchema(object: [
                ("type", DiscoverySchema(.string("object"))),
                ("properties", DiscoverySchema(object: [("content", content)])),
                ("required", DiscoverySchema(.array([.string("content")])))
            ])
            try api.registerTool(tool).get()
        }
    }
    let session = try await cc2Session(["codemode"], extensions: [tools])
    defer { session.dispose() }
    let count = LockedState(0)
    session.agent.streamFn = { model, _, _ in
        let turn = count.withLock { $0 += 1; return $0 }
        return v104PromptResponse(model, script: turn == 1 ? "return await api('notes')" : nil)
    }
    try await session.prompt("show tools")
    let result = try #require(session.messages.compactMap { message -> ToolResultMessage? in
        if case .toolResult(let result) = message { return result }
        return nil
    }.last)
    let text = result.content.compactMap { block -> String? in
        if case .text(let text) = block { return text.text }
        return nil
    }.joined()
    #expect(!result.isError)
    #expect(text.components(separatedBy: "type McpContent = ").count - 1 == 1)
    #expect(text.components(separatedBy: "content: McpContent[]").count - 1 == 2)
    #expect(text.components(separatedBy: "args: { z?: string; a?: number }").count - 1 == 2)
}
