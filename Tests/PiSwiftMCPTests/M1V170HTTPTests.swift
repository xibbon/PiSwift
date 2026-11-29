import Foundation
import Network
import Testing
import PiSwiftAI
@testable import PiSwiftMCP

private let v170Request = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)

@Test("reads a large event split across many chunks in linear time", .timeLimit(.minutes(1)))
func v170LargeSSEEvent() async throws {
    let payload = String(repeating: "x", count: 1024 * 1024)
    let json = #"{"jsonrpc":"2.0","id":1,"result":{"text":""# + payload + #""}}"#
    let body = Data(("data: " + json + "\n\n").utf8)
    let server = try V170HTTPServer(body: body, chunkSize: 4096)
    let transport = StreamableHTTPTransport(url: try await server.start(), openGetStream: false)
    try await transport.send(v170Request)
    let message = try await transport.receive()
    let result = try JsonRpc.decodeResponse(message)
    #expect((result.result?.value as? [String: Any])?["text"] as? String == payload)
    #expect(await server.sentBodyChunks() == (body.count + 4095) / 4096)
    // The scanner inspects each input byte once. Decoding a complete line may
    // inspect it a second time, matching upstream's count-based 2x bound.
    #expect(await transport.sseScannedByteCount <= 2 * body.count)
    #expect(await server.getCount() == 0)
    await transport.close()
    await server.stop()
}

@Test("rejects a line that exceeds the limit before its line ending arrives", .timeLimit(.minutes(1)))
func v170UnfinishedSSELine() async throws {
    let body = Data(("data: " + String(repeating: "x", count: 16 * 1000)).utf8)
    let server = try V170HTTPServer(body: body, chunkSize: 16, keepOpen: true)
    let transport = StreamableHTTPTransport(url: try await server.start(), openGetStream: false, maxMessageBytes: 256)
    try await transport.send(v170Request)
    let response = try JsonRpc.decodeResponse(await transport.receive())
    #expect(response.error?.message.contains("MCP SSE event exceeds 256 bytes") == true)
    #expect(await transport.sseScannedByteCount < 100 * 16)
    #expect(await server.getCount() == 0)
    await transport.close()
    await server.stop()
}

@Test("matches a streamed response that echoes the request id as a string", .timeLimit(.minutes(1)))
func v170StringEchoedHTTPResponseID() async throws {
    let body = Data("id: e1\nretry: 5\ndata: {\"jsonrpc\":\"2.0\",\"id\":\"1\",\"result\":{\"tools\":[]}}\n\n".utf8)
    let server = try V170HTTPServer(body: body)
    let transport = StreamableHTTPTransport(url: try await server.start(), openGetStream: false)
    try await transport.send(v170Request)
    let response = try JsonRpc.decodeResponse(await transport.receive())
    #expect(response.id == .string("1"))
    try await Task.sleep(for: .milliseconds(100))
    #expect(await server.getCount() == 0)
    await transport.close()
    await server.stop()
}

@Test("matches a decimal string request ID through the public HTTP transport", .timeLimit(.minutes(1)))
func r1DecimalStringHTTPResponseID() async throws {
    let body = Data(#"data: {"jsonrpc":"2.0","id":"7","result":{}}"#.utf8) + Data("\n\n".utf8)
    let server = try V170HTTPServer(body: body)
    let transport = StreamableHTTPTransport(url: try await server.start(), openGetStream: false,
        reconnect: McpHTTPReconnectOptions(maxRetries: 0))
    try await transport.send(Data(#"{"jsonrpc":"2.0","id":"7","method":"tools/list"}"#.utf8))
    let response = try JsonRpc.decodeResponse(await transport.receive())
    #expect(response.id == .string("7"))
    #expect(await server.getCount() == 0)
    let extra = Task { try? await transport.receive() }
    try await Task.sleep(for: .milliseconds(100))
    await transport.close()
    #expect(await extra.value == nil)
    await server.stop()
}

@Test("v1.7.0: client accepts canonical numeric string responses", .timeLimit(.minutes(1)))
func v170ClientStringEchoedResponseID() async throws {
    let (clientTransport, serverTransport) = InMemoryTransport.pair()
    let serverTask = Task {
        do {
            while let message = try? await serverTransport.receive() {
                guard case .request(let request) = try JsonRpc.decodeIncoming(message) else { continue }
                let result: AnyCodable
                switch request.method {
                case "initialize":
                    result = AnyCodable(["protocolVersion": LATEST_PROTOCOL_VERSION,
                                         "capabilities": [String: Any](),
                                         "serverInfo": ["name": "fixture", "version": "1.0.0"]] as [String: Any])
                case "tools/list": result = AnyCodable(["tools": []] as [String: Any])
                default: continue
                }
                guard case .integer(let number) = request.id else { continue }
                let response = JsonRpcServerResponse(id: .string(String(number)), result: result, error: nil)
                try await serverTransport.send(JsonRpc.encodeServerResponseToLine(response))
            }
        } catch {
            Issue.record("Server fixture failed: \(error)")
        }
    }
    let client = McpClient()
    try await client.connect(transport: clientTransport)
    #expect(try await client.listTools().tools.isEmpty)
    await client.close()
    await serverTransport.close()
    serverTask.cancel()
}

@Test("v1.7.0: only canonical decimal string IDs match own numeric IDs")
func v170CanonicalRequestIDs() {
    #expect(JsonRpcId.string("0").normalizedOwnRequestID == .integer(0))
    #expect(JsonRpcId.string("12").normalizedOwnRequestID == .integer(12))
    for value in ["01", "+1", "-1", "1.0", " 1", "1 ", "１２", String(repeating: "9", count: 100)] {
        #expect(JsonRpcId.string(value).normalizedOwnRequestID == .string(value))
    }
}

private actor V170HTTPServer {
    private let listener: NWListener
    private let body: Data
    private let chunkSize: Int
    private let keepOpen: Bool
    private var ready: CheckedContinuation<Void, Never>?
    private var isReady = false
    private var connections: [NWConnection] = []
    private var gets = 0
    private var bodyChunks = 0

    init(body: Data, chunkSize: Int = 4096, keepOpen: Bool = false) throws {
        listener = try NWListener(using: .tcp, on: .any)
        self.body = body
        self.chunkSize = chunkSize
        self.keepOpen = keepOpen
    }

    func start() async throws -> URL {
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state { Task { await self?.markReady() } }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { await self?.handle(connection) }
        }
        listener.start(queue: .global())
        if !isReady { await withCheckedContinuation { ready = $0 } }
        return try #require(URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/mcp"))
    }

    func getCount() -> Int { gets }
    func sentBodyChunks() -> Int { bodyChunks }

    private func markReady() {
        isReady = true
        ready?.resume()
        ready = nil
    }

    private func receive(_ connection: NWConnection) async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, error in
                continuation.resume(returning: error == nil && !(done && (data?.isEmpty ?? true)) ? data : nil)
            }
        }
    }

    private func send(_ data: Data, to connection: NWConnection) async {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { _ in continuation.resume() })
        }
    }

    private func handle(_ connection: NWConnection) async {
        connections.append(connection)
        connection.start(queue: .global())
        defer { connection.cancel() }
        var request = Data()
        while let chunk = await receive(connection) {
            request.append(chunk)
            guard let boundary = request.range(of: Data("\r\n\r\n".utf8)) else { continue }
            let header = String(decoding: request[..<boundary.lowerBound], as: UTF8.self)
            let method = header.split(separator: " ").first.map(String.init) ?? ""
            let length = header.components(separatedBy: "\r\n").compactMap { line -> Int? in
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2, parts[0].lowercased() == "content-length" else { return nil }
                return Int(parts[1].trimmingCharacters(in: .whitespaces))
            }.first ?? 0
            guard request.count >= boundary.upperBound + length else { continue }
            if method == "GET" { gets += 1 }
            let status = method == "GET" ? "405 Method Not Allowed" : "200 OK"
            let responseBody = method == "GET" ? Data() : body
            let responseHeader = Data("HTTP/1.1 \(status)\r\nContent-Type: text/event-stream\r\nContent-Length: \(keepOpen ? responseBody.count + 1_000_000 : responseBody.count)\r\nConnection: close\r\n\r\n".utf8)
            await send(responseHeader, to: connection)
            for start in stride(from: 0, to: responseBody.count, by: chunkSize) {
                await send(responseBody[start..<min(start + chunkSize, responseBody.count)], to: connection)
                bodyChunks += 1
            }
            if keepOpen { while await receive(connection) != nil {} }
            return
        }
    }

    func stop() {
        listener.cancel()
        for connection in connections { connection.cancel() }
    }
}
