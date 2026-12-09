import Foundation
import PiSwiftAI
import Testing
@testable import PiMCPAdapter

@Suite("MCP Trace")
struct McpTraceTests {
    @Test("forwards HTTP headers, revision and request cancellation", .timeLimit(.minutes(1)),
          arguments: [false, true])
    func forwardsStatelessOptions(tracing: Bool) async throws {
        let fixture = try TraceHTTPFixture(path: "/auto", tracing: tracing)
        defer { fixture.finish() }
        let client = McpClient(requestTimeoutMs: 5_000)
        try await client.connect(transport: fixture.transport)
        #expect(fixture.transport.sendsHeaders)
        #expect(await client.negotiatedProtocolVersion() == STATELESS_PROTOCOL_VERSION)

        let signal = CancellationToken()
        let held = Task {
            _ = try await client.listAllTools(options: .init(signal: signal, headers: ["X-Hold": "one"]))
        }
        let otherSignal = CancellationToken()
        let other = Task {
            _ = try await client.listAllTools(options: .init(signal: otherSignal, headers: ["X-Hold": "two"]))
        }
        defer { signal.cancel(); otherSignal.cancel() }
        try await fixture.wait { $0.requests.filter { $0.value(forHTTPHeaderField: "X-Hold") != nil }.count == 2 }
        signal.cancel()
        await #expect(throws: CancellationError.self) { try await held.value }
        try await fixture.wait { $0.cancelled == ["one"] }
        let privateValue = "private-header-content"
        _ = try await client.listAllTools(options: .init(headers: ["Mcp-Param-Test": privateValue]))
        #expect(fixture.log.cancelled == ["one"])
        otherSignal.cancel()
        await #expect(throws: CancellationError.self) { try await other.value }
        try await fixture.wait { $0.cancelled == ["one", "two"] }
        await client.close()

        let requests = fixture.log.requests
        #expect(requests.map(\.httpMethod) == Array(repeating: "POST", count: 5))
        #expect(requests.map { $0.value(forHTTPHeaderField: "Mcp-Method") }
                == [nil, "server/discover", "tools/list", "tools/list", "tools/list"])
        #expect(requests.dropFirst().allSatisfy {
            $0.value(forHTTPHeaderField: "Mcp-Protocol-Version") == STATELESS_PROTOCOL_VERSION
        })
        #expect(requests.last?.value(forHTTPHeaderField: "Mcp-Param-Test") == privateValue)
        let events = await fixture.sink.events()
        #expect(events.isEmpty == !tracing)
        #expect(!String(describing: events).contains(privateValue))
    }

    @Test("keeps forced discovery and stateless calls on Streamable HTTP", .timeLimit(.minutes(1)),
          arguments: [404, 405], ["discover", "call"])
    func keepsStatelessHTTPError(status: Int, stage: String) async throws {
        let fixture = try TraceHTTPFixture(path: "/\(stage)/\(status)")
        defer { fixture.finish() }
        let client = McpClient(requestTimeoutMs: 5_000, protocolMode: .stateless20260728)
        do {
            try await client.connect(transport: fixture.transport)
            if stage == "call" { _ = try await client.listAllTools() }
            Issue.record("Expected HTTP \(status) during \(stage)")
        } catch let error as McpHTTPError {
            #expect(error.status == status)
        }
        await client.close()
        let requests = fixture.log.requests
        #expect(requests.allSatisfy { $0.httpMethod == "POST" })
        #expect(requests.map { $0.value(forHTTPHeaderField: "Mcp-Method") }
                == (stage == "call" ? ["server/discover", "tools/list"] : ["server/discover"]))
    }

    @Test("retries legacy initialize through the SSE endpoint", .timeLimit(.minutes(1)),
          arguments: [404, 405])
    func keepsLegacyFallback(status: Int) async throws {
        let fixture = try TraceHTTPFixture(path: "/legacy/\(status)")
        defer { fixture.finish() }
        let client = McpClient(requestTimeoutMs: 5_000)
        try await client.connect(transport: fixture.transport)
        #expect(await client.negotiatedProtocolVersion() == "2025-11-25")
        await client.close()
        let requests = fixture.log.requests
        #expect(requests.map(\.httpMethod) == ["POST", "GET", "POST", "POST"])
        #expect(requests.suffix(2).allSatisfy { $0.url?.path == "/message" })
    }

    @Test("uses the original HTTP endpoint for discovery after a legacy initialize rejection",
          .timeLimit(.minutes(1)))
    func discoversAfterLegacyInitializeRejection() async throws {
        let fixture = try TraceHTTPFixture(path: "/legacy/upgrade/405")
        defer { fixture.finish() }
        let client = McpClient(requestTimeoutMs: 5_000)
        try await client.connect(transport: fixture.transport)
        #expect(await client.negotiatedProtocolVersion() == STATELESS_PROTOCOL_VERSION)
        await client.close()
        let requests = fixture.log.requests
        #expect(requests.map(\.httpMethod) == ["POST", "GET", "POST", "POST"])
        #expect(requests.last?.url?.path == "/legacy/upgrade/405")
        #expect(requests.last?.value(forHTTPHeaderField: "Mcp-Method") == "server/discover")
    }

    @Test("records protocol metadata without recording payload content", .timeLimit(.minutes(1)))
    func recordsMetadataOnly() async throws {
        let secret = "do-not-persist-this-value"
        let base = TraceTransport(received: Data(#"{"jsonrpc":"2.0","id":2,"result":{"token":"\#(secret)"}}"#.utf8))
        let sink = InMemoryTraceSink()
        let transport = McpTracingTransport(
            base: base,
            serverName: "demo",
            transportName: "stdio",
            sink: sink
        )

        try await transport.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"secret":"\#(secret)"}}"#.utf8))
        _ = try await transport.receive()

        let events = await sink.events()
        #expect(events.count == 2)
        #expect(events[0].direction == "outbound")
        #expect(events[0].kind == "request")
        #expect(events[0].method == "tools/call")
        #expect(events[0].serverName == "demo")
        #expect(events[1].direction == "inbound")
        #expect(events[1].kind == "response")
        #expect(events[1].method == nil)
        #expect(!String(describing: events).contains(secret))

        try await transport.send(Data(#"{"jsonrpc":"2.0","id":3,"method":"secret/\#(secret)"}"#.utf8))
        let redacted = try await eventuallyTraceEvent(from: sink, count: 3)
        #expect(redacted[2].method == "[REDACTED]")
    }
}

private func eventuallyTraceEvent(from sink: InMemoryTraceSink, count: Int) async throws -> [McpTraceEvent] {
    for _ in 0..<100 {
        let events = await sink.events()
        if events.count >= count { return events }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw McpError.timeout
}

private actor TraceTransport: McpTransport {
    private let received: Data

    init(received: Data) {
        self.received = received
    }

    func send(_ data: Data) async throws {}
    func receive() async throws -> Data { received }
    func close() async {}
}

private actor InMemoryTraceSink: McpTraceSink {
    private var recorded: [McpTraceEvent] = []

    func record(_ event: McpTraceEvent) async {
        recorded.append(event)
    }

    func events() -> [McpTraceEvent] { recorded }
}

private struct TraceHTTPLog: Sendable {
    var requests: [URLRequest] = []
    var cancelled: [String] = []
}

private struct TraceHTTPFixture {
    let host: String
    let session: URLSession
    let transport: any McpTransport
    let sink = InMemoryTraceSink()

    init(path: String, tracing: Bool = false) throws {
        host = "\(UUID().uuidString.lowercased()).trace.test"
        let url = try #require(URL(string: "http://\(host)\(path)"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TraceURLProtocol.self]
        configuration.timeoutIntervalForRequest = 5
        session = URLSession(configuration: configuration)
        let http = HttpTransport(url: url, session: session)
        transport = tracing
            ? McpTracingTransport(base: http, serverName: "demo", transportName: "http", sink: sink)
            : http
    }

    var log: TraceHTTPLog {
        TraceURLProtocol.logs.withLock { $0[host] ?? TraceHTTPLog() }
    }

    func wait(for condition: (TraceHTTPLog) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(log) {
            guard ContinuousClock.now < deadline else { throw McpError.timeout }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func finish() {
        session.invalidateAndCancel()
        TraceURLProtocol.logs.withLock { $0[host] = nil }
    }
}

private final class TraceURLProtocol: URLProtocol {
    static let logs = LockedState<[String: TraceHTTPLog]>([:])

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".trace.test") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        Self.logs.withLock { $0[host, default: TraceHTTPLog()].requests.append(request) }
        if request.value(forHTTPHeaderField: "X-Hold") != nil { return }
        let rpc = try? JSONDecoder().decode(JsonRpcRequest.self, from: bodyData())
        let method = rpc?.method
        let id = rpc?.id
        let code = Int(url.lastPathComponent) ?? 400
        if request.httpMethod == "GET", url.path.hasPrefix("/legacy/") {
            let endpoint = url.path.contains("/upgrade/") ? "/upgrade" : "/message"
            reply(200, "event: endpoint\ndata: \(endpoint)\n\n", type: "text/event-stream")
        } else if url.path == "/message" {
            if method == "initialize" {
                reply(200, #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25","capabilities":{}}}"#)
            } else {
                reply(202, "")
            }
        } else if method == "server/discover", case .integer(let id) = id, !url.path.hasPrefix("/discover/") {
            reply(200, #"{"jsonrpc":"2.0","id":\#(id),"result":{"supportedVersions":["2026-07-28"],"capabilities":{}}}"#)
        } else if method == "tools/list", case .integer(let id) = id, url.path == "/auto" {
            reply(200, #"{"jsonrpc":"2.0","id":\#(id),"result":{"tools":[]}}"#)
        } else if method == "initialize", ["/auto", "/upgrade"].contains(url.path) {
            reply(400, #"{"jsonrpc":"2.0","id":1,"error":{"code":-32022,"message":"Unsupported protocol version"}}"#)
        } else {
            reply(code, "Endpoint unavailable", type: "text/plain")
        }
    }

    private func bodyData() -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer[..<count])
        }
        return data
    }

    private func reply(_ status: Int, _ body: String, type: String = "application/json") {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": type])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        guard let host = request.url?.host, let held = request.value(forHTTPHeaderField: "X-Hold") else { return }
        Self.logs.withLock { $0[host]?.cancelled.append(held) }
    }
}
