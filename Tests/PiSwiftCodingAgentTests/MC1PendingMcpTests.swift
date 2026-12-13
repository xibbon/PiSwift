import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftMCP
import Testing
@testable import PiSwiftCodingAgent

/// One consumer. The timer only bounds a broken test.
struct MC1Signal: Sendable {
    private let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

    func fire() {
        pair.continuation.yield()
        pair.continuation.finish()
    }

    func wait() async throws {
        let timer = Task {
            try await Task.sleep(for: .seconds(8))
            pair.continuation.finish()
        }
        defer { timer.cancel() }
        for await _ in pair.stream { return }
        throw McpRuntimeError.connectionFailed("Test barrier expired")
    }
}

func mc1ObserveRunning(_ session: AgentSession, _ running: MC1Signal) -> @Sendable () -> Void {
    session.agent.subscribe { event, _ in
        guard case .toolExecutionUpdate(_, "codemode", _, let result) = event,
              let details = result.details?.value as? [String: Any],
              let calls = details["calls"] as? [[String: Any]],
              calls.first?["status"] as? String == "running" else { return }
        running.fire()
    }
}

private func result(_ session: AgentSession) throws -> ToolResultMessage {
    let results = session.messages.compactMap { message -> ToolResultMessage? in
        if case .toolResult(let result) = message, result.toolName == "codemode" { return result }
        return nil
    }
    return try #require(results.last)
}

func mc1Rows(_ session: AgentSession) throws -> [[String: Any]] {
    let details = try result(session).details?.value as? [String: Any]
    return try #require(details?["calls"] as? [[String: Any]])
}

private func failureText(_ session: AgentSession) throws -> String {
    let message = try result(session)
    #expect(message.isError)
    return message.content.compactMap { if case .text(let block) = $0 { block.text } else { nil } }.joined()
}

final class MC1Peer: McpTransport {
    let entered = MC1Signal()
    let release = MC1Signal()
    let closed = LockedState(false)
    let fixture: C1McpFixture
    let failure: (any Error)?

    init(tools: [String] = ["search", "fail", "shot"], failure: (any Error)? = nil) {
        self.fixture = C1McpFixture(tools: tools, parameterNames: ["search": "query"])
        self.failure = failure
    }

    func start() async throws {
        await fixture.start()
        entered.fire()
        try await release.wait()
        if let failure { throw failure }
        try await fixture.client.start()
    }

    func receive() async throws -> Data { try await fixture.client.receive() }
    func send(_ data: Data) async throws { try await fixture.client.send(data) }
    func setProtocolVersion(_ version: String) async { await fixture.client.setProtocolVersion(version) }
    func close() async {
        release.fire()
        await fixture.client.close()
        await fixture.close()
        closed.withLock { $0 = true }
    }
}

struct MC1Harness: Sendable {
    let entry: McpServerEntry
    let peers: LockedState<ArraySlice<MC1Peer>>
    let api = LockedState<HookAPI?>(nil)
    let discovery = MC1Signal()
    let credentials = McpOAuthCredentialStore(backend: InMemoryAuthStorageBackend())
    let http = McpAuthFixture()
    let wait: Duration?

    init(_ peers: [MC1Peer], entry: McpServerEntry = c1Entry("slow"), wait: Duration? = nil) {
        self.entry = entry
        self.peers = LockedState(peers[...])
        self.wait = wait
    }

    func session(start: Bool = true) async throws -> AgentSession {
        let model = getModel(provider: .openai, modelId: "gpt-4o-mini")
        let auth = AuthStorage.inMemory()
        auth.setRuntimeApiKey(model.provider, "test")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mc1-\(UUID())")
        var options = McpExtensionOptions(agentDir: directory, loadConfig: { _ in .init(servers: [entry]) },
            createTransport: { _, _, _ in try #require(peers.withLock { $0.popFirst() }) },
            credentials: credentials, presenter: McpAuthPresenterFixture())
        options.signInHTTP = http
        var code = CodemodeExtensionOptions(recordDiscoveryCall: { _ in discovery.fire() })
        code.pendingWait = wait
        let capture = InlineExtension(name: "capture") { pi in api.withLock { $0 = pi } }
        let session = try await createAgentSession(.init(agentDir: directory.path, authStorage: auth,
            model: model, offline: true, noTools: .builtin, resourceLoader: TestResourceLoader(), hooks: [],
            inlineExtensions: [createCodemodeExtension(options: code), createToolSearchExtension(), capture,
                               createMcpExtension(options: options)],
            sessionManager: .inMemory(), settingsManager: .inMemory())).session
        c1QueueToolCalls([], in: session)
        if start { _ = await session.hookRunner?.emit(SessionStartEvent()) }
        return session
    }

    func pending() throws -> PendingNamespace {
        let entries = api.withLock { $0 }?.getPendingNamespaces() ?? []
        #expect(entries.count == 1)
        return try #require(entries.first)
    }
}

func mc1Shutdown(_ session: AgentSession) async {
    _ = await session.hookRunner?.emit(SessionShutdownEvent(reason: .quit))
    session.dispose()
}

func mc1Run(_ code: String, in session: AgentSession) async throws {
    c1QueueToolCalls([ToolCall(id: UUID().uuidString, name: "codemode", arguments: ["code": AnyCodable(code)])], in: session)
    try await session.prompt("go")
}

@Suite(.timeLimit(.minutes(1)))
struct MC1PendingMcpTests {
    // agent-session-mcp.test.ts:928–945
    @Test("fails a script's call to a tool the connecting server does not bring")
    func missing() async throws {
        let peer = MC1Peer()
        let session = try await MC1Harness([peer]).session()
        let running = MC1Signal()
        let unsubscribe = mc1ObserveRunning(session, running)
        defer { unsubscribe() }
        let prompt = Task { try await mc1Run("return await tools.mcp__slow__nope({});", in: session) }
        try await running.wait()
        peer.release.fire()
        try await prompt.value
        #expect(try failureText(session).contains(#"Tool "mcp__slow__nope" is not available: mcp__slow has no such tool. Its tools: mcp__slow__search, mcp__slow__fail, mcp__slow__shot"#))
        #expect(await peer.fixture.calledTools().isEmpty)
        await mc1Shutdown(session)
    }

    // agent-session-mcp.test.ts:947–961
    @Test("waits for a connecting server before a script looks up tools")
    func lookup() async throws {
        let peer = MC1Peer()
        let host = MC1Harness([peer])
        let session = try await host.session()
        let prompt = Task { try await mc1Run(#"return await api("mcp__slow");"#, in: session) }
        try await host.discovery.wait()
        peer.release.fire()
        try await prompt.value
        #expect(try c1ScriptResult(session).contains("mcp__slow__search"))
        await mc1Shutdown(session)
    }

    // agent-session-mcp.test.ts:963–977
    @Test("fails a script's call to a server that failed to connect, with why")
    func failure() async throws {
        let peer = MC1Peer(failure: McpRuntimeError.connectionFailed("spawn blender ENOENT\nextra detail"))
        let host = MC1Harness([peer])
        let session = try await host.session()
        let running = MC1Signal()
        let unsubscribe = mc1ObserveRunning(session, running)
        defer { unsubscribe() }
        let prompt = Task { try await mc1Run("return await tools.mcp__slow__search({});", in: session) }
        try await running.wait()
        peer.release.fire()
        try await prompt.value
        let reason = #"Tool "mcp__slow__search" is not available: mcp__slow failed to connect: spawn blender ENOENT"#
        #expect(try failureText(session).contains(reason))
        #expect(try mc1Rows(session).first?["error"] as? String == reason)
        try await session.prompt("again")
        #expect(getCurrentSystemMessage(session.messages)?.sections?[MCP_SERVERS_SECTION]?.contains("- mcp__slow (codemode)") == true)
        await mc1Shutdown(session)
    }

    // agent-session-mcp.test.ts:979–993
    @Test("answers a search across namespaces without waiting for a connecting server, and says so")
    func generalSearch() async throws {
        let peer = MC1Peer()
        let host = MC1Harness([peer])
        let session = try await host.session()
        try await peer.entered.wait()
        try await mc1Run(#"return await api({ query: "search" });"#, in: session)
        #expect(try c1ScriptResult(session).contains("// not searched, still connecting: mcp__slow; look again in a later script, or call a tool by name"))
        let entry = try host.pending()
        #expect(entry.completion.result == nil)
        #expect(!peer.closed.withLock { $0 })
        await mc1Shutdown(session)
        #expect(peer.closed.withLock { $0 })
        await #expect(throws: CancellationError.self) { try await entry.ready.value }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct MC1McpLifecycleTests {
    @Test(arguments: [true, false])
    func replaceDuringConnection(reload: Bool) async throws {
        let old = MC1Peer(tools: ["old"]), fresh = MC1Peer(tools: ["fresh"])
        let host = MC1Harness([old, fresh])
        let initial = try await host.session()
        let runtime = AgentSessionRuntime(agentDir: ".", factory: { _ in try await host.session(start: false) },
                                          initialSession: initial)
        defer { runtime.dispose() }
        try await old.entered.wait()
        let previous = try host.pending()
        let oldAPI = host.api.withLock { $0 }
        let session: AgentSession
        if reload {
            let result = await initial.reloadExtensions()
            #expect(result.errors.isEmpty)
            session = initial
        } else {
            session = try await runtime.replaceSession(args: .init(cwd: ".", agentDir: ".", sessionManager: .inMemory(),
                                                                   sessionStartEvent: .init(reason: .new)))
        }
        try await fresh.entered.wait()
        let replacement = try host.pending()
        #expect(old.closed.withLock { $0 })
        #expect(oldAPI !== host.api.withLock { $0 })
        await #expect(throws: CancellationError.self) { try await previous.ready.value }
        #expect(replacement.completion.result == nil)
        #expect(!session.getAllTools().contains { $0.name.hasPrefix("mcp__slow__") })
        fresh.release.fire()
        try await replacement.ready.value
        #expect(session.getAllTools().filter { $0.name.hasPrefix("mcp__slow__") }.map(\.name) == ["mcp__slow__fresh"])
        _ = await session.hookRunner?.emit(SessionShutdownEvent(reason: .quit))
        #expect(fresh.closed.withLock { $0 })
    }

    @Test func callAndLookupDeadlines() async throws {
        #expect(CodemodeToolOptions().pendingWait == .milliseconds(60_000))
        let peer = MC1Peer()
        let host = MC1Harness([peer], wait: .milliseconds(25))
        let session = try await host.session()
        try await peer.entered.wait()
        let start = ContinuousClock.now
        try await mc1Run("""
            const status = await api('mcp__slow');
            try { await tools.mcp.slow.search({}) } catch(e) { return status + "\\n" + e.message }
            """, in: session)
        #expect(start.duration(to: .now) >= .milliseconds(50))
        #expect(try c1ScriptResult(session).hasSuffix("""
            // mcp__slow (connecting: its tools are not listed yet; a call to one by name waits for it)
            Tool "mcp__slow__search" is not available: mcp__slow is still connecting after a minute
            """))
        let pending = try host.pending()
        peer.release.fire()
        try await pending.ready.value
        #expect(await peer.fixture.calledTools().isEmpty)
        await mc1Shutdown(session)
    }

    @Test(arguments: [true, false])
    func stopWaiting(abort: Bool) async throws {
        let peer = MC1Peer()
        let host = MC1Harness([peer])
        let session = try await host.session()
        let running = MC1Signal()
        let unsubscribe = mc1ObserveRunning(session, running)
        defer { unsubscribe() }
        let code = abort ? "return await tools.mcp.slow.search({query:'q'})" :
            "tools.mcp.slow.search({query:'q'}); await api({query:'x'}); return 'done'"
        let prompt = Task { try await mc1Run(code, in: session) }
        try await running.wait()
        if abort { await session.abort() }
        try await prompt.value
        if !abort { #expect(try c1ScriptResult(session).hasSuffix("done")) }
        #expect(try mc1Rows(session).first?["status"] as? String == "cancelled")
        let pending = try host.pending()
        #expect(!pending.ready.isCancelled)
        #expect(pending.completion.result == nil)
        peer.release.fire()
        try await pending.ready.value
        #expect(await peer.fixture.calledTools().isEmpty)
        try await mc1Run("return await tools.mcp.slow.search({query:'next'})", in: session)
        #expect(try c1ScriptResult(session).contains("next guide"))
        await mc1Shutdown(session)
        #expect(peer.closed.withLock { $0 })
    }
}

@Suite(.timeLimit(.minutes(1)))
struct MC1McpRetryTests {
    @Test(arguments: ["login", "external", "reconnect"])
    func retryAfterFailure(_ action: String) async throws {
        let login = action != "reconnect"
        let url = URL(string: "http://127.0.0.1:45454/mcp")!
        let entry = McpServerEntry(name: "slow", config: McpServerConfig(url: url.absoluteString),
                                   source: "test", scope: .extension)
        let error: any Error = login ? McpOAuthError.authorizationRequired : McpRuntimeError.connectionFailed("refused")
        let first = MC1Peer(failure: error), second = MC1Peer(), third = MC1Peer()
        let host = MC1Harness([first, second, third], entry: entry)
        let session = try await host.session()
        let runner = try #require(session.hookRunner)
        runner.attachUI(NoOpHookUIContext(), hasUI: true)
        let initial = try host.pending()
        first.release.fire()
        do {
            try await initial.ready.value
            Issue.record("Expected an unsuccessful attempt")
        } catch {
            #expect(error.localizedDescription == (login ? "it needs a sign-in (/mcp login slow)" : "refused"))
        }
        try await session.prompt("first")
        let sections = try #require(getCurrentSystemMessage(session.messages)?.sections)
        #expect(sections[MCP_SERVERS_SECTION]?.contains("- mcp__slow (codemode)") == true)
        #expect(sections["codemode"]?.contains("mcp__slow") != true)
        if action == "external" {
            try await signInMcpServer(name: "slow", serverURL: url, credentials: host.credentials,
                presenter: McpAuthPresenterFixture(), http: host.http)
        }
        let retry = Task {
            try await session.prompt(action == "external" ? "next turn" : "/mcp \(action) slow")
        }
        try await second.entered.wait()
        let next = try host.pending()
        #expect(next.completion !== initial.completion)
        #expect(next.completion.result == nil)
        if login { #expect(try host.credentials.tokens(name: "slow", url: url)?.accessToken == "initial") }
        second.release.fire()
        try await next.ready.value
        try await retry.value
        #expect(session.getAllTools().contains { $0.name == "mcp__slow__search" })
        let retained = Task { try await session.prompt("/mcp reconnect slow") }
        try await third.entered.wait()
        #expect(host.api.withLock { $0 }?.getPendingNamespaces().isEmpty == true)
        third.release.fire()
        try await retained.value
        await mc1Shutdown(session)
        #expect([first, second, third].allSatisfy { $0.closed.withLock { $0 } })
    }
}

@Suite(.timeLimit(.minutes(1)))
struct MC1McpExposureTests {
    @Test func configuredExposures() async throws {
        let entries = [
            c1Entry("slow-docs", exposure: .hidden, description: "Reference.\nMore.", toolExposure: ["x": .deferred]),
            c1Entry("mixed", exposure: .direct, toolExposure: ["shot": .codemode]),
            c1Entry("deferred", exposure: .deferred), c1Entry("direct", exposure: .direct),
            c1Entry("hidden", exposure: .hidden), c1Entry("disabled", enabled: false)
        ]
        let peers = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, MC1Peer()) })
        let capture = LockedState<HookAPI?>(nil)
        let observer = InlineExtension(name: "capture") { api in capture.withLock { $0 = api } }
        let options = McpExtensionOptions(loadConfig: { _ in .init(servers: entries) },
            createTransport: { entry, _, _ in try #require(peers[entry.name]) },
            credentials: McpOAuthCredentialStore(backend: InMemoryAuthStorageBackend()))
        let session = try await c1ScriptSession(entry: entries[0], fixture: C1McpFixture(),
                                                extensions: [observer], mcpOptions: options)
        _ = await session.hookRunner?.emit(SessionStartEvent())
        let api = try #require(capture.withLock { $0 })
        let pending = api.getPendingNamespaces()
        #expect(pending.map(\.namespace.name) == ["mcp__slow_docs", "mcp__mixed", "mcp__deferred"])
        #expect(pending.first?.namespace.description == "Reference.")
        #expect(pending.first?.namespace.instructions == nil)
        #expect(pending.first?.namespace.aliases == ["slow-docs"])
        for entry in entries where entry.config.isEnabled { try await peers[entry.name]?.entered.wait() }
        await mc1Shutdown(session)
        for entry in entries {
            #expect(peers[entry.name]?.closed.withLock { $0 } == entry.config.isEnabled)
        }
    }
}

extension MC1McpLifecycleTests {
    @Test func replaceRegisteredServer() async throws {
        let old = MC1Peer(tools: ["old"]), fresh = MC1Peer(tools: ["fresh"])
        let captured = LockedState<HookAPI?>(nil)
        let registration = InlineExtension(name: "register") { api in
            captured.withLock { $0 = api }
            try api.registerMcpServer("docs", config: .init(command: "old"))
        }
        let options = McpExtensionOptions(loadConfig: { _ in .init(servers: []) },
            createTransport: { entry, _, _ in entry.config.command == "old" ? old : fresh },
            credentials: McpOAuthCredentialStore(backend: InMemoryAuthStorageBackend()))
        let session = try await c1ScriptSession(entry: c1Entry("docs"), fixture: old.fixture,
                                                extensions: [registration], mcpOptions: options)
        _ = await session.hookRunner?.emit(SessionStartEvent())
        try await old.entered.wait()
        let api = try #require(captured.withLock { $0 })
        let previous = try #require(api.getPendingNamespaces().first)
        try api.registerMcpServer("docs", config: .init(command: "new", description: "New tools"))
        try await fresh.entered.wait()
        let replacement = try #require(api.getPendingNamespaces().first)
        await #expect(throws: CancellationError.self) { try await previous.ready.value }
        #expect(old.closed.withLock { $0 })
        #expect(replacement.namespace.description == "New tools")
        #expect(replacement.completion.result == nil)
        fresh.release.fire()
        try await replacement.ready.value
        #expect(session.getAllTools().filter { $0.name.hasPrefix("mcp__docs__") }.map(\.name) == ["mcp__docs__fresh"])
        await mc1Shutdown(session)
    }
}
