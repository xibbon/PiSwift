import Foundation
import PiSwiftAI
import Testing
@testable import PiSwiftMCP

private actor M5HTTPPeer {
    enum Opening { case rejected, selected, signIn }

    let opening: Opening
    private(set) var requests: [FixtureRequest] = []
    private(set) var closedStreams: [String] = []
    private var releaseOtherCall = false
    private var endNextListen = false

    init(opening: Opening = .rejected) { self.opening = opening }

    func reply(_ request: FixtureRequest) async -> FixtureReply {
        requests.append(request)
        guard request.method == "POST" else { return FixtureReply(405) }
        let body = request.rpcBody
        let id = body?["id"] as? Int ?? 0
        let params = body?["params"] as? [String: Any]
        let name = params?["name"] as? String
        func json(_ status: Int, _ fields: String) -> FixtureReply {
            FixtureReply(status, headers: ["Content-Type": "application/json", "Mcp-Session-Id": "ignored"],
                         body: #"{"jsonrpc":"2.0","id":\#(id),\#(fields)}"#)
        }
        switch body?["method"] as? String {
        case "initialize":
            if opening == .selected {
                return json(200, #""result":{"protocolVersion":"2026-07-28","capabilities":{},"serverInfo":{"name":"s","version":"1"}}"#)
            }
            return json(400, #""error":{"code":-32022,"message":"Unsupported protocol version","data":{"supported":["2026-07-28"]}}"#)
        case "server/discover":
            if opening == .signIn {
                return FixtureReply(401, headers: ["WWW-Authenticate": #"Bearer resource_metadata="https://example.com/meta""#])
            }
            return json(200, #""result":{"supportedVersions":["2026-07-28"],"capabilities":{"tools":{}}}"#)
        case "tools/list":
            return json(200, #""result":{"tools":[{"name":"deploy","inputSchema":{"type":"object","properties":{"region":{"type":"string","x-mcp-header":"Region"}}}}]}"#)
        case "resources/read":
            // A stateless transport assigns the error to the outgoing ID.
            switch params?["uri"] as? String {
            case "file:///fraction":
                return json(422, #""error":{"code":-42.5,"message":"fraction","data":null}"#)
            case "file:///scope", "file:///plain-forbidden":
                let challenge = params?["uri"] as? String == "file:///scope"
                    ? #"Bearer error="insufficient_scope""# : #"Bearer scope="insufficient_scope""#
                return FixtureReply(403, headers: ["WWW-Authenticate": challenge],
                                    body: #"{"jsonrpc":"2.0","error":{"code":-32021,"message":"forbidden"}}"#)
            case "file:///malformed":
                return json(422, #""error":{"code":true,"message":"wrong code"}"#)
            case "file:///long":
                return FixtureReply(429, body: "  " + String(repeating: "x", count: 9_000))
            case "file:///unavailable":
                return json(503, #""error":{"code":-32603,"message":"try later"}"#)
            default: break
            }
            return FixtureReply(404, headers: ["Content-Type": "application/json"],
                                body: #"{"jsonrpc":"2.0","id":"wrong","error":{"code":-32602,"message":"Unknown resource","data":{"uri":"file:///missing"}}}"#)
        case "subscriptions/listen":
            let meta = #"{"io.modelcontextprotocol/subscriptionId":\#(id)}"#
            let ack = #"{"jsonrpc":"2.0","method":"notifications/subscriptions/acknowledged","params":{"_meta":\#(meta),"notifications":{"toolsListChanged":true}}}"#
            let change = #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed","params":{"_meta":\#(meta)}}"#
            if endNextListen {
                endNextListen = false
                return FixtureReply(200, headers: ["Content-Type": "text/event-stream"], body: "data: \(ack)\n\n")
            }
            return held("listen", .afterBody, body: "data: \(ack)\n\ndata: \(change)\n\n")
        case "tools/call":
            if name == "before headers" { return held("before headers", .beforeHeaders) }
            if name == "wait" { return held("wait", .afterBody, body: ": waiting\n\n") }
            if name == "dropped" {
                return FixtureReply(200, headers: ["Content-Type": "text/event-stream"], body: "id: 1\nretry: 5\ndata:\n\n")
            }
            if name == "other" {
                do { try await wait { self.releaseOtherCall } }
                catch { return FixtureReply(504) }
            }
            let response = #"{"jsonrpc":"2.0","id":\#(id),"result":{"content":[{"type":"text","text":"done"}]}}"#
            return FixtureReply(200, headers: ["Content-Type": "text/event-stream"], body: "id: 1\ndata: \(response)\n\n")
        case "prompts/get":
            return json(200, #""result":{"messages":[]}"#)
        default:
            return FixtureReply(202)
        }
    }

    private func held(_ name: String, _ hold: FixtureReply.Hold, body: String = "") -> FixtureReply {
        var reply = FixtureReply(200, headers: ["Content-Type": "text/event-stream"], body: body)
        reply.hold = hold
        reply.onPeerClose = { await self.recordPeerClose(name) }
        return reply
    }

    private func recordPeerClose(_ name: String) { closedStreams.append(name) }

    private func wait(until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw M5WaitError.deadline }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func waitForCall(_ name: String) async throws {
        try await wait { requests.contains { $0.rpcParams?["name"] as? String == name } }
    }

    func waitForPeerClose(_ name: String) async throws {
        try await wait { closedStreams.contains(name) }
    }

    func finishOtherCall() { releaseOtherCall = true }

    func endNextListenAfterAcknowledgement() { endNextListen = true }
}

private enum M5WaitError: Error { case deadline }

private extension FixtureRequest {
    var rpcBody: [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any]
    }
    var rpcMethod: String? { rpcBody?["method"] as? String }
    var rpcParams: [String: Any]? { rpcBody?["params"] as? [String: Any] }
}

private func withM5HTTPPeer(
    _ opening: M5HTTPPeer.Opening = .rejected,
    headers: [String: String] = [:],
    authProvider: (any McpAuthProvider)? = nil,
    _ run: (M5HTTPPeer, StreamableHTTPTransport) async throws -> Void
) async throws {
    let peer = M5HTTPPeer(opening: opening)
    let server = try LoopbackHTTPServer { await peer.reply($0) }
    let transport = StreamableHTTPTransport(url: await server.start(), headers: headers, authProvider: authProvider)
    do {
        try await run(peer, transport)
    } catch {
        await transport.close()
        await server.stop()
        throw error
    }
    await transport.close()
    await server.stop()
}

@Suite("Stateless MCP over loopback HTTP", .timeLimit(.minutes(1)))
struct M5StatelessHTTPTests {
    // streamable-http.test.ts:746
    @Test func rejectedInitializeUsesStatelessPOSTs() async throws {
        try await withM5HTTPPeer { peer, transport in
            let client = McpClient(requestTimeoutMs: 5_000)
            try await client.connect(transport: transport)
            #expect(await client.negotiatedProtocolVersion() == "2026-07-28")
            #expect(try await client.listAllTools().map(\.name) == ["deploy"])
            let result = try await client.callTool(name: "deploy", arguments: ["region": AnyCodable("Zürich")])
            #expect(result.content.map(\.text) == ["done"])
            do {
                _ = try await client.readResource(uri: "file:///missing")
                Issue.record("Expected the server error for the missing resource")
            } catch let error as McpRPCResponseError {
                #expect(error.code == -32602)
                #expect(error.message == "Unknown resource")
                #expect(error.data?.value as? [String: String] == ["uri": "file:///missing"])
            }
            await client.close()
            #expect(await transport.sessionID == nil)
            let requests = await peer.requests
            #expect(requests.map { $0.rpcMethod ?? $0.method } == [
                "initialize", "server/discover", "tools/list", "tools/call", "resources/read"
            ])
            #expect(requests.first?.headers["mcp-method"] == nil)
            for request in requests.dropFirst() {
                #expect(request.method == "POST")
                #expect(request.headers["mcp-protocol-version"] == "2026-07-28")
                #expect(request.headers["mcp-method"] == request.rpcMethod)
                #expect(request.headers["mcp-session-id"] == nil)
            }
            let call = try #require(requests.first { $0.rpcMethod == "tools/call" })
            #expect(call.headers["mcp-name"] == "deploy")
            #expect(call.rpcParams?["arguments"] as? [String: String] == ["region": "Zürich"])
            #expect(requests.last?.headers["mcp-name"] == "file:///missing")
        }
    }

    // streamable-http.test.ts:787
    @Test func statelessInitializeDiscardsTheSession() async throws {
        try await withM5HTTPPeer(.selected) { peer, transport in
            let client = McpClient(requestTimeoutMs: 5_000)
            try await client.connect(transport: transport)
            _ = try await client.listAllTools()
            await client.close()
            let requests = await peer.requests
            #expect(requests.map { $0.rpcMethod ?? $0.method } == ["initialize", "server/discover", "tools/list"])
            #expect(requests.dropFirst().allSatisfy { $0.headers["mcp-session-id"] == nil })
            #expect(await transport.sessionID == nil)
        }
    }

    // streamable-http.test.ts:815
    @Test func discoveryPreservesTheSignInChallenge() async throws {
        try await withM5HTTPPeer(.signIn) { peer, transport in
            let client = McpClient(requestTimeoutMs: 5_000)
            do {
                try await client.connect(transport: transport)
                Issue.record("Expected discovery to require sign-in")
            } catch let error as McpAuthRequiredError {
                #expect(error.status == 401)
                #expect(error.wwwAuthenticate == #"Bearer resource_metadata="https://example.com/meta""#)
            }
            #expect(await peer.requests.map { $0.rpcMethod ?? $0.method } == ["initialize", "server/discover"])
        }
    }

    // streamable-http.test.ts:839 covers the response stream here. The subscription handle belongs to M6.
    @Test func streamDeliversNotificationsUntilCancelled() async throws {
        try await withM5HTTPPeer { peer, transport in
            let deadline = Task {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                Issue.record("Timed out waiting for the subscription response stream")
                await transport.close()
            }
            defer { deadline.cancel() }
            let signal = CancellationToken()
            await transport.setProtocolVersion(STATELESS_PROTOCOL_VERSION)
            let request = JsonRpcRequest(id: 7, method: "subscriptions/listen",
                                         params: AnyCodable(["notifications": ["toolsListChanged": true]]))
            try await transport.send(JsonRpc.encode(request), options: .init(signal: signal))
            for method in ["notifications/subscriptions/acknowledged", "notifications/tools/list_changed"] {
                guard case .notification(let value) = try JsonRpc.decodeIncoming(await transport.receive()) else {
                    Issue.record("Expected a streamed notification")
                    return
                }
                #expect(value.method == method)
                let params = value.params?.value as? [String: Any]
                let meta = params?["_meta"] as? [String: Int]
                #expect(meta?["io.modelcontextprotocol/subscriptionId"] == 7)
            }
            #expect(await peer.closedStreams.isEmpty)
            signal.cancel()
            try await peer.waitForPeerClose("listen")
            try await transport.send(JsonRpc.encodeNotification(.init(method: "notifications/cancelled")))
            await transport.close()
            let requests = await peer.requests
            #expect(requests.map { $0.rpcMethod ?? $0.method } == ["subscriptions/listen"])
            #expect(requests.first?.headers["mcp-method"] == "subscriptions/listen")
        }
    }

    // streamable-http.test.ts:839 also covers the client handle.
    @Test func closingSubscriptionLeavesConcurrentPOSTOpen() async throws {
        try await withM5HTTPPeer { peer, transport in
            let changes = SubscriptionChanges()
            let client = McpClient(requestTimeoutMs: 5_000, serverNotificationHandler: { await changes.receive($0, $1) })
            let deadline = Task {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                Issue.record("Timed out waiting for the HTTP subscription")
                await client.close()
            }
            defer { deadline.cancel() }
            try await client.connect(transport: transport)
            let handle = try await client.listen(.init(toolsListChanged: true))
            #expect(handle.notifications == .init(toolsListChanged: true))
            try await changes.waitForChange()
            let requests = await peer.requests
            let listen = try #require(requests.first { $0.rpcMethod == "subscriptions/listen" })
            let id = try #require(listen.rpcBody?["id"] as? Int)
            #expect(listen.headers["mcp-method"] == "subscriptions/listen")
            #expect(await changes.changes == [AnyCodable(["_meta": ["io.modelcontextprotocol/subscriptionId": id]])])
            #expect(await peer.closedStreams.isEmpty)

            let other = Task { try await client.callTool(name: "other") }
            try await peer.waitForCall("other")
            await handle.close()
            try await handle.closed
            try await peer.waitForPeerClose("listen")
            await peer.finishOtherCall()
            #expect(try await other.value.content.map(\.text) == ["done"])
            await client.close()
            #expect(await peer.requests.map { $0.rpcMethod ?? $0.method } == [
                "initialize", "server/discover", "subscriptions/listen", "tools/call",
            ])
        }
    }

    @Test func unexpectedEndOfListenStreamFailsOnlyThatSubscription() async throws {
        try await withM5HTTPPeer { peer, transport in
            let client = McpClient(requestTimeoutMs: 5_000, protocolMode: .stateless20260728)
            let deadline = Task {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                Issue.record("Timed out waiting for the failed HTTP subscription")
                await client.close()
            }
            defer { deadline.cancel() }
            try await client.connect(transport: transport)
            await peer.endNextListenAfterAcknowledgement()
            let handle = try await client.listen(.init(toolsListChanged: true))
            #expect(handle.notifications == .init(toolsListChanged: true))
            let message = "MCP response stream failed: stream ended without a response"
            await #expect(throws: McpError.rpcError(code: -32603, message: message)) { try await handle.closed }
            let tools = try await client.listAllTools()
            #expect(tools.map(\.name) == ["deploy"])
            await client.close()
            #expect(await peer.requests.map { $0.rpcMethod ?? $0.method } == [
                "server/discover", "subscriptions/listen", "tools/list",
            ])
        }
    }

    // streamable-http.test.ts:875 also exercises the period before response headers arrive.
    @Test(arguments: ["wait", "before headers"])
    func cancellingOnePOSTLeavesOtherRequestsUsable(_ name: String) async throws {
        try await withM5HTTPPeer { peer, transport in
            let client = McpClient(requestTimeoutMs: 5_000)
            try await client.connect(transport: transport)
            let signal = CancellationToken()
            let waiting = Task { try await client.callTool(name: name, signal: signal) }
            try await peer.waitForCall(name)
            let other = Task { try await client.callTool(name: "other") }
            try await peer.waitForCall("other")
            signal.cancel()
            await #expect(throws: CancellationError.self) { _ = try await waiting.value }
            try await peer.waitForPeerClose(name)
            await peer.finishOtherCall()
            #expect(try await other.value.content.first?.text == "done")
            let message = "MCP response stream failed: stream ended without a response"
            do {
                _ = try await client.callTool(name: "dropped")
                Issue.record("Expected the request to fail when the stream ended")
            } catch let error as McpError {
                #expect(error == .rpcError(code: -32603, message: message))
            }
            #expect(await client.isConnected())
            await client.close()
            let requests = await peer.requests
            #expect(requests.map { $0.rpcMethod ?? $0.method } == [
                "initialize", "server/discover", "tools/call", "tools/call", "tools/call"
            ])
        }
    }

    @Test func statelessErrorBodiesKeepWireTypesAndSizeLimits() async throws {
        try await withM5HTTPPeer { _, transport in
            let client = McpClient(requestTimeoutMs: 5_000)
            try await client.connect(transport: transport)
            do {
                _ = try await client.readResource(uri: "file:///fraction")
                Issue.record("Expected a fractional JSON-RPC error code")
            } catch let error as McpRPCResponseError {
                #expect(error.code == -42.5)
                #expect(error.message == "fraction")
                #expect(error.data?.value is NSNull)
            }
            for (name, status) in [("malformed", 422), ("long", 429), ("unavailable", 503)] {
                do {
                    _ = try await client.readResource(uri: "file:///\(name)")
                    Issue.record("Expected HTTP status \(status)")
                } catch let error as McpHTTPError {
                    #expect(error.status == status)
                    if name == "long" {
                        #expect(error.body.utf8.count == 8 * 1_024)
                        #expect(error.message == "MCP HTTP request failed with status 429: " + String(repeating: "x", count: 497) + "...")
                    }
                }
            }
            await client.close()
        }
    }

    @Test func recoverAuthorizationBeforeMappingForbidden() async throws {
        try await withM5HTTPPeer(authProvider: M5BearerToken()) { peer, transport in
            let client = McpClient(protocolMode: .stateless20260728)
            try await client.connect(transport: transport)
            for uri in ["file:///scope", "file:///plain-forbidden"] {
                await #expect(throws: McpError.rpcError(code: -32021, message: "forbidden")) {
                    _ = try await client.readResource(uri: uri)
                }
            }
            let uris = await peer.requests.compactMap { $0.rpcParams?["uri"] as? String }
            #expect(uris == ["file:///scope", "file:///scope", "file:///plain-forbidden"])
            await client.close()
        }
    }

    @Test func standardHeadersOverrideRequestHeadersOnEachPOST() async throws {
        let configured = ["X-Route": "configured", "Authorization": "configured"]
        try await withM5HTTPPeer(headers: configured, authProvider: M5BearerToken()) { peer, transport in
            #expect(transport.sendsHeaders)
            await transport.setProtocolVersion(STATELESS_PROTOCOL_VERSION)
            let inputHeaders = [
                "x-route": "request", "Mcp-Method": "incorrect", "mcp-name": "incorrect",
                "mcp-protocol-version": "incorrect", "authorization": "incorrect",
                "Mcp-Param-Region": "=?base64?WsO8cmljaA==?="
            ]
            let names = ["Zürich", "", " leading", "trailing ", "=?base64?a?=", "printable", "a\tbad"]
            for (id, name) in names.enumerated() {
                let request = JsonRpcRequest(id: id, method: "prompts/get", params: AnyCodable(["name": name]))
                try await transport.send(JsonRpc.encode(request), options: .init(headers: inputHeaders))
                _ = try await transport.receive()
            }
            let list = JsonRpcRequest(id: 10, method: "tools/list")
            try await transport.send(JsonRpc.encode(list))
            _ = try await transport.receive()
            let requests = await peer.requests
            #expect(requests.count == names.count + 1)
            let expectedNames = ["=?base64?WsO8cmljaA==?=", "", "=?base64?IGxlYWRpbmc=?=",
                                 "=?base64?dHJhaWxpbmcg?=", "=?base64?PT9iYXNlNjQ/YT89?=", "printable", "=?base64?YQliYWQ=?="]
            #expect(requests.dropLast().map { $0.headers["mcp-name"] } == expectedNames.map(Optional.some))
            for request in requests.dropLast() {
                #expect(request.headers["mcp-method"] == "prompts/get")
                #expect(request.headers["mcp-protocol-version"] == "2026-07-28")
                #expect(request.headers["x-route"] == "request")
                #expect(request.headers["authorization"] == "Bearer selected")
                #expect(request.headers["mcp-param-region"] == "=?base64?WsO8cmljaA==?=")
            }
            #expect(requests.last?.headers["x-route"] == "configured")
            #expect(requests.last?.headers["mcp-name"] == nil)
            #expect(requests.last?.headers["mcp-param-region"] == nil)
        }
    }
}

private struct M5BearerToken: McpAuthProvider {
    func token() -> String? { "selected" }
    func onUnauthorized(challenge: String?, serverURL: URL, rejectedToken: String?) {}
}

extension M5StatelessHTTPTests {
    // streamable-http.test.ts:746,779. Only the tool's input schema supplies the header name.
    @Test func derivesRegionHeaderOnLoopbackHTTP() async throws {
        try await withM5HTTPPeer { peer, transport in
            let client = McpClient(requestTimeoutMs: 5_000)
            try await client.connect(transport: transport)
            _ = try await client.listAllTools()
            let result = try await client.callTool(name: "deploy", arguments: ["region": AnyCodable("Zürich")])
            #expect(result.content.map(\.text) == ["done"])
            let post = try #require(await peer.requests.last)
            #expect(post.headers["mcp-param-region"] == "=?base64?WsO8cmljaA==?=")
            #expect(post.rpcParams?["arguments"] as? [String: String] == ["region": "Zürich"])
            await client.close()
        }
    }
}
