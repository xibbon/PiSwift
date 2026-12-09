import Foundation
import PiSwiftAI
import Testing
@testable import PiSwiftMCP

/// Send literal JSON so that the peer controls the order of embedded inputs.
actor RequestPeer: McpTransport {
    struct Send: Sendable {
        let request: JsonRpcRequest
        let headers: [String: String]

        var params: [String: Any] { request.params?.value as? [String: Any] ?? [:] }
        var meta: [String: Any] { params["_meta"] as? [String: Any] ?? [:] }
    }

    nonisolated let sendsHeaders: Bool
    private let (reader, writer) = InMemoryTransport.pair()
    private var replies: [String: [String]]
    private var sends: [Send] = []
    private(set) var notifications: [JsonRpcNotification] = []
    private var serverReplies: [JsonRpcId: JsonRpcResponse] = [:]
    private(set) var separateAnswers = 0

    init(_ replies: [String: [String]], sendsHeaders: Bool = true) {
        self.replies = replies
        self.sendsHeaders = sendsHeaders
    }

    func calls(_ method: String) -> [Send] {
        sends.filter { $0.request.method == method }
    }

    func receive() async throws -> Data { try await reader.receive() }
    func close() async { await reader.close() }
    func deliver(_ data: Data) async throws { try await writer.send(data) }

    func ask(_ request: JsonRpcRequest) async throws -> JsonRpcResponse {
        try await writer.send(JsonRpc.encodeToLine(request))
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            if let reply = serverReplies.removeValue(forKey: request.id) { return reply }
            try #require(ContinuousClock.now < deadline, "Waiting for the host to answer")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func send(_ data: Data) async throws {
        try await send(data, options: .init())
    }

    func send(_ data: Data, options: McpTransportSendOptions) async throws {
        switch try JsonRpc.decodeIncoming(data) {
        case .response(let response):
            separateAnswers += 1
            if let id = response.id { serverReplies[id] = response }
        case .notification(let notification):
            notifications.append(notification)
        case .request(let request):
            sends.append(Send(request: request, headers: options.headers))
            let json: String
            if let first = replies[request.method]?.first {
                replies[request.method]?.removeFirst()
                json = first
            } else if request.method == "server/discover" {
                json = #"{"supportedVersions":["2026-07-28"],"capabilities":{}}"#
            } else if request.method == "initialize" {
                json = #"{"protocolVersion":"2025-11-25","capabilities":{},"serverInfo":{"name":"legacy","version":"1"}}"#
            } else {
                throw McpError.protocolError("Unexpected test request \(request.method)")
            }
            // An empty script entry leaves the request unanswered.
            guard !json.isEmpty else { return }
            let id = String(decoding: try JSONEncoder().encode(request.id), as: UTF8.self)
            let payload: String
            if json.hasPrefix("error:") {
                payload = #""error":\#(json.dropFirst("error:".count))"#
            } else {
                payload = #""result":\#(json)"#
            }
            try await writer.send(Data(#"{"jsonrpc":"2.0","id":\#(id),\#(payload)}"#.utf8))
        }
    }
}

private actor RequestLog {
    private(set) var values: [AnyCodable] = []
    func append(_ value: AnyCodable) { values.append(value) }
}

private func jsonField(_ object: [String: Any], _ key: String) -> AnyCodable? {
    object[key].map(AnyCodable.init)
}

@Suite("Stateless MCP logical requests", .timeLimit(.minutes(1)))
struct StatelessRequestTests {
    @Test func toolInputUsesRootsAndValidatesOnlyTheFinalResult() async throws {
        let list = #"{"tools":[{"name":"needs-roots","inputSchema":{"type":"object"},"outputSchema":{"type":"object","required":["count"],"properties":{"count":{"type":"integer"}}}}]}"#
        let input = #"{"resultType":"input_required","content":"invalid","structuredContent":{"count":"invalid"},"inputRequests":{"workspace":{"method":"roots/list"}},"requestState":"s1"}"#
        let final = #"{"resultType":"complete","content":[{"type":"text","text":"ok"}],"structuredContent":{"count":1},"extra":42}"#
        let invalidFinal = #"{"resultType":"complete","structuredContent":{"count":"invalid"}}"#
        let peer = RequestPeer(["tools/list": [list], "tools/call": [input, final, input, invalidFinal]])
        let client = McpClient(rootsProvider: { [.init(uri: "file:///work", name: "workspace")] },
                               protocolMode: .stateless20260728)
        try await client.connect(transport: peer)
        _ = try await client.listTools()
        let result = try await client.callTool(name: "needs-roots", arguments: ["a": AnyCodable(1)])
        #expect(result.content.map(\.text) == ["ok"])
        #expect(result.structuredContent == AnyCodable(["count": 1]))
        let expectedRaw = try JSONDecoder().decode(AnyCodable.self, from: Data(final.utf8))
        #expect(result.rawResult == expectedRaw)
        let calls = await peer.calls("tools/call")
        try #require(calls.count == 2)
        #expect(calls[0].request.id != calls[1].request.id)
        for call in calls {
            #expect(call.params["name"] as? String == "needs-roots")
            #expect(jsonField(call.params, "arguments") == AnyCodable(["a": 1]))
        }
        #expect(calls[0].params["inputResponses"] == nil)
        #expect(calls[1].params["requestState"] as? String == "s1")
        #expect(jsonField(calls[1].params, "inputResponses") ==
                AnyCodable(["workspace": ["roots": [["uri": "file:///work", "name": "workspace"]]]]))
        do {
            _ = try await client.callTool(name: "needs-roots")
            Issue.record("Expected final structured content to fail the output schema")
        } catch {
            #expect(error.localizedDescription.hasPrefix("Structured content does not match the tool's output schema:"))
        }
        #expect(await peer.separateAnswers == 0)
        await client.close()
    }

    @Test func requestDiagnostics() async throws {
        let invalidInputs = "Invalid input requests in MCP tools/call result"
        let cases = [
            ("tools/call", "null", "Invalid MCP tools/call result"),
            ("tools/call", #"{"resultType":"input_required","inputRequests":null}"#, invalidInputs),
            ("tools/call", #"{"resultType":"input_required","inputRequests":[]}"#, invalidInputs),
            ("tools/call", #"{"resultType":"input_required","inputRequests":{"x":{}}}"#, invalidInputs),
            ("tools/call", #"{"resultType":"input_required","inputRequests":{"x":{"method":1}}}"#, invalidInputs),
            ("tools/call", #"{"resultType":"input_required","inputRequests":{"x":{"method":"ok","params":null}}}"#, invalidInputs),
            ("tools/call", #"{"resultType":"input_required","requestState":7}"#, "Invalid request state in MCP tools/call result"),
            ("tools/call", #"{"resultType":"input_required"}"#, "MCP tools/call result requires input but names neither input requests nor request state"),
            ("tools/call", #"{"resultType":"input_required","inputRequests":{"form":{"method":"elicitation/create","params":{}}}}"#,
             "MCP server asked for input this client does not provide: elicitation/create"),
            ("tools/list", #"{"resultType":"input_required","requestState":"x"}"#, "MCP tools/list result asks for input, which it may not"),
            ("tools/list", #"{"resultType":"task","tools":[]}"#, "Unsupported MCP tools/list result type: task"),
            ("tools/list", #"{"resultType":1,"tools":[]}"#, "Unsupported MCP tools/list result type: 1"),
            ("tools/list", #"{"resultType":[true,null,{}]}"#, "Unsupported MCP tools/list result type: true,,[object Object]"),
            ("tools/call", #"{"resultType":"upload_required","uploads":[]}"#, "Unsupported MCP tools/call result type: upload_required"),
        ]
        let peer = RequestPeer(Dictionary(grouping: cases, by: { $0.0 }).mapValues { $0.map { $0.1 } })
        let client = McpClient(protocolMode: .stateless20260728)
        try await client.connect(transport: peer)
        for (method, reply, expected) in cases {
            do {
                if method == "tools/list" { _ = try await client.listTools() }
                else { _ = try await client.callTool(name: "test") }
                Issue.record("Expected diagnostic for \(reply)")
            } catch {
                #expect(error.localizedDescription == expected, "Server result: \(reply)")
            }
        }
        await client.close()
    }

    @Test func sixteenSendsAllowFifteenContinuationAnswers() async throws {
        let input = #"{"resultType":"input_required","inputRequests":{"x":{"method":"answer"}}}"#
        let peer = RequestPeer(["tools/call": Array(repeating: input, count: 16)])
        let client = McpClient(protocolMode: .stateless20260728)
        let log = RequestLog()
        await client.setRequestHandler("answer") { _, _ in
            await log.append(AnyCodable("answered"))
            return nil
        }
        try await client.connect(transport: peer)
        do {
            _ = try await client.callTool(name: "loop")
            Issue.record("Expected the request to stop after 16 sends")
        } catch {
            #expect(error.localizedDescription == "MCP tools/call still asks for input after 16 rounds")
        }
        #expect(await log.values.count == 15)
        let calls = await peer.calls("tools/call")
        #expect(calls.count == 16)
        #expect(Set(calls.map { $0.request.id }).count == 16)
        await client.close()
    }

    @Test func extensionCapabilitiesOnInitializeDiscoveryAndRequest() async throws {
        let extensions = ["io.modelcontextprotocol/files": ["upload": AnyCodable([String: String]())],
                          "example.org/flags": ["values": AnyCodable([true, NSNull(), ["label": "custom"]] as [Any])]]
        let caps = McpClientCapabilities(extensions: extensions)
        let peer = RequestPeer(["tools/list": [#"{"tools":[]}"#],
                                "server/discover": [#"{"supportedVersions":["2026-07-28"],"capabilities":{"extensions":{"example.org/files":{"maxInlineBytes":1024,"flags":[null,false]}}}}"#]])
        let client = McpClient(capabilities: caps, roots: [], protocolMode: .stateless20260728)
        try await client.connect(transport: peer)
        _ = try await client.listTools()
        let expected = AnyCodable(["extensions": extensions, "roots": [String: String]()] as [String: Any])
        for method in ["server/discover", "tools/list"] {
            let call = try #require(await peer.calls(method).first)
            #expect(jsonField(call.meta, "io.modelcontextprotocol/clientCapabilities") == expected)
        }
        let advertised = await client.advertisedServerCapabilities()?.value as? [String: Any] ?? [:]
        #expect(jsonField(advertised, "extensions") ==
                AnyCodable(["example.org/files": ["maxInlineBytes": 1024, "flags": [NSNull(), false] as [Any]] as [String: Any]]))
        await client.close()

        let legacy = McpClient(capabilities: caps, roots: [])
        let legacyPeer = RequestPeer([:])
        try await legacy.connect(transport: legacyPeer)
        let initialize = try #require(await legacyPeer.calls("initialize").first)
        #expect(jsonField(initialize.params, "capabilities") == expected)
        await legacy.close()
    }

    @Test func extensionThenRootsPreservesArgumentsAndHeaders() async throws {
        let upload = #"{"resultType":"upload_required","uploads":[{"fileId":"f1"}],"requestState":"server-hint"}"#
        let input = #"{"resultType":"input_required","inputRequests":{"roots":{"method":"roots/list"}},"requestState":"r"}"#
        let list = #"{"tools":[{"name":"save","inputSchema":{"type":"object","properties":{"folder":{"type":"string","x-mcp-header":"Folder"}}}}]}"#
        let peer = RequestPeer(["tools/call": [upload, input, #"{"content":[{"type":"text","text":"saved"}]}"#],
                                "tools/list": [list]])
        let client = McpClient(roots: [.init(uri: "file:///workspace")], protocolMode: .stateless20260728)
        try await client.connect(transport: peer)
        _ = try await client.listTools()
        let signal = CancellationToken()
        let seen = RequestLog()
        let options = McpRequestOptions(signal: signal, onProgress: { _ in }, headers: ["X-Custom": "keep"]) { wholeResult, token in
            #expect(token === signal)
            await seen.append(wholeResult)
            return "uploaded"
        }
        let arguments = ["folder": AnyCodable("docs"), "file": AnyCodable(["id": "f1", "size": 3] as [String: Any])]
        let result = try await client.callTool(name: "save", arguments: arguments, options: options)
        #expect(result.content.map(\.text) == ["saved"])
        let expectedUpload = try JSONDecoder().decode(AnyCodable.self, from: Data(upload.utf8))
        #expect(await seen.values == [expectedUpload])
        let calls = await peer.calls("tools/call")
        try #require(calls.count == 3)
        #expect(Set(calls.map { $0.request.id }).count == 3)
        for call in calls {
            #expect(call.headers == ["X-Custom": "keep", "Mcp-Param-Folder": "docs"])
            #expect(call.params["name"] as? String == "save")
            #expect(jsonField(call.params, "arguments") == AnyCodable(arguments))
            let progressToken = try #require(call.meta["progressToken"] as? Int)
            #expect(call.request.id == progressToken)
        }
        #expect(calls[0].params["requestState"] == nil)
        #expect(calls[0].params["inputResponses"] == nil)
        #expect(calls[1].params["requestState"] as? String == "uploaded")
        #expect(calls[1].params["inputResponses"] == nil)
        #expect(calls[2].params["requestState"] as? String == "r")
        #expect(jsonField(calls[2].params, "inputResponses") ==
                AnyCodable(["roots": ["roots": [["uri": "file:///workspace"]]]]))
        await client.close()
    }

    @Test func orderedInputsAndFreshContinuationParams() async throws {
        let request = #"{"resultType":"input_required","inputRequests":{"z":{"method":"work","params":{"i":1}},"a":{"method":"work","params":{"i":2}},"m":{"method":"work","params":{"i":3}}},"requestState":"one"}"#
        let noState = #"{"resultType":"input_required","inputRequests":{}}"#
        let onlyState = #"{"resultType":"input_required","requestState":"three"}"#
        let peer = RequestPeer(["resources/read": [request, noState, onlyState,
                                                    #"{"contents":[{"uri":"test:u","text":"finished"}]}"#]])
        let client = McpClient(protocolMode: .stateless20260728)
        let log = RequestLog()
        let signal = CancellationToken()
        await client.setRequestHandler("work") { params, token in
            #expect(token === signal)
            let index = try #require((params?.value as? [String: Any])?["i"] as? Int)
            await log.append(AnyCodable(index))
            switch index {
            case 1: return nil
            case 2: return AnyCodable(NSNull())
            default: return AnyCodable(index)
            }
        }
        try await client.connect(transport: peer)
        let result = try await client.readResource(uri: "test:u", signal: signal)
        #expect(result.map(\.text) == ["finished"])
        #expect(await log.values == [AnyCodable(1), AnyCodable(2), AnyCodable(3)])
        let calls = await peer.calls("resources/read")
        try #require(calls.count == 4)
        #expect(jsonField(calls[1].params, "inputResponses") ==
                AnyCodable(["z": [:], "a": [:], "m": 3] as [String: Any]))
        #expect(calls[1].params["requestState"] as? String == "one")
        #expect(jsonField(calls[2].params, "inputResponses") == AnyCodable([String: String]()))
        #expect(calls[2].params["requestState"] == nil)
        #expect(jsonField(calls[3].params, "inputResponses") == AnyCodable([String: String]()))
        #expect(calls[3].params["requestState"] as? String == "three")
        #expect(await peer.separateAnswers == 0)
        await client.close()
    }

    @Test func promptDecodesAfterInput() async throws {
        let input = #"{"resultType":"input_required","requestState":"resume","messages":[{"role":"user","content":{"type":"text","text":"early"}}]}"#
        let final = #"{"resultType":"complete","messages":[{"role":"user","content":{"type":"text","text":"final"}}]}"#
        let peer = RequestPeer(["prompts/get": [input, final]])
        let client = McpClient(protocolMode: .stateless20260728)
        try await client.connect(transport: peer)
        let result = try await client.getPrompt(name: "write")
        #expect(result.messages.flatMap(\.content).map(\.text) == ["final"])
        #expect(await peer.calls("prompts/get").count == 2)
        await client.close()
    }

    @Test func handlerFailureAndAttemptTimeoutStopTheTool() async throws {
        let upload = #"{"resultType":"upload_required","requestState":"s"}"#
        let peer = RequestPeer(["tools/call": [upload, upload, ""]])
        let client = McpClient(protocolMode: .stateless20260728)
        try await client.connect(transport: peer)
        let rejected = McpRequestOptions(onExtensionResult: { _, _ in throw McpError.protocolError("upload failed") })
        await #expect(throws: McpError.protocolError("upload failed")) {
            try await client.callTool(name: "save", options: rejected)
        }
        #expect(await peer.calls("tools/call").count == 1)
        let resume = McpRequestOptions(timeoutMs: 100, onExtensionResult: { _, _ in "s" })
        await #expect(throws: McpError.requestTimeout(100)) {
            try await client.callTool(name: "save", options: resume)
        }
        #expect(await peer.calls("tools/call").count == 3)
        await client.close()
    }

    @Test(arguments: [false, true])
    func hostHeaderMismatchDoesNotReplayTheTool(hasData: Bool) async throws {
        let peer = RequestPeer(["tools/call": [#"{"resultType":"upload_required"}"#]])
        let client = McpClient(protocolMode: .stateless20260728)
        try await client.connect(transport: peer)
        let legacyError = McpError.rpcError(code: -32020, message: "host upload failed")
        let dataError = McpRPCResponseError(code: -32020, message: "host upload failed", data: AnyCodable(7))
        let options = McpRequestOptions(onExtensionResult: { _, _ in
            if hasData { throw dataError }
            throw legacyError
        })
        do {
            _ = try await client.callTool(name: "save", options: options)
            Issue.record("Expected the host upload error")
        } catch {
            if hasData { #expect(error as? McpRPCResponseError == dataError) }
            else { #expect(error as? McpError == legacyError) }
        }
        #expect(await peer.calls("tools/call").count == 1)
        #expect(await peer.calls("tools/list").isEmpty)
        await client.close()
    }

    @Test func cancellationInExtensionHandlerStopsBeforeResend() async throws {
        let peer = RequestPeer(["tools/call": [#"{"resultType":"upload_required"}"#]])
        let client = McpClient(protocolMode: .stateless20260728)
        try await client.connect(transport: peer)
        let signal = CancellationToken()
        let options = McpRequestOptions(signal: signal, onExtensionResult: { _, token in
            #expect(token === signal)
            token.cancel()
            return "uploaded"
        })
        await #expect(throws: CancellationError.self) {
            try await client.callTool(name: "save", options: options)
        }
        #expect(await peer.calls("tools/call").count == 1)
        #expect(await client.isConnected())
        await client.close()
    }

    @Test func genericRequestKeepsMetadataAndForwardsExtensionState() async throws {
        let peer = RequestPeer(["example/work": [#"{"resultType":"custom"}"#, #"{"extra":true}"#]])
        let client = McpClient(clientInfo: .init(name: "host", version: "2"),
                               protocolMode: .stateless20260728, logLevel: .info)
        try await client.connect(transport: peer)
        let params = AnyCodable(["x": 42, "_meta": [
            "unrelated": ["keep": true], "progressToken": -1,
            "io.modelcontextprotocol/protocolVersion": "wrong",
            "io.modelcontextprotocol/clientInfo": false,
            "io.modelcontextprotocol/clientCapabilities": "wrong",
            "io.modelcontextprotocol/logLevel": "wrong",
        ] as [String: Any]] as [String: Any])
        let options = McpRequestOptions(onProgress: { _ in }, logLevel: .debug, headers: ["X-Trace": "abc"]) { value, token in
            #expect(value == AnyCodable(["resultType": "custom"]))
            #expect(!token.isCancelled)
            return "continued"
        }
        let result = try await client.request("example/work", params: params, options: options)
        #expect(result == AnyCodable(["extra": true]))
        let calls = await peer.calls("example/work")
        try #require(calls.count == 2)
        #expect(calls.first?.request.id != calls.last?.request.id)
        for call in calls {
            #expect(call.headers == ["X-Trace": "abc"])
            #expect(call.params["x"] as? Int == 42)
            #expect(jsonField(call.meta, "unrelated") == AnyCodable(["keep": true]))
            #expect(call.meta["io.modelcontextprotocol/protocolVersion"] as? String == STATELESS_PROTOCOL_VERSION)
            #expect(jsonField(call.meta, "io.modelcontextprotocol/clientInfo") == AnyCodable(["name": "host", "version": "2"]))
            #expect(jsonField(call.meta, "io.modelcontextprotocol/clientCapabilities") == AnyCodable([String: String]()))
            #expect(call.meta["io.modelcontextprotocol/logLevel"] as? String == "debug")
            #expect(call.request.id == (call.meta["progressToken"] as? Int).map(JsonRpcId.integer))
        }
        #expect(calls[0].params["requestState"] == nil)
        #expect(calls[1].params["requestState"] as? String == "continued")
        #expect(calls[1].params["inputResponses"] == nil)
        try await client.ping(options: .init(headers: ["X-Ping": "true"]))
        let ping = try #require(await peer.calls("server/discover").last)
        #expect(ping.headers == ["X-Ping": "true"])
        #expect(ping.meta["io.modelcontextprotocol/logLevel"] as? String == "info")
        await client.close()
    }

    @Test func hostTimeBetweenAttemptsDoesNotUseTheNextAttemptTimeout() async throws {
        let peer = RequestPeer(["example/work": [#"{"resultType":"slow"}"#, #"{"done":true}"#]])
        let client = McpClient(protocolMode: .stateless20260728)
        try await client.connect(transport: peer)
        let options = McpRequestOptions(timeoutMs: 200, onExtensionResult: { _, _ in
            try await Task.sleep(for: .milliseconds(300))
            return "ready"
        })
        #expect(try await client.request("example/work", options: options) == AnyCodable(["done": true]))
        #expect(await peer.calls("example/work").count == 2)
        await client.close()
    }

    @Test func legacyTypedCallsReturnTheFirstResult() async throws {
        let tool = #"{"resultType":"input_required","requestState":"unused","content":[{"type":"text","text":"first"}]}"#
        let prompt = #"{"resultType":"extension","messages":[{"role":"user","content":{"type":"text","text":"first"}}]}"#
        let resource = #"{"resultType":false,"contents":[{"uri":"test:u","text":"first"}]}"#
        let peer = RequestPeer(["tools/call": [tool], "prompts/get": [prompt], "resources/read": [resource]])
        let client = McpClient(logLevel: .info)
        try await client.connect(transport: peer)
        let result = try await client.callTool(name: "tool")
        #expect(result.content.map(\.text) == ["first"])
        let raw = try JSONDecoder().decode(AnyCodable.self, from: Data(tool.utf8))
        #expect(result.rawResult == raw)
        #expect(try await client.getPrompt(name: "test").messages.flatMap(\.content).map(\.text) == ["first"])
        #expect(try await client.readResource(uri: "test:u").map(\.text) == ["first"])
        for method in ["tools/call", "prompts/get", "resources/read"] {
            let calls = await peer.calls(method)
            #expect(calls.count == 1)
            #expect(calls.first?.params["_meta"] == nil)
        }
        await client.close()
    }

    @Test func registeredLegacyHandlerAndRemoval() async throws {
        let client = McpClient(serverRequestHandler: { method, _ in AnyCodable(method) })
        let peer = RequestPeer([:])
        try await client.connect(transport: peer)
        await client.setRequestHandler("example/input") { params, token in
            #expect(!token.isCancelled)
            return params == nil ? nil : AnyCodable(NSNull())
        }
        let empty = AnyCodable([String: String]())
        let absent = try await peer.ask(.init(id: 99, method: "example/input"))
        #expect(absent.result == empty)
        let explicitNull = try await peer.ask(.init(id: 100, method: "example/input", params: empty))
        #expect(explicitNull.result == empty)
        await client.setRequestHandler("example/input", handler: nil)
        let fallback = try await peer.ask(.init(id: 101, method: "example/input"))
        #expect(fallback.result == AnyCodable("example/input"))
        await client.close()
    }
}
