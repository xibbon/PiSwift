import Foundation
import PiSwiftAI
import PiSwiftMCP
import Testing
@testable import PiSwiftCodingAgent

private let mc4Refusal = "This connection serves the handshake protocol era"
private let mc4FirstFailure = "MCP server \"fake\" failed to connect: " + mc4Refusal
private let mc4Workspace = URL(fileURLWithPath: "/tmp/pi-mc4/workspace", isDirectory: true)

private func mc4Eventually(_ check: @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(3)
    while ContinuousClock.now < deadline {
        if await check() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return await check()
}

private enum MC4Handshake {
    case stateless, legacy, exitAfterInitialize, refuseDiscovery, ignoreInitialize, ignoreDiscovery
    case unknownThenIgnoreDiscovery, serviceUnavailable
}

private enum MC4Listen {
    case accept, omit, decline, fail, pending
}

// Use the real client's JSON-RPC receive loop. Keep the listen request open
// until the test ends it, and retain its dispatch signal to observe shutdown.
private actor MC4Peer: McpTransport {
    private let (client, server) = InMemoryTransport.pair()
    private let handshake: MC4Handshake
    private let advertisesTools: Bool
    private let listChanged: Bool
    private var listenPlan: [MC4Listen]
    private var toolName: String
    private var expired = false
    private var nextToolCallGate: MC4Gate?
    private var requests: [JsonRpcRequest] = []
    private var serverResponses: [JsonRpcResponse] = []
    private var listenID: JsonRpcId?
    private var listenSignal: CancellationToken?
    private let closeGate: MC4Gate?
    private(set) var closed = false

    init(_ handshake: MC4Handshake = .stateless, tools: Bool = true, listChanged: Bool = false,
         listenPlan: [MC4Listen] = [], toolName: String = "echo", closeGate: MC4Gate? = nil) {
        self.handshake = handshake
        self.advertisesTools = tools
        self.listChanged = listChanged
        self.listenPlan = listenPlan
        self.toolName = toolName
        self.closeGate = closeGate
    }

    var methods: [String] { requests.map(\.method) }
    var listenCancelled: Bool { listenSignal?.isCancelled == true }
    func params(_ method: String) -> AnyCodable? { requests.first { $0.method == method }?.params }
    func setTool(_ name: String) { toolName = name }
    func expireSession() { expired = true }
    func holdNextToolCall(until gate: MC4Gate) { nextToolCallGate = gate }
    func receive() async throws -> Data { try await client.receive() }
    func close() async {
        closed = true
        await closeGate?.wait()
        await client.close()
    }

    func notify(_ method: String, params: AnyCodable? = nil) async throws {
        try await server.send(JsonRpc.encodeNotificationToLine(.init(method: method, params: params)))
    }

    func askForRoots() async throws {
        try await server.send(JsonRpc.encodeToLine(.init(id: .string("workspace"), method: "roots/list")))
    }
    func roots() -> AnyCodable? { serverResponses.first { $0.id == .string("workspace") }?.result }

    func endListen() async throws {
        let id = try #require(listenID)
        try await reply(id, result: AnyCodable([String: Any]()))
    }

    private func reply(_ id: JsonRpcId, result: AnyCodable? = nil, error: JsonRpcError? = nil) async throws {
        try await server.send(JsonRpc.encodeServerResponseToLine(.init(id: id, result: result, error: error)))
    }

    func send(_ data: Data) async throws {
        try await send(data, options: .init())
    }

    func send(_ data: Data, options: McpTransportSendOptions) async throws {
        let message = try JsonRpc.decodeIncoming(data)
        if case .response(let response) = message { serverResponses.append(response) }
        guard case .request(let request) = message else { return }
        requests.append(request)
        var capabilities: [String: Any] = ["resources": [String: Any]()]
        if advertisesTools { capabilities["tools"] = ["listChanged": listChanged] }
        switch request.method {
        case "initialize":
            if handshake == .ignoreInitialize { return }
            if handshake == .serviceUnavailable { throw McpHTTPError(status: 503, body: "", message: "unavailable") }
            if handshake == .legacy {
                try await reply(request.id, result: AnyCodable(["protocolVersion": LATEST_PROTOCOL_VERSION,
                    "capabilities": capabilities, "serverInfo": ["name": "fixture", "version": "1"]] as [String: Any]))
            } else {
                let code = handshake == .unknownThenIgnoreDiscovery ? -32601 : -32022
                try await reply(request.id, error: .init(code: code, message: "Unsupported protocol version",
                    data: AnyCodable(["supported": [STATELESS_PROTOCOL_VERSION]])))
            }
        case "server/discover":
            switch handshake {
            case .exitAfterInitialize where methods.contains("initialize"): await server.close()
            case .refuseDiscovery:
                try await reply(request.id, error: .init(code: -32600, message: mc4Refusal))
            case .ignoreDiscovery, .unknownThenIgnoreDiscovery: break
            case .legacy: try await reply(request.id, error: .init(code: -32601, message: "Unknown method"))
            default:
                try await reply(request.id, result: AnyCodable(["supportedVersions": [STATELESS_PROTOCOL_VERSION],
                    "capabilities": capabilities, "instructions": " \nUse these tools.\t "] as [String: Any]))
            }
        case "tools/list":
            try await reply(request.id, result: AnyCodable(["tools": [["name": toolName, "inputSchema": ["type": "object"]]]]))
        case "tools/call":
            let expiredAtArrival = expired
            if let gate = nextToolCallGate {
                nextToolCallGate = nil
                await gate.wait()
            }
            if expiredAtArrival { throw McpSessionExpiredError(body: "Unknown session") }
            try await reply(request.id, result: AnyCodable(["resultType": "complete",
                "content": [["type": "text", "text": "ok"]]] as [String: Any]))
        case "resources/templates/list":
            try await reply(request.id, error: .init(code: -32601, message: "Unknown method", data: AnyCodable(["optional": true])))
        case "subscriptions/listen":
            listenID = request.id
            listenSignal = options.signal
            let response = listenPlan.isEmpty ? MC4Listen.accept : listenPlan.removeFirst()
            switch response {
            case .pending: break
            case .fail: throw McpError.protocolError("listen failed")
            case .accept, .omit, .decline:
                guard case .integer(let id) = request.id else { throw McpError.protocolError("Expected numeric ID") }
                let flags = response == .omit ? [:] : ["toolsListChanged": response == .accept]
                try await notify("notifications/subscriptions/acknowledged", params: AnyCodable([
                    "_meta": ["io.modelcontextprotocol/subscriptionId": id], "notifications": flags,
                ] as [String: Any]))
            }
        default: throw McpError.protocolError("Unexpected request " + request.method)
        }
    }
}

private actor MC4Gate {
    private let (stream, continuation) = AsyncStream<Void>.makeStream()
    private(set) var waiting = false
    func wait() async {
        waiting = true
        for await _ in stream {}
    }
    func release() { continuation.finish() }
}

private struct MC4Connection {
    let connection: McpServerConnection
    private let count = LockedState(0)
    var opens: Int { count.withLock { $0 } }

    init(_ peers: [MC4Peer], mode: McpProtocolMode? = nil, http: Bool = false, timeout: Double = 2,
         log: McpServerLog? = nil, onTools: (@Sendable (McpServerConnection) async -> Void)? = nil) {
        var config = http ? McpServerConfig(url: "http://unused.invalid", headers: ["Authorization": "x"]) :
            McpServerConfig(command: "unused")
        config.protocolMode = mode
        config.timeout = timeout
        connection = McpServerConnection(entry: .init(name: "fake", config: config, source: "test", scope: .extension),
            cwd: mc4Workspace, createTransport: { [count] _, _, _ in
                let index = count.withLock { value in
                    let index = value
                    value += 1
                    return index
                }
                guard index < peers.count else { throw McpRuntimeError.connectionFailed("unexpected transport") }
                return peers[index]
            }, credentials: .init(backend: InMemoryAuthStorageBackend()), log: log, onTools: onTools)
    }

    func failure() async -> String? {
        do { try await connection.connect(); return nil }
        catch { return error.localizedDescription }
    }
}

// Tag mcp-extension.test.ts:642. Inspect the wire metadata and deliver an actual log.
@Test func mc4StatelessClientAdvertisesRootsAndLogs() async throws {
    let logPath = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: logPath) }
    let peer = MC4Peer()
    let fixture = MC4Connection([peer], log: McpServerLog(path: logPath))
    let connection = fixture.connection
    try await connection.connect()
    let current = try #require(await connection.client)
    #expect(await current.negotiatedProtocolVersion() == STATELESS_PROTOCOL_VERSION)
    #expect(await connection.tools.map(\.name) == ["echo"])
    #expect(await connection.hasResources)
    #expect(await connection.instructions == "Use these tools.")
    #expect(await connection.state == .connected)
    let result = try await connection.callTool(name: "echo", arguments: [:])
    #expect(result.content.map(\.text) == ["ok"])
    #expect(result.rawResult == AnyCodable(["resultType": "complete", "content": [["type": "text", "text": "ok"]]] as [String: Any]))
    #expect(await peer.methods == ["initialize", "server/discover", "tools/list", "tools/call"])
    let params = await peer.params("server/discover")?.value as? [String: Any]
    let meta = try #require(params?["_meta"] as? [String: Any])
    #expect(meta["io.modelcontextprotocol/protocolVersion"] as? String == "2026-07-28")
    #expect(meta["io.modelcontextprotocol/clientInfo"] as? [String: String] == ["name": "pi", "version": VERSION])
    #expect(meta["io.modelcontextprotocol/clientCapabilities"].map(AnyCodable.init) == AnyCodable(["roots": [String: Any]()]))
    #expect(meta["io.modelcontextprotocol/logLevel"] as? String == "info")
    try await peer.askForRoots()
    try #require(await mc4Eventually { await peer.roots() != nil })
    #expect(await peer.roots() == AnyCodable(["roots": [["uri": mc4Workspace.absoluteString,
                                                        "name": mc4Workspace.lastPathComponent]]]))
    try await peer.notify("notifications/message", params: AnyCodable(["level": "info", "data": "test entry"]))
    #expect(await mc4Eventually { (try? String(contentsOf: logPath, encoding: .utf8))?.contains("[fake] info test entry") == true })
    await connection.close()
}

@Test func mc4PinnedDiscoverySkipsInitializeAndUnadvertisedTools() async throws {
    let peer = MC4Peer(tools: false)
    let fixture = MC4Connection([peer], mode: .stateless20260728)
    try await fixture.connection.connect()
    #expect(await peer.methods == ["server/discover"])
    #expect(await fixture.connection.tools.isEmpty)
    let params = await peer.params("server/discover")?.value as? [String: Any]
    #expect((params?["_meta"] as? [String: Any])?["io.modelcontextprotocol/logLevel"] == nil)
    await fixture.connection.close()
}

private func mc4CheckRestart(_ behavior: MC4Handshake) async throws {
    let first = MC4Peer(behavior)
    let fresh = MC4Peer()
    let fixture = MC4Connection([first, fresh])
    try await fixture.connection.connect()
    #expect(fixture.opens == 2)
    #expect(await first.closed)
    #expect(await first.methods == ["initialize", "server/discover"])
    #expect(await fresh.methods == ["server/discover", "tools/list"])
    #expect(await fixture.connection.tools.map(\.name) == ["echo"])
    await fixture.connection.close()
}

@Test func mc4RestartsAfterPeerExits() async throws { try await mc4CheckRestart(.exitAfterInitialize) }

@Test func expiredHTTPSessionClosesOldTransportForSingleRequest() async throws {
    let first = MC4Peer(.legacy)
    let second = MC4Peer(.legacy)
    let fixture = MC4Connection([first, second], http: true)
    try await fixture.connection.connect()
    await first.expireSession()

    let result = try await fixture.connection.callTool(name: "echo", arguments: [:])
    #expect(result.content.map(\.text) == ["ok"])
    #expect(fixture.opens == 2)
    #expect(await first.closed)
    #expect(await second.closed == false)
    await fixture.connection.close()
}

private enum PendingToolCall: CaseIterable {
    case completes, expires, cancelled
}

@Test(arguments: PendingToolCall.allCases)
private func expiredHTTPSessionClosesAfterLastRequest(_ pending: PendingToolCall) async throws {
    let first = MC4Peer(.legacy)
    let second = MC4Peer(.legacy)
    let fixture = MC4Connection([first, second], http: true)
    let gate = MC4Gate()
    try await fixture.connection.connect()
    if pending == .expires { await first.expireSession() }
    await first.holdNextToolCall(until: gate)
    let held = Task { try await fixture.connection.callTool(name: "echo", arguments: [:]) }
    try #require(await mc4Eventually { await gate.waiting })
    await first.expireSession()

    let retried = try await fixture.connection.callTool(name: "echo", arguments: [:])
    #expect(retried.content.map(\.text) == ["ok"])
    #expect(await first.closed == false)
    #expect(await second.methods.filter { $0 == "tools/call" }.count == 1)

    if pending == .cancelled {
        held.cancel()
        await #expect(throws: McpError.aborted) { try await held.value }
        await gate.release()
    } else {
        await gate.release()
        let result = try await held.value
        #expect(result.content.map(\.text) == ["ok"])
    }
    #expect(await first.closed)
    #expect(await second.closed == false)
    #expect(await second.methods.filter { $0 == "tools/call" }.count == (pending == .expires ? 2 : 1))
    #expect(fixture.opens == 2)
    await fixture.connection.close()
}

@Test func mc4RestartsAfterPeerRefusesDiscovery() async throws { try await mc4CheckRestart(.refuseDiscovery) }

@Test func mc4FailedRestartReportsFirstComposite() async {
    let fixture = MC4Connection([MC4Peer(.refuseDiscovery), MC4Peer(.legacy, tools: false)])
    // The second process must fail discovery, with a different message.
    // A legacy-only server has no discover implementation.
    #expect(await fixture.failure() == mc4FirstFailure)
    #expect(fixture.opens == 2)
    #expect(await fixture.connection.state == .failed)
    await fixture.connection.close()
}

@Test func mc4ExplicitAutoDoesNotRestart() async {
    let fixture = MC4Connection([MC4Peer(.refuseDiscovery)], mode: .auto)
    #expect(await fixture.failure() == mc4FirstFailure)
    #expect(fixture.opens == 1)
    await fixture.connection.close()
}

@Test func mc4PinnedFailureDoesNotRestart() async {
    let peer = MC4Peer(.refuseDiscovery)
    let fixture = MC4Connection([peer], mode: .stateless20260728)
    #expect(await fixture.failure() == mc4FirstFailure)
    #expect(await peer.methods == ["server/discover"])
    #expect(fixture.opens == 1)
    await fixture.connection.close()
}

@Test func mc4HTTPRejectionDoesNotRestart() async {
    let fixture = MC4Connection([MC4Peer(.refuseDiscovery)], http: true)
    #expect(await fixture.failure() == mc4FirstFailure)
    #expect(fixture.opens == 1)
    await fixture.connection.close()
}

@Test func mc4UnrelatedStdioFailureDoesNotRestart() async {
    let fixture = MC4Connection([MC4Peer(.serviceUnavailable)])
    #expect(await fixture.failure() == "MCP server \"fake\" failed to connect: unavailable")
    #expect(fixture.opens == 1)
    await fixture.connection.close()
}

@Test func mc4InitializeTimeoutDoesNotRestart() async {
    let peer = MC4Peer(.ignoreInitialize)
    let fixture = MC4Connection([peer], timeout: 0.05)
    #expect(await fixture.failure() == "MCP server \"fake\" failed to connect: MCP request timed out after 50ms")
    #expect(await peer.methods == ["initialize"])
    #expect(fixture.opens == 1)
    await fixture.connection.close()
}

@Test func mc4DiscoveryTimeoutDoesNotRestart() async {
    let peer = MC4Peer(.ignoreDiscovery)
    let fixture = MC4Connection([peer], timeout: 0.05)
    #expect(await fixture.failure() == "MCP server \"fake\" failed to connect: MCP request timed out after 50ms")
    #expect(await peer.methods == ["initialize", "server/discover"])
    #expect(fixture.opens == 1)
    await fixture.connection.close()
}

@Test func mc4CompositeWithDiscoveryTimeoutDoesNotRestart() async {
    let fixture = MC4Connection([MC4Peer(.unknownThenIgnoreDiscovery)], timeout: 0.05)
    #expect(await fixture.failure() == "MCP server \"fake\" failed to connect: Unsupported protocol version")
    #expect(fixture.opens == 1)
    await fixture.connection.close()
}

@Test func mc4ShutdownAfterRejectionDoesNotRestart() async throws {
    let gate = MC4Gate()
    let peer = MC4Peer(.refuseDiscovery, closeGate: gate)
    let fixture = MC4Connection([peer])
    let opening = Task { await fixture.failure() }
    try #require(await mc4Eventually { await gate.waiting })
    let closing = Task { await fixture.connection.close() }
    try #require(await mc4Eventually { await fixture.connection.state == .closed })
    await gate.release()
    await closing.value
    #expect(await opening.value != nil)
    #expect(fixture.opens == 1)
    #expect(await fixture.connection.state == .closed)
}

@Test(arguments: [0.05, 30.0]) func mc4RetryOpeningBudget(_ timeout: Double) async {
    let fixture = MC4Connection([MC4Peer(.refuseDiscovery), MC4Peer(.ignoreDiscovery)], timeout: timeout)
    let expected = Duration.milliseconds(Int(min(timeout * 1_000, 10_000)))
    let start = ContinuousClock.now
    #expect(await fixture.failure() == mc4FirstFailure)
    let elapsed = start.duration(to: .now)
    #expect(elapsed >= expected)
    #expect(elapsed < expected + .seconds(3))
    #expect(fixture.opens == 2)
    await fixture.connection.close()
}

// A sleep ends when the test releases it or the watcher is cancelled.
// Virtual time moves independently so a test can set the stream lifetime.
private struct MC4Time: Sendable {
    private struct State {
        var now = Duration.zero
        var delays: [Duration] = []
        var pending: AsyncStream<Void>.Continuation?
        var cancelled = 0
    }
    private let state = LockedState(State())
    var delays: [Duration] { state.withLock { $0.delays } }
    var cancelled: Int { state.withLock { $0.cancelled } }
    var clock: McpRuntimeClock {
        McpRuntimeClock(now: { state.withLock { $0.now } }, sleep: { duration in
            let (stream, end) = AsyncStream<Void>.makeStream()
            state.withLock { $0.delays.append(duration); $0.pending = end }
            for await _ in stream {}
            if Task.isCancelled {
                state.withLock { $0.cancelled += 1; $0.pending = nil }
                throw CancellationError()
            }
        })
    }

    func advance(_ amount: Duration) { state.withLock { $0.now += amount } }
    func releaseSleep() {
        let end = state.withLock { let end = $0.pending; $0.pending = nil; return end }
        end?.finish()
    }

    func expectSleep(_ expected: [Duration]) async throws {
        try #require(await mc4Eventually { delays.count >= expected.count })
        #expect(delays == expected)
    }
}

private extension MC4Peer {
    func listenCount() -> Int { methods.filter { $0 == "subscriptions/listen" }.count }
    func waitForListen(_ count: Int = 1) async throws {
        try #require(await mc4Eventually { await self.listenCount() == count })
    }
}

@Test func mc4StatelessToolNotificationPublishesNewList() async throws {
    let peer = MC4Peer(listChanged: true)
    let fixture = MC4Connection([peer], mode: .stateless20260728)
    try await fixture.connection.connect()
    try await peer.waitForListen()
    let params = await peer.params("subscriptions/listen")?.value as? [String: Any]
    #expect(params?["notifications"] as? [String: Bool] == ["toolsListChanged": true])
    await peer.setTool("new")
    try await peer.notify("notifications/tools/list_changed")
    #expect(await mc4Eventually { await fixture.connection.tools.map(\.name) == ["new"] })
    #expect(await peer.methods == ["server/discover", "tools/list", "subscriptions/listen", "tools/list"])
    await fixture.connection.close()
}

@Test func mc4LegacyNotificationRefreshesWithoutListenOrRestart() async throws {
    let peer = MC4Peer(.legacy, listChanged: true)
    let fixture = MC4Connection([peer])
    try await fixture.connection.connect()
    await peer.setTool("legacy-change")
    try await peer.notify("notifications/tools/list_changed")
    #expect(await mc4Eventually { await fixture.connection.tools.map(\.name) == ["legacy-change"] })
    #expect(await peer.methods == ["initialize", "tools/list", "tools/list"])
    #expect(fixture.opens == 1)
    await fixture.connection.close()
}

@Test(arguments: [false, true]) func mc4DeclinedOrOmittedListFilterStops(_ omit: Bool) async throws {
    let time = MC4Time()
    let peer = MC4Peer(listChanged: true, listenPlan: [omit ? .omit : .decline])
    let fixture = MC4Connection([peer], mode: .stateless20260728)
    await fixture.connection.setClock(time.clock)
    try await fixture.connection.connect()
    try #require(await mc4Eventually { await peer.listenCancelled })
    await fixture.connection.close()
    #expect(await peer.listenCount() == 1)
    #expect(time.delays.isEmpty)
}

@Test func mc4WatchBacksOffAfterOpenFailureAndStreamEnds() async throws {
    let time = MC4Time()
    let peer = MC4Peer(listChanged: true, listenPlan: [.fail, .accept, .accept, .accept])
    let next = MC4Peer(listChanged: true)
    let fixture = MC4Connection([peer, next], mode: .stateless20260728)
    await fixture.connection.setClock(time.clock)
    try await fixture.connection.connect()
    let delays: [Duration] = [.seconds(1), .seconds(5), .seconds(30)]
    for (index, _) in delays.enumerated() {
        try await time.expectSleep(Array(delays.prefix(index + 1)))
        #expect(await peer.listenCount() == index + 1)
        let newTool = "tool-\(index)"
        await peer.setTool(newTool)
        time.releaseSleep()
        try await peer.waitForListen(index + 2)
        try #require(await mc4Eventually { await fixture.connection.tools.map(\.name) == [newTool] })
        // Exactly 30 seconds still counts as a short attempt.
        if index == 0 { time.advance(.seconds(30)) }
        try await peer.endListen()
    }
    try await Task.sleep(for: .milliseconds(25))
    #expect(time.delays == delays)
    #expect(await peer.listenCount() == 4)
    try await fixture.connection.reconnect()
    try await next.waitForListen()
    await fixture.connection.close()
    #expect(time.delays == delays)
}

@Test func mc4LongStreamResetsBackoffCount() async throws {
    let time = MC4Time()
    let peer = MC4Peer(listChanged: true)
    let fixture = MC4Connection([peer], mode: .stateless20260728)
    await fixture.connection.setClock(time.clock)
    try await fixture.connection.connect()
    try await peer.waitForListen()
    try await peer.endListen()
    try await time.expectSleep([.seconds(1)])
    time.releaseSleep()
    try await peer.waitForListen(2)
    time.advance(.milliseconds(30_001))
    try await peer.endListen()
    try await time.expectSleep([.seconds(1), .seconds(1)])
    await fixture.connection.close()
}

@Test(arguments: [false, true], [false, true])
func mc4CloseAndReplacementCancelListener(replace: Bool, beforeAcknowledgement: Bool) async throws {
    let time = MC4Time()
    let peer = MC4Peer(listChanged: true, listenPlan: beforeAcknowledgement ? [.pending] : [.fail, .accept])
    let next = MC4Peer(listChanged: true)
    let fixture = MC4Connection([peer, next], mode: .stateless20260728)
    await fixture.connection.setClock(time.clock)
    try await fixture.connection.connect()
    if beforeAcknowledgement {
        try await peer.waitForListen()
    } else {
        // A list after a reopen proves that the watcher has processed the acknowledgement.
        try await time.expectSleep([.seconds(1)])
        await peer.setTool("acknowledged")
        time.releaseSleep()
        try #require(await mc4Eventually { await fixture.connection.tools.map(\.name) == ["acknowledged"] })
    }
    if replace {
        try await fixture.connection.reconnect()
        try await next.waitForListen()
        #expect(await next.listenCancelled == false)
    }
    await fixture.connection.close()
    #expect(await peer.listenCancelled)
    #expect(await peer.closed)
    #expect(time.delays == (beforeAcknowledgement ? [] : [.seconds(1)]))
}

@Test(arguments: [false, true])
func mc4CloseAndReplacementCancelBackoff(_ replace: Bool) async throws {
    let time = MC4Time()
    let peer = MC4Peer(listChanged: true, listenPlan: [.fail])
    let next = MC4Peer(listChanged: true)
    let fixture = MC4Connection([peer, next], mode: .stateless20260728)
    await fixture.connection.setClock(time.clock)
    try await fixture.connection.connect()
    try await time.expectSleep([.seconds(1)])
    if replace {
        try await fixture.connection.reconnect()
        try await next.waitForListen()
    }
    await fixture.connection.close()
    #expect(await mc4Eventually { time.cancelled == 1 })
    #expect(await peer.listenCount() == 1)
}

@Test func mc4ReplacedClientCannotPublishCompletedList() async throws {
    let published = LockedState<[[String]]>([])
    let gate = MC4Gate()
    let fixture = MC4Connection([MC4Peer(toolName: "old"), MC4Peer(toolName: "new")],
        mode: .stateless20260728, onTools: { connection in
            let names = await connection.tools.map(\.name)
            published.withLock { $0.append(names) }
        })
    try await fixture.connection.connect()
    let old = try #require(await fixture.connection.client)
    let refresh = Task {
        await fixture.connection.refreshTools(for: old) { client in
            let tools = try await client.listAllTools()
            await gate.wait()
            return tools
        }
    }
    try #require(await mc4Eventually { await gate.waiting })
    try await fixture.connection.reconnect()
    await gate.release()
    await refresh.value
    #expect(await fixture.connection.tools.map(\.name) == ["new"])
    #expect(published.withLock { $0 } == [["old"], ["new"]])
    await fixture.connection.close()
}

@Test func mc4HTTPStillRetriesTransientFailures() async throws {
    let time = MC4Time()
    let fixture = MC4Connection([MC4Peer(.serviceUnavailable), MC4Peer(.serviceUnavailable), MC4Peer(.legacy)], http: true)
    await fixture.connection.setClock(time.clock)
    let opening = Task { try await fixture.connection.connect() }
    try await time.expectSleep([.milliseconds(250)])
    #expect(fixture.opens == 1)
    time.releaseSleep()
    try await time.expectSleep([.milliseconds(250), .milliseconds(1_000)])
    #expect(fixture.opens == 2)
    time.releaseSleep()
    try await opening.value
    #expect(fixture.opens == 3)
    await fixture.connection.close()
}

#if os(macOS)
@Test(arguments: [false, true])
func mc4FailureUsesOnlyFinalStderrTail(_ secondWritesStderr: Bool) async {
    let first = #"""
    printf 'first process stderr\n' >&2
    IFS= read -r line
    id=$(printf '%s\n' "$line" | sed -E 's/.*"id":[[:space:]]*([0-9]+).*/\1/')
    printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32022,"message":"Unsupported protocol version"}}\n' "$id"
    IFS= read -r line
    id=$(printf '%s\n' "$line" | sed -E 's/.*"id":[[:space:]]*([0-9]+).*/\1/')
    printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32600,"message":"This connection serves the handshake protocol era"}}\n' "$id"
    cat >/dev/null
    """#
    let second = #"""
    IFS= read -r line
    id=$(printf '%s\n' "$line" | sed -E 's/.*"id":[[:space:]]*([0-9]+).*/\1/')
    printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Unknown method"}}\n' "$id"
    cat >/dev/null
    """#
    let tail = String(repeating: "s", count: 1_998) + "🌿"
    let output = secondWritesStderr ? "printf 'discard\(tail)\\n' >&2\n" : ""
    let count = LockedState(0)
    let config = McpServerConfig(command: "unused", timeout: 2)
    let connection = McpServerConnection(entry: .init(name: "fake", config: config, source: "test", scope: .extension),
        cwd: mc4Workspace, createTransport: { _, _, _ in
            let index = count.withLock { $0 += 1; return $0 }
            return StdioTransport(command: "/bin/sh", args: ["-c", index == 1 ? first : output + second])
        }, credentials: .init(backend: InMemoryAuthStorageBackend()))
    let expected = mc4FirstFailure + (secondWritesStderr ? "\n" + tail : "")
    do {
        try await connection.connect()
        Issue.record("Expected the second discovery request to fail")
    } catch {
        #expect(error.localizedDescription == expected)
    }
    #expect(count.withLock { $0 } == 2)
    await connection.close()
}
#endif

@Test func mc4OptionalTemplatesAcceptDataBearingMethodNotFound() async throws {
    let fixture = MC4Connection([MC4Peer()], mode: .stateless20260728)
    try await fixture.connection.connect()
    let page = try await fixture.connection.resourceTemplatesPage()
    #expect(page.resourceTemplates.isEmpty)
    #expect(page.nextCursor == nil)
    let all = try await fixture.connection.allResourceTemplates()
    #expect(all.isEmpty)
    await fixture.connection.close()
}
