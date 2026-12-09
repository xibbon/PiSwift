import Testing
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent

@Test(.timeLimit(.minutes(1))) func navigateToUserMessagePutsTextInEditor() async throws {
    guard API_KEY != nil else { return }

    let ctx = createTestSession(options: TestSessionOptions(systemPrompt: "You are a helpful assistant. Reply with just a few words."))
    defer { ctx.cleanup() }

    try await ctx.session.prompt("First message")
    await ctx.session.agent.waitForIdle()
    try await ctx.session.prompt("Second message")
    await ctx.session.agent.waitForIdle()

    let tree = ctx.session.sessionManager.getTree()
    #expect(tree.count == 1)

    let root = tree[0]
    let result = await ctx.session.navigateTree(root.entry.id, summarize: false)

    #expect(result.cancelled == false)
    #expect(result.editorText == "First message")
    #expect(ctx.session.sessionManager.getLeafId() == nil)
}

@Test(.timeLimit(.minutes(1))) func navigateToAssistantMessageNoEditorText() async throws {
    guard API_KEY != nil else { return }

    let ctx = createTestSession()
    defer { ctx.cleanup() }

    try await ctx.session.prompt("Hello")
    await ctx.session.agent.waitForIdle()

    let entries = ctx.session.sessionManager.getEntries()
    let assistantEntry = entries.first { entry in
        if case .message(let message) = entry, message.message.role == "assistant" {
            return true
        }
        return false
    }
    #expect(assistantEntry != nil)

    let result = await ctx.session.navigateTree(assistantEntry!.id, summarize: false)
    #expect(result.cancelled == false)
    #expect(result.editorText == nil)
    #expect(ctx.session.sessionManager.getLeafId() == assistantEntry!.id)
}

@Test(.timeLimit(.minutes(1))) func navigateCreatesBranchSummary() async throws {
    guard API_KEY != nil else { return }

    let ctx = createTestSession()
    defer { ctx.cleanup() }

    try await ctx.session.prompt("What is 2+2?")
    await ctx.session.agent.waitForIdle()
    try await ctx.session.prompt("What is 3+3?")
    await ctx.session.agent.waitForIdle()

    let tree = ctx.session.sessionManager.getTree()
    let root = tree[0]

    let result = await ctx.session.navigateTree(root.entry.id, summarize: true)

    #expect(result.cancelled == false)
    #expect(result.editorText == "What is 2+2?")
    #expect(result.summaryEntry != nil)
    #expect(result.summaryEntry?.summary.isEmpty == false)
    #expect(result.summaryEntry?.parentId == nil)
    #expect(ctx.session.sessionManager.getLeafId() == result.summaryEntry?.id)
}

@Test(.timeLimit(.minutes(1))) func summaryAttachesToParentWhenNavigatingNestedUserMessage() async throws {
    guard API_KEY != nil else { return }

    let ctx = createTestSession()
    defer { ctx.cleanup() }

    try await ctx.session.prompt("Message one")
    await ctx.session.agent.waitForIdle()
    try await ctx.session.prompt("Message two")
    await ctx.session.agent.waitForIdle()
    try await ctx.session.prompt("Message three")
    await ctx.session.agent.waitForIdle()

    let entries = ctx.session.sessionManager.getEntries()
    let userEntries = entries.filter { entry in
        if case .message(let message) = entry, message.message.role == "user" {
            return true
        }
        return false
    }
    #expect(userEntries.count == 3)

    let u2 = userEntries[1]
    let parent = entries.first { $0.id == u2.parentId }

    let result = await ctx.session.navigateTree(u2.id, summarize: true)
    #expect(result.cancelled == false)
    #expect(result.editorText == "Message two")
    #expect(result.summaryEntry?.parentId == parent?.id)

    if let parentId = parent?.id {
        let children = ctx.session.sessionManager.getChildren(parentId)
        let types = children.map { $0.type }.sorted()
        #expect(types.contains("branch_summary"))
        #expect(types.contains("message"))
    }
}

@Test(.timeLimit(.minutes(1))) func summaryAttachesToAssistantEntry() async throws {
    guard API_KEY != nil else { return }

    let ctx = createTestSession()
    defer { ctx.cleanup() }

    try await ctx.session.prompt("Hello")
    await ctx.session.agent.waitForIdle()
    try await ctx.session.prompt("Goodbye")
    await ctx.session.agent.waitForIdle()

    let entries = ctx.session.sessionManager.getEntries()
    let assistantEntries = entries.filter { entry in
        if case .message(let message) = entry, message.message.role == "assistant" {
            return true
        }
        return false
    }
    let a1 = assistantEntries.first
    #expect(a1 != nil)

    let result = await ctx.session.navigateTree(a1!.id, summarize: true)
    #expect(result.cancelled == false)
    #expect(result.editorText == nil)
    #expect(result.summaryEntry?.parentId == a1!.id)
    #expect(ctx.session.sessionManager.getLeafId() == result.summaryEntry?.id)
}

@Test(.timeLimit(.minutes(1))) func abortDuringSummarization() async throws {
    guard API_KEY != nil else { return }

    let ctx = createTestSession()
    defer { ctx.cleanup() }

    try await ctx.session.prompt("Tell me about something")
    await ctx.session.agent.waitForIdle()
    try await ctx.session.prompt("Continue")
    await ctx.session.agent.waitForIdle()

    let entriesBefore = ctx.session.sessionManager.getEntries()
    let leafBefore = ctx.session.sessionManager.getLeafId()

    let tree = ctx.session.sessionManager.getTree()
    let root = tree[0]

    let session = ctx.session
    let task = Task {
        await session.navigateTree(root.entry.id, summarize: true)
    }

    try? await Task.sleep(nanoseconds: 100_000_000)
    session.abortBranchSummary()

    let result = await task.value
    #expect(result.cancelled == true)
    #expect(result.aborted == true)
    #expect(result.summaryEntry == nil)

    let entriesAfter = ctx.session.sessionManager.getEntries()
    #expect(entriesAfter.count == entriesBefore.count)
    #expect(ctx.session.sessionManager.getLeafId() == leafBefore)
}

@Test(.timeLimit(.minutes(1))) func navigateWithoutSummarizeCreatesNoSummary() async throws {
    guard API_KEY != nil else { return }

    let ctx = createTestSession()
    defer { ctx.cleanup() }

    try await ctx.session.prompt("First")
    await ctx.session.agent.waitForIdle()
    try await ctx.session.prompt("Second")
    await ctx.session.agent.waitForIdle()

    let entriesBefore = ctx.session.sessionManager.getEntries().count
    let tree = ctx.session.sessionManager.getTree()

    _ = await ctx.session.navigateTree(tree[0].entry.id, summarize: false)

    let entriesAfter = ctx.session.sessionManager.getEntries().count
    #expect(entriesAfter == entriesBefore)
    let summaries = ctx.session.sessionManager.getEntries().filter { $0.type == "branch_summary" }
    #expect(summaries.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func navigateToSamePositionNoOp() async throws {
    guard API_KEY != nil else { return }

    let ctx = createTestSession()
    defer { ctx.cleanup() }

    try await ctx.session.prompt("Hello")
    await ctx.session.agent.waitForIdle()

    let leafBefore = ctx.session.sessionManager.getLeafId()
    let entriesBefore = ctx.session.sessionManager.getEntries().count

    if let leafBefore {
        let result = await ctx.session.navigateTree(leafBefore, summarize: false)
        #expect(result.cancelled == false)
        #expect(ctx.session.sessionManager.getLeafId() == leafBefore)
        #expect(ctx.session.sessionManager.getEntries().count == entriesBefore)
    }
}

@Test(.timeLimit(.minutes(1))) func navigationSupportsCustomInstructions() async throws {
    guard API_KEY != nil else { return }

    let ctx = createTestSession()
    defer { ctx.cleanup() }

    try await ctx.session.prompt("What is TypeScript?")
    await ctx.session.agent.waitForIdle()

    let tree = ctx.session.sessionManager.getTree()
    let result = await ctx.session.navigateTree(tree[0].entry.id, summarize: true, customInstructions: "Summarize in exactly 3 words.")

    #expect(result.summaryEntry != nil)
    if let summary = result.summaryEntry?.summary {
        #expect(summary.split(whereSeparator: { $0.isWhitespace }).count < 20)
    }
}

@Test(.timeLimit(.minutes(1))) func navigateAcrossBranchesSummarizesPreviousBranch() async throws {
    guard API_KEY != nil else { return }

    let ctx = createTestSession(options: TestSessionOptions(systemPrompt: "You are a helpful assistant. Reply with just a few words."))
    defer { ctx.cleanup() }

    try await ctx.session.prompt("Main branch start")
    await ctx.session.agent.waitForIdle()
    try await ctx.session.prompt("Main branch continue")
    await ctx.session.agent.waitForIdle()

    let entries = ctx.session.sessionManager.getEntries()
    let a1 = entries.first { entry in
        if case .message(let message) = entry, message.message.role == "assistant" {
            return true
        }
        return false
    }
    #expect(a1 != nil)

    if let a1 {
        try ctx.session.sessionManager.branch(a1.id)
        try await ctx.session.prompt("Branch path")
        await ctx.session.agent.waitForIdle()
    }

    let userEntries = entries.filter { entry in
        if case .message(let message) = entry, message.message.role == "user" {
            return true
        }
        return false
    }
    if userEntries.count > 1 {
        let u2 = userEntries[1]
        let result = await ctx.session.navigateTree(u2.id, summarize: true)
        #expect(result.cancelled == false)
        #expect(result.editorText == "Main branch continue")
        #expect(result.summaryEntry?.summary.isEmpty == false)
    }
}

@Suite("Tree navigation target and abandoned branch")
struct TreeNavigationRegressionTests {
    private let session: AgentSession
    private let manager: SessionManager
    private let preparations = LockedState<[TreePreparation]>([])
    private let requests = LockedState<[String]>([])
    private let request = "migrate the parser to streaming, keep the public API"

    init() {
        let manager = SessionManager.inMemory()
        let model = getModel(provider: .openai, modelId: "gpt-4o-mini")
        let auth = AuthStorage.inMemory([model.provider: .apiKey(ApiKeyCredential(key: "test"))])
        let registry = ModelRegistry(auth)
        let api = HookAPI()
        api.on("session_before_tree") { [preparations] (event: SessionBeforeTreeEvent, _: HookContext) in
            preparations.withLock { $0.append(event.preparation) }
            return nil
        }
        let hook = LoadedHook(path: "tree", resolvedPath: "tree", handlers: api.handlers, isExtension: true)
        let runner = HookRunner([hook], manager.getCwd(), manager, registry)
        let agent = Agent(AgentOptions(initialState: AgentState(systemPrompt: "Test", model: model),
            streamFn: { [requests] model, context, _ in
                requests.withLock { $0.append(serializeConversation(context.messages)) }
                let stream = AssistantMessageEventStream()
                let message = AssistantMessage(content: [.text(TextContent(text: "branch summary text"))],
                    api: model.api, provider: model.provider, model: model.id,
                    usage: Usage(input: 1, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: 2),
                    stopReason: .stop)
                stream.push(.done(reason: .stop, message: message))
                return stream
            }))
        self.manager = manager
        session = AgentSession(config: AgentSessionConfig(agent: agent, sessionManager: manager,
            settingsManager: .inMemory(), resourceLoader: TestResourceLoader(),
            hookRunner: runner, modelRegistry: registry))
    }

    private func checkSummary(target: String, newLeaf: String?, ancestor: String?, editor: String?,
                              abandoned: [String], conversation: [String]) async throws {
        let oldLeaf = manager.getLeafId()
        let result = try await session.navigateTreeChecked(target, summarize: true)
        #expect(!result.cancelled)
        #expect(result.editorText == editor)
        let summary = try #require(result.summaryEntry)
        #expect(summary.parentId == newLeaf)
        #expect(manager.getLeafId() == summary.id)

        let hooks = preparations.withLock { $0 }
        #expect(hooks.count == 1)
        let preparation = try #require(hooks.first)
        #expect(preparation.targetId == target)
        #expect(preparation.oldLeafId == oldLeaf)
        #expect(preparation.commonAncestorId == ancestor)
        #expect(preparation.entriesToSummarize.map(\.id) == abandoned)
        #expect(preparation.userWantsSummary)

        let prompts = requests.withLock { $0 }
        #expect(prompts.count == 1)
        let prompt = try #require(prompts.first)
        let transcript = conversation.joined(separator: "\n\n")
        #expect(prompt.contains("<conversation>\n\(transcript)\n</conversation>"))
    }

    enum EditableSelection: CaseIterable {
        case user, firstUser, custom, currentUser, currentCustom
    }

    @Test(arguments: EditableSelection.allCases)
    func selectedEditableMessage(_ selection: EditableSelection) async throws {
        defer { session.dispose() }
        var parent: String?
        if selection != .firstUser {
            manager.appendMessage(userMsg("hello"))
            parent = manager.appendMessage(assistantMsg("hi"))
        }
        let target: String
        if selection == .custom || selection == .currentCustom {
            target = manager.appendCustomMessage("note", .text(request), true)
        } else {
            target = manager.appendMessage(userMsg(request))
        }
        var abandoned = [target]
        var conversation = ["[User]: \(request)"]
        if selection != .currentUser && selection != .currentCustom {
            abandoned.append(manager.appendMessage(assistantMsg("Done.")))
            conversation.append("[Assistant]: Done.")
        }
        try await checkSummary(target: target, newLeaf: parent, ancestor: parent, editor: request,
                               abandoned: abandoned, conversation: conversation)
    }

    @Test func currentAssistantLeafIsUnchanged() async throws {
        defer { session.dispose() }
        manager.appendMessage(userMsg("hello"))
        let leaf = manager.appendMessage(assistantMsg("hi"))
        let result = try await session.navigateTreeChecked(leaf, summarize: true)
        #expect(!result.cancelled)
        #expect(result.editorText == nil)
        #expect(result.summaryEntry == nil)
        #expect(manager.getLeafId() == leaf)
        #expect(preparations.withLock { $0.isEmpty })
        #expect(requests.withLock { $0.isEmpty })
    }

    @Test(arguments: [true, false])
    func siblingBranch(selectUser: Bool) async throws {
        defer { session.dispose() }
        manager.appendMessage(userMsg("hello"))
        let common = manager.appendMessage(assistantMsg("hi"))
        let user = manager.appendMessage(userMsg(request))
        let reply = manager.appendMessage(assistantMsg("Done."))
        try manager.branch(common)
        let siblingUser = manager.appendMessage(userMsg("other prompt"))
        let siblingReply = manager.appendMessage(assistantMsg("other reply"))
        try manager.branch(reply)
        try await checkSummary(target: selectUser ? siblingUser : siblingReply,
                               newLeaf: selectUser ? common : siblingReply, ancestor: common,
                               editor: selectUser ? "other prompt" : nil, abandoned: [user, reply],
                               conversation: ["[User]: \(request)", "[Assistant]: Done."])
    }

    @Test func assistantAncestor() async throws {
        defer { session.dispose() }
        manager.appendMessage(userMsg("hello"))
        let target = manager.appendMessage(assistantMsg("kept reply"))
        let user = manager.appendMessage(userMsg(request))
        let reply = manager.appendMessage(assistantMsg("Done."))
        try await checkSummary(target: target, newLeaf: target, ancestor: target, editor: nil,
                               abandoned: [user, reply], conversation: ["[User]: \(request)", "[Assistant]: Done."])
    }

    @Test func editableChildOfCurrentLeafReturnsText() async throws {
        defer { session.dispose() }
        let parent = manager.appendMessage(assistantMsg("kept reply"))
        let target = manager.appendMessage(userMsg(request))
        try manager.branch(parent)
        let result = try await session.navigateTreeChecked(target, summarize: true)
        #expect(!result.cancelled)
        #expect(result.editorText == request)
        #expect(result.summaryEntry == nil)
        #expect(manager.getLeafId() == parent)
        let preparation = try #require(preparations.withLock { $0.first })
        #expect(preparation.targetId == target)
        #expect(preparation.commonAncestorId == parent)
        #expect(preparation.entriesToSummarize.isEmpty)
        #expect(requests.withLock { $0.isEmpty })
    }
}

@Test func resolvesTreeNavigationTargets() throws {
    let manager = SessionManager.inMemory()
    let blocks: [ContentBlock] = [.text(TextContent(text: "first")),
                                  .image(ImageContent(data: "AA==", mimeType: "image/png")),
                                  .text(TextContent(text: "second"))]
    let user = manager.appendMessage(.user(UserMessage(content: .blocks(blocks))))
    let reply = manager.appendMessage(assistantMsg("reply"))
    let custom = manager.appendCustomMessage("note", .blocks(blocks), false)
    let state = manager.appendThinkingLevelChange("low")

    func resolve(_ id: String) throws -> TreeNavigationTarget {
        let entry = try #require(manager.getEntry(id))
        return resolveTreeNavigationTarget(entry)
    }
    #expect(try resolve(user) == TreeNavigationTarget(newLeafId: nil, editorText: "firstsecond"))
    #expect(try resolve(reply) == TreeNavigationTarget(newLeafId: reply))
    #expect(try resolve(custom) == TreeNavigationTarget(newLeafId: reply, editorText: "firstsecond"))
    #expect(try resolve(state) == TreeNavigationTarget(newLeafId: state))
}
