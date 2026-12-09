import Foundation
import PiSwiftAI
import Testing
@testable import PiSwiftMCP

private enum Reply: Sendable {
    case result(AnyCodable)
    case delayed(AnyCodable, Duration)
    case error(JsonRpcError)
    case sendFailure(any Error)
    case disconnect
    case silent

    static let rejection = Self.error(.init(code: -32022, message: "Unsupported protocol version: 2025-11-25"))
    static let discovery = Self.result(AnyCodable([
        "supportedVersions": [STATELESS_PROTOCOL_VERSION],
        "capabilities": ["tools": [:]],
        "instructions": "Stateless tools.",
        "_meta": ["io.modelcontextprotocol/serverInfo": ["name": "stateless-server", "version": "3.0.0"]],
    ] as [String: Any]))

    static func selection(_ version: String) -> Self {
        .result(AnyCodable([
            "protocolVersion": version, "capabilities": [:], "serverInfo": ["name": "server", "version": "1"],
        ] as [String: Any]))
    }
}

/// Record the wire messages and answer each method in the specified order.
private actor ConnectionPeer: McpTransport {
    private let (reader, writer) = InMemoryTransport.pair()
    private var replies: [String: [Reply]]
    private var version: String?
    private(set) var methods: [String] = []
    private(set) var requests: [JsonRpcRequest] = []
    private(set) var versionsAtSend: [String?] = []
    private(set) var starts = 0
    private(set) var closes = 0

    init(initialize: Reply = .rejection, discovery: [Reply] = [.discovery], other: [String: [Reply]] = [:]) {
        replies = other
        replies["initialize"] = [initialize]
        replies["server/discover"] = discovery
    }

    func start() { starts += 1 }
    func setProtocolVersion(_ value: String) { version = value }
    func receive() async throws -> Data { try await reader.receive() }
    func close() async {
        closes += 1
        await reader.close()
    }

    func send(_ data: Data) async throws {
        switch try JsonRpc.decodeIncoming(data) {
        case .notification(let note):
            methods.append(note.method)
        case .response:
            break
        case .request(let request):
            methods.append(request.method)
            requests.append(request)
            versionsAtSend.append(version)
            let reply = replies[request.method]?.first
            if reply != nil { replies[request.method]?.removeFirst() }
            let response: JsonRpcServerResponse
            switch reply {
            case .result(let value):
                response = .init(id: request.id, result: value, error: nil)
            case .delayed(let value, let delay):
                try await Task.sleep(for: delay)
                response = .init(id: request.id, result: value, error: nil)
            case .error(let error):
                response = .init(id: request.id, result: nil, error: error)
            case .sendFailure(let error):
                throw error
            case .disconnect:
                await writer.close()
                return
            case .silent:
                return
            case nil:
                response = .init(id: request.id, result: nil,
                                 error: .init(code: -32601, message: "Method not found: \(request.method)"))
            }
            try await writer.send(JsonRpc.encodeServerResponseToLine(response))
        }
    }
}

@Suite("Stateless MCP connection", .timeLimit(.minutes(1)))
struct StatelessConnectionTests {
    @Test func discoverAfterRejection() async throws {
        let peer = ConnectionPeer(other: ["tools/list": [.result(AnyCodable(["tools": []]))]])
        let client = McpClient(roots: [.init(uri: "file:///workspace")],
                               clientInfo: .init(name: "test-client", version: "1.0.0", title: "Test"),
                               logLevel: .info)
        try await client.connect(transport: peer)
        #expect(await client.negotiatedProtocolVersion() == STATELESS_PROTOCOL_VERSION)
        #expect(await client.serverImplementation() == AnyCodable(["name": "stateless-server", "version": "3.0.0"]))
        #expect(await client.advertisedServerCapabilities() == AnyCodable(["tools": [String: String]()]))
        #expect(await client.serverInstructions() == "Stateless tools.")
        _ = try await client.listTools()
        #expect(peer.sendsHeaders == false)
        #expect(await peer.starts == 1)
        #expect(await peer.methods == ["initialize", "server/discover", "tools/list"])
        #expect(await peer.versionsAtSend == [nil, STATELESS_PROTOCOL_VERSION, STATELESS_PROTOCOL_VERSION])
        let requests = await peer.requests
        #expect(requests.map(\.id) == [.integer(1), .integer(2), .integer(3)])
        let identity = ["name": "test-client", "version": "1.0.0", "title": "Test"]
        let capabilities = ["roots": [String: String]()]
        #expect(requests.first?.params == AnyCodable([
            "protocolVersion": LATEST_PROTOCOL_VERSION, "clientInfo": identity, "capabilities": capabilities,
        ] as [String: Any]))
        let expected = AnyCodable(["_meta": [
            "io.modelcontextprotocol/protocolVersion": STATELESS_PROTOCOL_VERSION,
            "io.modelcontextprotocol/clientInfo": identity, "io.modelcontextprotocol/clientCapabilities": capabilities,
            "io.modelcontextprotocol/logLevel": "info",
        ] as [String: Any]])
        #expect(requests.dropFirst().allSatisfy { $0.params == expected })
        await client.close()
    }

    @Test func forcedStateless() async throws {
        let peer = ConnectionPeer()
        let client = McpClient(protocolMode: .stateless20260728)
        try await client.connect(transport: peer)
        #expect(await peer.methods == ["server/discover"])
        #expect(await client.negotiatedProtocolVersion() == STATELESS_PROTOCOL_VERSION)
        await client.close()

        let legacyPeer = ConnectionPeer(discovery: [])
        let pinned = McpClient(protocolMode: .stateless20260728)
        await #expect(throws: McpError.rpcError(code: -32601, message: "Method not found: server/discover")) {
            try await pinned.connect(transport: legacyPeer)
        }
        #expect(await legacyPeer.methods == ["server/discover"])
        #expect(await legacyPeer.closes == 1)
    }

    @Test(arguments: [true, false])
    func unknownRejection(silentDiscovery: Bool) async throws {
        let error = McpError.rpcError(code: -32600, message: "bad initialize")
        let peer = ConnectionPeer(initialize: .error(.init(code: -32600, message: "bad initialize")),
                                  discovery: silentDiscovery ? [.silent] : [])
        let client = McpClient(requestTimeoutMs: 200)
        do {
            try await client.connect(transport: peer)
            Issue.record("Expected both opening requests to fail")
        } catch let failure as McpInitializeRejectedError {
            #expect(failure.message == "bad initialize")
            #expect(failure.rejection as? McpError == error)
            if silentDiscovery {
                #expect(failure.discoverError as? McpError == .timeout)
            } else {
                #expect(failure.discoverError as? McpError == .rpcError(code: -32601, message: "Method not found: server/discover"))
            }
        }
        #expect(await peer.requests.map(\.method) == ["initialize", "server/discover"])
        #expect(await peer.closes == 1)
    }

    @Test func statelessVersionInInitialize() async throws {
        let peer = ConnectionPeer(initialize: .selection(STATELESS_PROTOCOL_VERSION))
        let client = McpClient()
        try await client.connect(transport: peer)
        #expect(await client.negotiatedProtocolVersion() == STATELESS_PROTOCOL_VERSION)
        #expect(await peer.methods == ["initialize", "server/discover"])
        await client.close()
    }

    @Test(arguments: [-32020, -32021, -32022])
    func provenRejectionUsesDiscoveryMessage(code: Int) async throws {
        let reason = "Missing required client capability: elicitation"
        let peer = ConnectionPeer(initialize: .error(.init(code: code, message: "stateless required")),
                                  discovery: [.error(.init(code: -32021, message: reason, data: AnyCodable(["required": true])))])
        let client = McpClient()
        do {
            try await client.connect(transport: peer)
            Issue.record("Expected a discovery rejection")
        } catch let failure as McpInitializeRejectedError {
            #expect(failure.message == reason)
            #expect(failure.rejection as? McpError == .rpcError(code: code, message: "stateless required"))
            let discovery = try #require(failure.discoverError as? McpRPCResponseError)
            #expect(discovery.message == reason)
            #expect(discovery.code == -32021)
            #expect(discovery.data == AnyCodable(["required": true]))
        }
    }

    @Test(arguments: [false, true])
    func disconnectAfterProof(brokenPipe: Bool) async throws {
        let reply: Reply = brokenPipe ? .sendFailure(POSIXError(.EPIPE)) : .disconnect
        let peer = ConnectionPeer(discovery: [reply])
        let client = McpClient()
        do {
            try await client.connect(transport: peer)
            Issue.record("Expected a closed transport")
        } catch let failure as McpInitializeRejectedError {
            #expect(failure.message == "Unsupported protocol version: 2025-11-25")
            #expect(failure.rejection as? McpError == .rpcError(code: -32022, message: failure.message))
            if brokenPipe {
                #expect((failure.discoverError as? POSIXError)?.code == .EPIPE)
            } else {
                #expect(failure.discoverError as? McpError == .connectionClosed)
            }
        }
    }

    @Test(arguments: [McpProtocolMode.auto, .stateless20260728])
    func openingTimeout(mode: McpProtocolMode) async throws {
        let peer = ConnectionPeer(initialize: .silent, discovery: [.silent])
        let client = McpClient(requestTimeoutMs: 60_000, protocolMode: mode, connectTimeoutMs: 20)
        await #expect(throws: McpError.requestTimeout(20)) { try await client.connect(transport: peer) }
        #expect(await peer.requests.map(\.method) == [mode == .auto ? "initialize" : "server/discover"])
        #expect(await peer.closes == 1)
    }

    @Test(arguments: [Int?.none, 0, -1])
    func nonpositiveTimeoutStillBoundsInitialize(connectTimeout: Int?) async {
        let peer = ConnectionPeer(initialize: .silent)
        let client = McpClient.$defaultOpeningTimeoutMs.withValue(25) {
            McpClient(requestTimeoutMs: 0, connectTimeoutMs: connectTimeout)
        }
        // Close the silent peer if the client fails to set a timer.
        let watchdog = Task {
            try await Task.sleep(for: .milliseconds(350))
            await peer.close()
        }
        defer { watchdog.cancel() }
        let error: McpError = connectTimeout == nil ? .timeout : .requestTimeout(25)
        await #expect(throws: error) { try await client.connect(transport: peer) }
        #expect(await peer.requests.map(\.method) == ["initialize"])
    }

    @Test func unansweredInitialize() async throws {
        let peer = ConnectionPeer(initialize: .silent)
        let client = McpClient(requestTimeoutMs: 20)
        await #expect(throws: McpError.timeout) { try await client.connect(transport: peer) }
        #expect(await peer.methods == ["initialize"])
    }

    @Test(arguments: [McpProtocolMode.auto, .stateless20260728])
    func unsupportedDiscovery(mode: McpProtocolMode) async throws {
        let peer = ConnectionPeer(discovery: [.result(AnyCodable([
            "supportedVersions": ["2027-01-01", "future"], "capabilities": [:],
        ] as [String: Any]))])
        let client = McpClient(protocolMode: mode)
        do {
            try await client.connect(transport: peer)
            Issue.record("Expected an unsupported revision error")
        } catch {
            #expect(!(error is McpInitializeRejectedError))
            #expect(error.localizedDescription == "MCP server supports none of this client's protocol versions: 2027-01-01,future")
        }
        #expect(await client.negotiatedProtocolVersion() == nil)
        #expect(await client.advertisedServerCapabilities() == nil)
    }

    @Test(arguments: [true, false])
    func pingUsesNegotiatedMethod(stateless: Bool) async throws {
        let peer = ConnectionPeer(initialize: stateless ? .rejection : .selection(LATEST_PROTOCOL_VERSION),
                                  discovery: [.discovery, .result(AnyCodable([String: String]()))],
                                  other: ["ping": [.result(AnyCodable([String: String]()))]])
        let client = McpClient()
        try await client.connect(transport: peer)
        try await client.ping()
        let expected = stateless ? ["initialize", "server/discover", "server/discover"]
                                 : ["initialize", "notifications/initialized", "ping"]
        #expect(await peer.methods == expected)
        #expect(await client.negotiatedProtocolVersion() == (stateless ? STATELESS_PROTOCOL_VERSION : LATEST_PROTOCOL_VERSION))
        if stateless { #expect(await client.serverInstructions() == "Stateless tools.") }
        await client.close()
    }

    @Test(arguments: [#"null"#, #"[]"#, #"{}"#, #"{"supportedVersions":[5],"capabilities":{}}"#,
                      #"{"supportedVersions":[],"capabilities":[]}"#, #"{"supportedVersions":[],"capabilities":{},"instructions":null}"#])
    func invalidDiscoverResult(json: String) async throws {
        let value = try JSONDecoder().decode(AnyCodable.self, from: Data(json.utf8))
        let peer = ConnectionPeer(discovery: [.result(value)])
        let client = McpClient()
        do {
            try await client.connect(transport: peer)
            Issue.record("Expected invalid discovery data to fail")
        } catch let failure as McpInitializeRejectedError {
            #expect(failure.discoverError as? McpError == .rpcError(code: -32600, message: "Invalid MCP server/discover result"))
            #expect(failure.message == "Invalid MCP server/discover result")
        }
        #expect(await client.negotiatedProtocolVersion() == nil)
        #expect(await client.serverImplementation() == nil)
    }

    @Test(arguments: [
        (#"null"#, nil as [String: String]?),
        (#"{"name":"s","version":5}"#, nil),
        (#"{"name":"s","version":"1","title":5,"extra":true}"#, ["name": "s", "version": "1"]),
        (#"{"name":"s","version":"1","title":"Server"}"#, ["name": "s", "version": "1", "title": "Server"]),
    ])
    func optionalServerInfo(json: String, expected: [String: String]?) async throws {
        let identity = try JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed)
        let peer = ConnectionPeer(discovery: [.result(AnyCodable([
            "supportedVersions": [STATELESS_PROTOCOL_VERSION], "capabilities": [:],
            "_meta": ["io.modelcontextprotocol/serverInfo": identity],
        ] as [String: Any]))])
        let client = McpClient(protocolMode: .stateless20260728)
        try await client.connect(transport: peer)
        #expect(await client.serverImplementation() == expected.map(AnyCodable.init))
        await client.close()
    }

    @Test(arguments: [400, 401, 403, 404, 405, 500])
    func initializeHTTPFailure(status: Int) async throws {
        let failure = McpHTTPError(status: status, body: "{broken", message: "HTTP failure")
        let peer = ConnectionPeer(initialize: .sendFailure(failure))
        let client = McpClient()
        if status == 400 {
            try await client.connect(transport: peer)
            #expect(await peer.methods == ["initialize", "server/discover"])
            await client.close()
        } else {
            await #expect(throws: failure) { try await client.connect(transport: peer) }
            #expect(await peer.methods == ["initialize"])
        }
    }

    @Test func malformedInitializeFallsBack() async throws {
        let peer = ConnectionPeer(initialize: .result(AnyCodable("invalid")))
        let client = McpClient()
        try await client.connect(transport: peer)
        #expect(await peer.methods == ["initialize", "server/discover"])
        await client.close()
    }

    @Test func unknownRejectionCapsDiscoveryTimeout() async throws {
        let peer = ConnectionPeer(initialize: .error(.init(code: -32601, message: "Unknown method")), discovery: [.silent])
        let client = McpClient(connectTimeoutMs: 12_000)
        do {
            try await client.connect(transport: peer)
            Issue.record("Expected the discovery timeout")
        } catch let failure as McpInitializeRejectedError {
            #expect(failure.message == "Unknown method")
            #expect(failure.discoverError as? McpError == .requestTimeout(10_000))
        }
    }

    @Test(arguments: [0, -1])
    func nonpositiveConnectTimeoutUsesRequestTimeoutForDiscovery(timeout: Int) async {
        let value = AnyCodable(["supportedVersions": [STATELESS_PROTOCOL_VERSION], "capabilities": [:]] as [String: Any])
        let peer = ConnectionPeer(discovery: [.delayed(value, .milliseconds(100))])
        let client = McpClient(requestTimeoutMs: 20, protocolMode: .stateless20260728, connectTimeoutMs: timeout)
        await #expect(throws: McpError.requestTimeout(20)) { try await client.connect(transport: peer) }
        #expect(await peer.requests.map(\.method) == ["server/discover"])
    }

    @Test(arguments: McpProtocolVersion.allCases)
    func autoKeepsEachAcceptedLegacyRevision(version: McpProtocolVersion) async throws {
        let peer = ConnectionPeer(initialize: .selection(version.rawValue))
        let client = McpClient(protocolVersion: version, protocolMode: .auto)
        try await client.connect(transport: peer)
        #expect(await client.negotiatedProtocolVersion() == version.rawValue)
        #expect(await peer.methods == ["initialize", "notifications/initialized"])
        await client.close()
    }

    @Test func statelessPipeStillSendsCancellation() async throws {
        let peer = ConnectionPeer(other: ["tools/call": [.silent]])
        let client = McpClient(protocolMode: .stateless20260728)
        try await client.connect(transport: peer)
        let token = CancellationToken()
        let call = Task { try await client.callTool(name: "wait", signal: token) }
        func waitForMethod(_ method: String) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await peer.methods.contains(method)) {
                try #require(ContinuousClock.now < deadline, "Waiting for \(method)")
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        try await waitForMethod("tools/call")
        token.cancel()
        await #expect(throws: CancellationError.self) { _ = try await call.value }
        try await waitForMethod("notifications/cancelled")
        #expect(await client.isConnected())
        await client.close()
    }
}
