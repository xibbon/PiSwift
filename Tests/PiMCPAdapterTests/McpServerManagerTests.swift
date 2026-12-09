import Foundation
import Testing
import PiSwiftAI
@testable import PiMCPAdapter

@Suite("MCP Server Manager")
struct McpServerManagerTests {
    @Test("resolves command secrets only when a connection needs them", .timeLimit(.minutes(1)))
    func resolvesCommandSecrets() async throws {
        #expect(try await resolveCommandSecret("!!literal", context: "test") == "!literal")
        #expect(try await resolveCommandSecret("!printf token", context: "test") == "token")
        await #expect(throws: McpError.self) {
            _ = try await resolveCommandSecret("!printf ''", context: "test")
        }
        await #expect(throws: McpError.self) {
            _ = try await resolveCommandSecret("!yes x | head -c 1048577", context: "test")
        }
    }

    @Test("shares one connection attempt and records an unexpected close", .timeLimit(.minutes(1)))
    func sharesConnectionAttempt() async throws {
        let factory = CountingTransportFactory()
        let manager = McpServerManager(transportFactory: { _, _ in
            await factory.makeTransport()
        })
        let definition = ServerEntry(command: "test-server")

        async let first = manager.connect(name: "demo", definition: definition)
        async let second = manager.connect(name: "demo", definition: definition)
        let connections = try await [first, second]

        #expect(connections[0].client.connectionID == connections[1].client.connectionID)
        #expect(await factory.createdCount() == 1)
        #expect(await manager.isConnected(name: "demo"))

        let transport = try #require(await factory.lastTransport())
        await transport.finish()
        #expect(try await eventuallyNotConnected(manager, name: "demo"))
        await manager.closeAll()
    }

    @Test("retries only a proven terminated HTTP session once", .timeLimit(.minutes(1)))
    func retriesTerminatedHttpSession() async throws {
        let factory = CountingTransportFactory()
        let manager = McpServerManager(transportFactory: { _, _ in
            await factory.makeTransport()
        })
        let definition = ServerEntry(command: "test-server")
        _ = try await manager.connect(name: "demo", definition: definition)
        let operation = RecoveryOperation()

        let value: String = try await manager.withSessionRecovery(name: "demo") { _ in
            try await operation.run()
        }

        #expect(value == "retried")
        #expect(await operation.count() == 2)
        #expect(await factory.createdCount() == 2)
        await manager.closeAll()
    }

    @Test("falls back to the legacy SSE transport for remote servers", .timeLimit(.minutes(1)))
    func fallsBackToLegacySSE() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LegacySSEURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let transport = HttpTransport(
            url: try #require(URL(string: "http://mcp-legacy.test/sse")),
            session: session
        )

        try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#.utf8))
        let response = try await transport.receive()
        let object = try #require(try JSONSerialization.jsonObject(with: response) as? [String: Any])
        #expect(object["id"] as? Int == 1)
        #expect((object["result"] as? [String: Any])?["legacy"] as? Bool == true)
        await transport.close()
    }

    @Test("skips optional lists that the server does not advertise", .timeLimit(.minutes(1)))
    func skipsUnadvertisedOptionalLists() async throws {
        let transport = ManagerTransport(messages: [
            Data(#"{"jsonrpc":"2.0","id":1,"result":{"capabilities":{"tools":{}}}}"#.utf8),
            Data(#"{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}"#.utf8),
        ])
        let manager = McpServerManager(transportFactory: { _, _ in transport })

        let connection = try await manager.connect(name: "tools-only", definition: ServerEntry(command: "test"))
        #expect(connection.resources.isEmpty)
        #expect(connection.prompts.isEmpty)
        #expect(await transport.sentMethods() == ["initialize", "notifications/initialized", "tools/list"])
        await manager.closeAll()
    }

    @Test("keeps prompt-discovery failure separate from an empty prompt list", .timeLimit(.minutes(1)))
    func recordsPromptDiscoveryFailure() async throws {
        let transport = ManagerTransport(messages: [
            Data(#"{"jsonrpc":"2.0","id":1,"result":{"capabilities":{"tools":{},"prompts":{}}}}"#.utf8),
            Data(#"{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}"#.utf8),
            Data(#"{"jsonrpc":"2.0","id":3,"error":{"code":-32601,"message":"prompts unavailable"}}"#.utf8),
        ])
        let manager = McpServerManager(transportFactory: { _, _ in transport })

        let connection = try await manager.connect(name: "prompt-failure", definition: ServerEntry(command: "test"))
        #expect(connection.prompts.isEmpty)
        #expect(connection.promptDiscoveryFailed)
        await manager.closeAll()
    }
}

private final class LegacySSEURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "mcp-legacy.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let status: Int
        let headers: [String: String]
        let body: Data
        switch (request.httpMethod, url.path) {
        case ("POST", "/sse"):
            status = 405
            headers = ["Content-Type": "text/plain"]
            body = Data("Method not allowed".utf8)
        case ("GET", "/sse"):
            status = 200
            headers = ["Content-Type": "text/event-stream"]
            body = Data("event: endpoint\ndata: /message\n\n".utf8)
        case ("POST", "/message"):
            status = 202
            headers = ["Content-Type": "application/json"]
            body = Data(#"{"jsonrpc":"2.0","id":1,"result":{"legacy":true}}"#.utf8)
        default:
            status = 404
            headers = ["Content-Type": "text/plain"]
            body = Data()
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty {
            client?.urlProtocol(self, didLoad: body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private actor CountingTransportFactory {
    private var created: [ManagerTransport] = []

    func makeTransport() -> ManagerTransport {
        let transport = ManagerTransport(messages: [
            Data(#"{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}"#.utf8),
            Data(#"{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}"#.utf8),
            Data(#"{"jsonrpc":"2.0","id":3,"result":{"resources":[]}}"#.utf8),
            Data(#"{"jsonrpc":"2.0","id":4,"result":{"prompts":[]}}"#.utf8),
        ])
        created.append(transport)
        return transport
    }

    func createdCount() -> Int { created.count }
    func lastTransport() -> ManagerTransport? { created.last }
}

private actor ManagerTransport: McpSessionAwareTransport {
    private var responses: [Int: Data] = [:]
    private var ready: [Data] = []
    private var waiter: CheckedContinuation<Data, any Error>?
    private var methods: [String] = []

    init(messages: [Data]) {
        for message in messages {
            guard let object = try? JSONSerialization.jsonObject(with: message) as? [String: Any],
                  let id = object["id"] as? Int else { continue }
            responses[id] = message
        }
    }

    func send(_ data: Data) async throws {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let method = object["method"] as? String {
            methods.append(method)
        }
        guard let id = object["id"] as? Int,
              let response = responses.removeValue(forKey: id) else { return }
        if let waiter {
            waiter.resume(returning: response)
            self.waiter = nil
        } else {
            ready.append(response)
        }
    }

    func receive() async throws -> Data {
        if !ready.isEmpty { return ready.removeFirst() }
        return try await withCheckedThrowingContinuation { continuation in
            waiter = continuation
        }
    }

    func finish() {
        waiter?.resume(throwing: McpError.transportClosed)
        waiter = nil
    }

    func close() async { finish() }
    func hasSessionIdentifier() -> Bool { true }
    func sentMethods() -> [String] { methods }
}

private actor RecoveryOperation {
    private var attempts = 0

    func run() throws -> String {
        attempts += 1
        if attempts == 1 {
            throw McpError.protocolError("HTTP 404: MCP session does not exist")
        }
        return "retried"
    }

    func count() -> Int { attempts }
}

private func eventuallyNotConnected(_ manager: McpServerManager, name: String) async throws -> Bool {
    for _ in 0..<100 {
        if !(await manager.isConnected(name: name)) { return true }
        try await Task.sleep(for: .milliseconds(5))
    }
    return false
}

private actor MetadataPeer: McpTransport {
    private let (client, server) = InMemoryTransport.pair()
    private let legacy: Bool
    private let capabilities: [String: [String: Bool]]
    private let accepted: [String: Bool]?
    private let acknowledgeListen: Bool
    private var listenID: JsonRpcId?
    private var signal: CancellationToken?
    private var version = 1
    private(set) var methods: [String] = []
    private(set) var filters: [[String: Bool]] = []
    var listenCancelled: Bool { signal?.isCancelled == true }

    init(legacy: Bool = false, capabilities: [String: [String: Bool]] = [
        "tools": ["listChanged": true], "prompts": ["listChanged": true], "resources": ["listChanged": true],
    ], accepted: [String: Bool]? = nil, acknowledgeListen: Bool = true) {
        self.legacy = legacy
        self.capabilities = capabilities
        self.accepted = accepted
        self.acknowledgeListen = acknowledgeListen
    }

    func receive() async throws -> Data { try await client.receive() }
    func close() async { await client.close() }
    func advance() { version += 1 }

    func notify(_ method: String, params: AnyCodable? = nil) async throws {
        try await server.send(JsonRpc.encodeNotificationToLine(.init(method: method, params: params)))
    }

    func endListen() async throws {
        let id = try #require(listenID)
        try await reply(.init(id: id, result: AnyCodable([String: Bool]()), error: nil))
    }

    private func reply(_ response: JsonRpcServerResponse) async throws {
        try await server.send(JsonRpc.encodeServerResponseToLine(response))
    }

    func send(_ data: Data) async throws {
        try await send(data, options: .init())
    }

    func send(_ data: Data, options: McpTransportSendOptions) async throws {
        guard case .request(let request) = try JsonRpc.decodeIncoming(data) else { return }
        methods.append(request.method)
        let result: [String: Any]
        switch request.method {
        case "initialize":
            if !legacy {
                try await reply(.init(id: request.id, result: nil, error: .init(code: -32022, message: "Use discovery")))
                return
            }
            result = ["protocolVersion": LATEST_PROTOCOL_VERSION, "capabilities": capabilities]
        case "server/discover":
            result = ["supportedVersions": [STATELESS_PROTOCOL_VERSION], "capabilities": capabilities]
        case "tools/list":
            result = ["tools": [["name": "tool-\(version)", "inputSchema": ["type": "object"]]]]
        case "prompts/list":
            result = ["prompts": [["name": "prompt-\(version)"]]]
        case "resources/list":
            result = ["resources": [["name": "resource-\(version)", "uri": "file:///\(version)"]]]
        case "subscriptions/listen":
            let params = try #require(request.params?.value as? [String: Any])
            let flags = try #require(params["notifications"] as? [String: Bool])
            filters.append(flags)
            listenID = request.id
            signal = options.signal
            guard acknowledgeListen else { return }
            guard case .integer(let id) = request.id else { throw McpError.protocolError("Expected an integer ID") }
            try await notify("notifications/subscriptions/acknowledged", params: AnyCodable([
                "_meta": ["io.modelcontextprotocol/subscriptionId": id], "notifications": accepted ?? flags,
            ] as [String: Any]))
            return
        default:
            throw McpError.protocolError("Unexpected method \(request.method)")
        }
        try await reply(.init(id: request.id, result: AnyCodable(result), error: nil))
    }
}

private func metadataEventually(_ check: @Sendable () async -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + .seconds(3)
    while ContinuousClock.now < deadline {
        if await check() { return true }
        try await Task.sleep(for: .milliseconds(5))
    }
    return await check()
}

extension McpServerManagerTests {
    @Test("The adapter refreshes all three metadata lists", arguments: [McpProtocolMode.auto, .stateless20260728])
    func tracksAdvertisedLists(mode: McpProtocolMode) async throws {
        let peer = MetadataPeer()
        let manager = McpServerManager(transportFactory: { _, _ in peer })
        let lastChange = LockedState<ServerConnection?>(nil)
        await manager.setMetadataChangedHandler { _, connection in lastChange.withLock { $0 = connection } }
        let definition = ServerEntry(command: "test", protocolMode: mode)
        let connection = try await manager.connect(name: "demo", definition: definition)
        #expect(await connection.client.negotiatedProtocolVersion() == STATELESS_PROTOCOL_VERSION)
        try #require(try await metadataEventually { await peer.filters.count == 1 })
        let opening = mode == .auto ? ["initialize", "server/discover"] : ["server/discover"]
        #expect(await Array(peer.methods.prefix(opening.count)) == opening)
        #expect(await peer.filters == [["toolsListChanged": true, "promptsListChanged": true, "resourcesListChanged": true]])

        await peer.advance()
        try await peer.notify("notifications/tools/list_changed")
        try #require(try await metadataEventually { lastChange.withLock { $0?.tools.first?.name == "tool-2" } })
        await peer.advance()
        try await peer.notify("notifications/prompts/list_changed")
        try #require(try await metadataEventually { lastChange.withLock { $0?.prompts.first?.name == "prompt-3" } })
        await peer.advance()
        try await peer.notify("notifications/resources/list_changed")
        try #require(try await metadataEventually { lastChange.withLock { $0?.resources.first?.name == "resource-4" } })
        #expect(await manager.getConnection(name: "demo")?.resources.first?.uri == "file:///4")
        await manager.closeAll()
        #expect(await peer.listenCancelled)
    }

    @Test("A legacy notification refreshes metadata without a listen request")
    func legacyListNotification() async throws {
        let peer = MetadataPeer(legacy: true)
        let manager = McpServerManager(transportFactory: { _, _ in peer })
        _ = try await manager.connect(name: "demo", definition: ServerEntry(command: "test"))
        await peer.advance()
        try await peer.notify("notifications/prompts/list_changed")
        #expect(try await metadataEventually { await manager.getConnection(name: "demo")?.prompts.first?.name == "prompt-2" })
        #expect(await peer.filters.isEmpty)
        await manager.closeAll()
    }

    @Test("Subscribe only to the lists the adapter and the server support")
    func selectsSupportedLists() async throws {
        let peer = MetadataPeer(capabilities: ["prompts": ["listChanged": true], "resources": ["listChanged": true]])
        let manager = McpServerManager(transportFactory: { _, _ in peer })
        let definition = ServerEntry(command: "test", exposeResources: false, protocolMode: .stateless20260728)
        _ = try await manager.connect(name: "demo", definition: definition)
        try #require(try await metadataEventually { await peer.filters.count == 1 })
        #expect(await peer.filters == [["promptsListChanged": true]])
        #expect(await peer.methods == ["server/discover", "prompts/list", "subscriptions/listen"])
        await manager.closeAll()
    }

    @Test("A server can decline every requested list")
    func stopsOnDeclinedLists() async throws {
        let peer = MetadataPeer(accepted: ["toolsListChanged": false])
        let manager = McpServerManager(transportFactory: { _, _ in peer })
        _ = try await manager.connect(name: "demo", definition: ServerEntry(command: "test", protocolMode: .stateless20260728))
        #expect(try await metadataEventually { await peer.listenCancelled })
        #expect(await manager.isConnected(name: "demo"))
        await manager.closeAll()
    }
}

// The test controls the stream lifetime and releases each retry wait.
private struct MetadataClock: Sendable {
    private struct State {
        var now = Duration.zero
        var delays: [Duration] = []
        var waiter: AsyncStream<Void>.Continuation?
    }
    private let state = LockedState(State())
    var delays: [Duration] { state.withLock { $0.delays } }
    var waiting: Bool { state.withLock { $0.waiter != nil } }

    var clock: McpMetadataWatchClock {
        McpMetadataWatchClock(now: { state.withLock { $0.now } }, sleep: { delay in
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            state.withLock {
                $0.delays.append(delay)
                $0.waiter = continuation
            }
            for await _ in stream {}
            state.withLock { $0.waiter = nil }
            try Task.checkCancellation()
        })
    }

    func advance(_ duration: Duration) { state.withLock { $0.now += duration } }
    func release() { state.withLock { $0.waiter }?.finish() }
}

extension McpServerManagerTests {
    @Test("Retry waits reset after a long stream and stop after three short retries")
    func reopensAcceptedLists() async throws {
        let peer = MetadataPeer(accepted: ["promptsListChanged": true])
        let manager = McpServerManager(transportFactory: { _, _ in peer })
        let time = MetadataClock()
        await manager.setMetadataWatchClock(time.clock)
        _ = try await manager.connect(name: "demo", definition: ServerEntry(command: "test", protocolMode: .stateless20260728))
        try #require(try await metadataEventually { await peer.filters.count == 1 })

        let expected: [Duration] = [.seconds(1), .seconds(5), .seconds(1), .seconds(5), .seconds(30)]
        for (index, _) in expected.enumerated() {
            // Only a stream that exceeds 30 seconds resets the retry count.
            if index == 1 { time.advance(.seconds(30)) }
            if index == 2 { time.advance(.milliseconds(30_001)) }
            await peer.advance()
            try await peer.endListen()
            try #require(try await metadataEventually { time.delays.count == index + 1 })
            #expect(time.delays == Array(expected.prefix(index + 1)))
            time.release()
            let name = "prompt-\(index + 2)"
            try #require(try await metadataEventually { await manager.getConnection(name: "demo")?.prompts.first?.name == name })
        }
        try await peer.endListen()
        try #require(try await metadataEventually { await peer.listenCancelled })
        #expect(time.delays == expected)
        #expect(await peer.filters.count == 6)
        let methods = await peer.methods
        #expect(methods.filter { $0 == "tools/list" }.count == 1)
        #expect(methods.filter { $0 == "resources/list" }.count == 1)
        await manager.closeAll()
    }

    @Test("Closing a connection cancels a pending listen or its retry wait", arguments: [false, true])
    func cancelsWatchOnClose(duringBackoff: Bool) async throws {
        let peer = MetadataPeer(acknowledgeListen: false)
        let manager = McpServerManager(transportFactory: { _, _ in peer })
        let time = MetadataClock()
        await manager.setMetadataWatchClock(time.clock)
        _ = try await manager.connect(name: "demo", definition: ServerEntry(command: "test", protocolMode: .stateless20260728))
        try #require(try await metadataEventually { await peer.filters.count == 1 })
        if duringBackoff {
            // End the listen before acknowledgement. The open fails.
            try await peer.endListen()
            try #require(try await metadataEventually { time.waiting })
            #expect(time.delays == [.seconds(1)])
        }
        await manager.close(name: "demo")
        #expect(try await metadataEventually { !time.waiting })
        #expect(await peer.listenCancelled)
        #expect(await peer.filters.count == 1)
    }
}

#if os(macOS)
extension McpServerManagerTests {
    @Test("The runtime publishes a prompt change and dispatches embedded host requests", .timeLimit(.minutes(1)))
    func publishesPromptToHost() async throws {
        // A real stdio peer sends a list change as soon as it acknowledges the listen.
        let script = #"""
        read_request() {
            IFS= read -r request || exit 1
            id=$(printf '%s' "$request" | sed -E 's/.*"id":[[:space:]]*([0-9]+).*/\1/')
        }
        reply() { printf '{"jsonrpc":"2.0","id":%s,"result":%s}\n' "$id" "$1"; }
        read_request
        case "$request" in *'"sampling"'*) ;; *) exit 1 ;; esac
        case "$request" in *'"elicitation"'*) ;; *) exit 1 ;; esac
        reply '{"supportedVersions":["2026-07-28"],"capabilities":{"prompts":{"listChanged":true}}}'
        read_request
        reply '{"prompts":[{"name":"old"}]}'
        read_request
        printf '{"jsonrpc":"2.0","method":"notifications/subscriptions/acknowledged","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":%s},"notifications":{"promptsListChanged":true}}}\n' "$id"
        printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/prompts/list_changed"}'
        read_request
        reply '{"prompts":[{"name":"new"}]}'
        read_request
        reply '{"resultType":"input_required","inputRequests":{"sample":{"method":"sampling/createMessage"},"form":{"method":"elicitation/create"}}}'
        read_request
        case "$request" in *'"inputResponses"'*) ;; *) exit 1 ;; esac
        reply '{"resultType":"complete","messages":[{"role":"user","content":{"type":"text","text":"ready"}}]}'
        cat >/dev/null
        """#
        let definition = ServerEntry(command: "/bin/sh", args: ["-c", script],
                                     requestTimeoutMs: 3_000, protocolMode: .stateless20260728)
        let config = McpConfig(mcpServers: ["demo": definition],
                               settings: .init(sampling: true, elicitation: true))
        let calls = LockedState<[String]>([])
        let store = InMemoryMcpMetadataStore()
        let runtime = McpAdapterRuntime(options: .init(config: config, metadataStore: store,
            serverRequestHandler: { method, _ in
                calls.withLock { $0.append(method) }
                return AnyCodable(["reply": method])
            }))
        do {
            _ = try await runtime.connect(serverName: "demo")
            try #require(try await metadataEventually {
                await runtime.metadataCache().servers["demo"]?.prompts.first?.name == "new"
            })
            #expect(try await runtime.listPrompts(serverName: "demo").map(\.name) == ["new"])
            let result = try await runtime.getPrompt(serverName: "demo", name: "new")
            #expect(result.messages.first?.content.first?.text == "ready")
            #expect(calls.withLock { $0.sorted() } == ["elicitation/create", "sampling/createMessage"])
        } catch {
            await runtime.shutdown()
            throw error
        }
        await runtime.shutdown()
        #expect(await store.load()?.servers["demo"]?.prompts.first?.name == "new")
    }
}
#endif
