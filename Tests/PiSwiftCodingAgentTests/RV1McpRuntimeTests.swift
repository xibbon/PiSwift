import Foundation
import PiSwiftAI
import PiSwiftMCP
import Testing
@testable import PiSwiftCodingAgent

@Suite(.timeLimit(.minutes(1)))
struct RV1McpRuntimeTests {
    @Test func shortenedToolsUseFullNamesWhilePending() async throws {
        let prefix = String(repeating: "x", count: 69)
        let first = prefix + "a", second = prefix + "A"
        let peer = MC1Peer(tools: [first, second])
        let host = MC1Harness([peer])
        let session = try await host.session()
        let running = MC1Signal()
        let unsubscribe = mc1ObserveRunning(session, running)
        defer { unsubscribe() }
        let prompt = Task {
            try await mc1Run("""
                const first = await tools.mcp__slow__\(first)({});
                const second = await tools.mcp__slow__\(second)({});
                const exact = await tools.\(PiSwiftMCP.createMcpToolName(server: "slow", tool: first))({});
                try { await tools.mcp__slow__\(prefix.uppercased())a({}); }
                catch (error) { return [first, second, exact, error.message]; }
                """, in: session)
        }
        try await running.wait()
        peer.release.fire()
        try await prompt.value
        #expect(await peer.fixture.calledTools() == [first, second, first])
        let rows = try mc1Rows(session)
        #expect(rows.prefix(3).compactMap { $0["status"] as? String } == ["ok", "ok", "ok"])
        #expect(rows.last?["error"] as? String == """
            Tool "mcp__slow__\(prefix.uppercased())a" is not available: mcp__slow has no such tool. Its tools: \(PiSwiftMCP.createMcpToolName(server: "slow", tool: first)), \(PiSwiftMCP.createMcpToolName(server: "slow", tool: second))
            """)
        await mc1Shutdown(session)
    }

    @Test(arguments: ["reconnect", "disable"])
    func waitingCallFollowsReconnectOrEndsOnDisable(_ action: String) async throws {
        let old = MC1Peer(tools: ["obsolete"])
        let next = MC1Peer(tools: ["search"])
        let peers = LockedState([old, next][...])
        let host = try await RV1Runtime(entries: [c1Entry("slow")], transport: { _, _, _ in
            try #require(peers.withLock { $0.popFirst() })
        })
        defer { host.session.dispose() }
        await host.start()
        try await old.entered.wait()
        let running = MC1Signal()
        let unsubscribe = mc1ObserveRunning(host.session, running)
        defer { unsubscribe() }
        let prompt = Task {
            try await mc1Run(#"try { return await tools.mcp__slow__search({query: "next"}) } catch (e) { return e.message }"#,
                             in: host.session)
        }
        try await running.wait()
        await host.manage(["slow", action, nil, nil])
        if action == "reconnect" {
            old.release.fire()
            try await next.entered.wait()
            #expect(!host.session.getAllToolNames().contains("mcp__slow__obsolete"))
            next.release.fire()
            try await prompt.value
            let output = try c1ScriptResult(host.session)
            #expect(output.contains("next guide"))
            #expect(await next.fixture.calledTools() == ["search"])
        } else {
            try await prompt.value
            let output = try c1ScriptResult(host.session)
            #expect(output.contains(
                #"Tool "mcp__slow__search" is not available: mcp__slow failed to connect: MCP server "slow" is disabled."#))
            #expect(host.api.getPendingNamespaces().isEmpty)
        }
        await host.stop()
        #expect(old.closed.withLock { $0 })
    }

    @Test func secondSessionStartRetiresOldToolsAndConnection() async throws {
        let old = MC1Peer(tools: ["old", "shared"])
        let next = MC1Peer(tools: ["new", "shared"])
        let host = try await RV1Runtime(entries: [c1Entry("docs", exposure: .direct)], transport: { entry, _, _ in
            entry.config.effectiveExposure == .direct ? old : next
        })
        defer { old.release.fire(); next.release.fire(); host.session.dispose() }
        let resources: Set<String> = [LIST_MCP_RESOURCES_TOOL, LIST_MCP_RESOURCE_TEMPLATES_TOOL, READ_MCP_RESOURCE_TOOL]
        let shared = "mcp__docs__shared"
        await host.start()
        old.release.fire()
        await host.waitForStartup()
        #expect(resources.isSubset(of: Set(host.session.getActiveToolNames())))
        #expect(host.session.getActiveToolNames().contains("mcp__docs__old"))
        #expect(host.session.getActiveToolNames().contains(shared))
        #expect(host.api.tools[shared]?.exposure == .direct)
        host.entries.withLock { $0 = [c1Entry("docs")] }
        await host.start(reason: .new)
        try await next.entered.wait()
        #expect(old.closed.withLock { $0 })
        #expect(host.api.tools[shared]?.exposure == .hidden)
        next.release.fire()
        await host.waitForStartup()
        let active = Set(host.session.getActiveToolNames())
        #expect(!active.contains("mcp__docs__old"))
        #expect(!active.contains(shared))
        #expect(resources.isDisjoint(with: active))
        let indirect = host.session.getAllTools().filter { $0.exposure == .deferred }.map(\.name)
        #expect(resources.isSubset(of: Set(indirect)))
        #expect(indirect.contains("mcp__docs__new"))
        #expect(indirect.contains(shared))
        await host.stop()
    }

    @Test func enablingConnectedServerKeepsListChangesAndExposure() async throws {
        let peer = RV1Peer(tool: "original")
        let host = try await RV1Runtime(entries: [c1Entry("slow", exposure: .direct)], transport: { _, _, _ in peer })
        defer { host.session.dispose() }
        await host.start()
        await host.waitForStartup()
        #expect(host.session.getActiveToolNames().contains("mcp__slow__original"))
        let observed = LockedState(false)
        let ui = RV1Menu(["slow", "enable", "exposure", "codemode", nil, nil], beforeChoice: { index, changes in
            guard index == 2, let changes else { return }
            do {
                try await peer.replaceTool("updated")
                let registered = await withTaskGroup(of: Bool.self) { group in
                    group.addTask {
                        if host.session.getAllToolNames().contains("mcp__slow__updated") { return true }
                        for await _ in changes {
                            if host.session.getAllToolNames().contains("mcp__slow__updated") { return true }
                        }
                        return false
                    }
                    group.addTask {
                        try? await Task.sleep(for: .seconds(2))
                        return false
                    }
                    let result = await group.next() ?? false
                    group.cancelAll()
                    return result
                }
                observed.withLock { $0 = registered }
            } catch {
                Issue.record("Could not replace the tool list: \(error)")
            }
        })
        await host.runtime.runManager(ui)
        #expect(observed.withLock { $0 })
        let tools = host.session.getAllTools()
        #expect(tools.first(where: { $0.name == "mcp__slow__updated" })?.exposure == .deferred)
        #expect(Set(tools.filter { $0.exposure == .deferred }.map(\.name)).contains(LIST_MCP_RESOURCES_TOOL))
        #expect(!host.session.getActiveToolNames().contains("mcp__slow__updated"))
        await host.stop()
    }

    @Test func warnsOnceWhenContextFollowsConnection() async throws {
        let peer = RV1Peer(tool: "vector", undeclarable: true)
        let host = try await RV1Runtime(entries: [c1Entry("slow", exposure: .direct)], codemode: false,
                                       transport: { _, _, _ in peer })
        defer { host.session.dispose() }
        let notices = LockedState<[String]>([])
        host.runner.attachUI(await C1NotificationUI(events: notices), hasUI: true)
        let warning = "MCP tools are only reachable from the codemode or tool_search tool, but neither is active; they cannot be called."
        await host.start()
        await host.waitForStartup()
        for index in 0..<2 { _ = await host.runner.emit(TurnStartEvent(turnIndex: index, timestamp: 0)) }
        #expect(notices.withLock { $0.filter { $0 == warning } } == [warning])
        await host.stop()
    }
}

private struct RV1Runtime: Sendable {
    let session: AgentSession
    let runner: HookRunner
    let api: HookAPI
    let runtime: McpBuiltinRuntime
    let entries: LockedState<[McpServerEntry]>

    init(entries: [McpServerEntry], codemode: Bool = true, transport: @escaping McpTransportFactory) async throws {
        let config = LockedState(entries)
        self.entries = config
        let captured = LockedState<(HookAPI, McpBuiltinRuntime)?>(nil)
        let options = McpExtensionOptions(agentDir: FileManager.default.temporaryDirectory.appendingPathComponent("rv1-\(UUID())"),
            loadConfig: { _ in .init(servers: config.withLock { $0 }) }, createTransport: transport,
            credentials: McpOAuthCredentialStore(backend: InMemoryAuthStorageBackend()))
        let mcp = InlineExtension(name: "rv1-mcp") { api in
            let runtime = McpBuiltinRuntime(api: api, options: options)
            captured.withLock { $0 = (api, runtime) }
            api.on("session_start") { (_: SessionStartEvent, context) in
                await runtime.start(context: context)
                return nil
            }
            api.on("turn_start") { (_: TurnStartEvent, context) in
                await runtime.turnStart(context: context)
                return nil
            }
            api.on("session_shutdown") { (_: SessionShutdownEvent, _) in
                await runtime.shutdown()
                return nil
            }
        }
        session = try await rv1Session(extensions: [mcp], codemode: codemode)
        runner = try #require(session.hookRunner)
        (api, runtime) = try #require(captured.withLock { $0 })
    }

    func start(reason: SessionStartReason = .startup) async { _ = await runner.emit(SessionStartEvent(reason: reason)) }
    func stop() async { _ = await runner.emit(SessionShutdownEvent(reason: .quit)) }
    func waitForStartup() async { await runtime.command("", context: runner.createCommandContext()) }
    func manage(_ choices: [String?]) async { await runtime.runManager(RV1Menu(choices)) }
}

@MainActor
private final class RV1Menu: McpUi {
    private var index = 0
    let choices: [String?]
    let beforeChoice: @Sendable (Int, AsyncStream<Void>?) async -> Void

    nonisolated init(_ choices: [String?],
                     beforeChoice: @escaping @Sendable (Int, AsyncStream<Void>?) async -> Void = { _, _ in }) {
        self.choices = choices
        self.beforeChoice = beforeChoice
    }

    func menu(_ menu: McpMenu) async -> String? { await choose(changes: nil) }
    func status(title: String, message: String) {}
    func redirectURL(title: String, authorizationURL: URL) async -> URL? { nil }
    func menu(build: @escaping @Sendable () async -> McpMenu, changes: AsyncStream<Void>?) async -> String? {
        _ = await build()
        return await choose(changes: changes)
    }

    private func choose(changes: AsyncStream<Void>?) async -> String? {
        guard choices.indices.contains(index) else { return nil }
        defer { index += 1 }
        await beforeChoice(index, changes)
        return choices[index]
    }
}

private actor RV1Peer: McpTransport {
    private let client: InMemoryTransport
    private let server: InMemoryTransport
    private var loop: Task<Void, Never>?
    private var tool: String
    private let undeclarable: Bool
    let closed = LockedState(false)

    init(tool: String, undeclarable: Bool = false) {
        (client, server) = InMemoryTransport.pair()
        self.tool = tool
        self.undeclarable = undeclarable
    }

    func start() async throws {
        loop = Task { [weak self] in
            while let self, let data = try? await self.server.receive() {
                guard let message = try? JsonRpc.decodeIncoming(data), case .request(let request) = message else { continue }
                await self.reply(request)
            }
        }
        try await client.start()
    }

    private func reply(_ request: JsonRpcRequest) async {
        let result: [String: Any]
        switch request.method {
        case "initialize":
            result = ["protocolVersion": LATEST_PROTOCOL_VERSION, "capabilities": ["tools": ["listChanged": true], "resources": [:]],
                      "serverInfo": ["name": "test", "version": "1"]]
        case "tools/list":
            let properties: [String: [String: String]] = undeclarable ? ["$bad": ["type": "string"]] : [:]
            result = ["tools": [["name": tool, "inputSchema": ["type": "object", "properties": properties]]]]
        case "resources/list":
            result = ["resources": [["uri": "test://resource", "name": "resource"]]]
        default:
            result = [:]
        }
        try? await server.send(JsonRpc.encodeServerResponseToLine(
            JsonRpcServerResponse(id: request.id, result: AnyCodable(result), error: nil)))
    }

    func replaceTool(_ name: String) async throws {
        tool = name
        try await server.send(JsonRpc.encodeNotificationToLine(JsonRpcNotification(method: "notifications/tools/list_changed")))
    }

    func receive() async throws -> Data { try await client.receive() }
    func send(_ data: Data) async throws { try await client.send(data) }
    func setProtocolVersion(_ version: String) async { await client.setProtocolVersion(version) }
    func close() async {
        loop?.cancel()
        await client.close()
        await server.close()
        closed.withLock { $0 = true }
    }
}
