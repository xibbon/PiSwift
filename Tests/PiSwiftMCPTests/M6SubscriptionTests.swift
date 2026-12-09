import Foundation
import PiSwiftAI
import Testing
@testable import PiSwiftMCP

private let listenMethod = "subscriptions/listen"
private let subscriptionKey = "io.modelcontextprotocol/subscriptionId"
private let earlyEnd = "MCP subscription ended before the server acknowledged it"

actor SubscriptionChanges {
    private(set) var changes: [AnyCodable] = []

    func receive(_ method: String, _ params: AnyCodable?) {
        if method == "notifications/tools/list_changed", let params { changes.append(params) }
    }

    func waitForChange() async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while changes.isEmpty {
            try #require(ContinuousClock.now < deadline, "Waiting for a tool list change")
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private extension RequestPeer {
    func listenRequest(_ index: Int = 0) async throws -> JsonRpcRequest {
        let deadline = ContinuousClock.now + .seconds(5)
        while calls(listenMethod).count <= index {
            try #require(ContinuousClock.now < deadline, "Waiting for subscriptions/listen")
            try await Task.sleep(for: .milliseconds(5))
        }
        return calls(listenMethod)[index].request
    }

    func notify(_ method: String, _ params: AnyCodable) async throws {
        try await deliver(JsonRpc.encodeNotification(.init(method: method, params: params)))
    }

    func acknowledge(_ id: AnyCodable, notifications: AnyCodable? = AnyCodable(["toolsListChanged": true])) async throws {
        var params: [String: Any] = ["_meta": [subscriptionKey: id.value]]
        params["notifications"] = notifications?.value
        try await notify("notifications/subscriptions/acknowledged", AnyCodable(params))
    }

    func finishListen(_ id: JsonRpcId, error: JsonRpcError? = nil) async throws {
        let result = error == nil ? AnyCodable(["resultType": "complete"]) : nil
        try await deliver(JsonRpc.encodeServerResponseToLine(.init(id: id, result: result, error: error)))
    }
}

private func numericID(_ request: JsonRpcRequest) throws -> Int {
    guard case .integer(let id) = request.id else { throw McpError.protocolError("Expected a numeric request ID") }
    return id
}

private func withListenPeer(
    _ run: (McpClient, RequestPeer, SubscriptionChanges) async throws -> Void
) async throws {
    let peer = RequestPeer([listenMethod: ["", "", ""]], sendsHeaders: false)
    let changes = SubscriptionChanges()
    let client = McpClient(requestTimeoutMs: 50, serverNotificationHandler: { await changes.receive($0, $1) },
                           protocolMode: .stateless20260728, logLevel: .info, connectTimeoutMs: 5_000)
    try await client.connect(transport: peer)
    let deadline = Task {
        do { try await Task.sleep(for: .seconds(10)) } catch { return }
        Issue.record("Timed out waiting for the subscription")
        await client.close()
    }
    defer { deadline.cancel() }
    do {
        try await run(client, peer, changes)
    } catch {
        await client.close()
        throw error
    }
    await client.close()
}

@Suite("MCP stateless subscriptions", .timeLimit(.minutes(1)))
struct M6SubscriptionTests {
    // client.test.ts:789
    @Test(arguments: [false, true])
    func opensDeliversAndCloses(stringEcho: Bool) async throws {
        try await withListenPeer { client, peer, changes in
            let opening = Task { try await client.listen(.init(toolsListChanged: true, promptsListChanged: true)) }
            let request = try await peer.listenRequest()
            let id = try numericID(request)
            #expect(request.params == AnyCodable([
                "notifications": ["toolsListChanged": true, "promptsListChanged": true],
                "_meta": [
                    "io.modelcontextprotocol/protocolVersion": STATELESS_PROTOCOL_VERSION,
                    "io.modelcontextprotocol/clientInfo": ["name": "pi", "version": "1.0.0"],
                    "io.modelcontextprotocol/clientCapabilities": [String: String](),
                    "io.modelcontextprotocol/logLevel": "info",
                ] as [String: Any],
            ] as [String: Any]))

            // Both waits must survive the ordinary 50 ms request timeout.
            try await Task.sleep(for: .milliseconds(100))
            try await peer.acknowledge(AnyCodable("0\(id)"), notifications: AnyCodable(["toolsListChanged": false]))
            let echo = stringEcho ? AnyCodable(String(id)) : AnyCodable(id)
            try await peer.acknowledge(echo, notifications: AnyCodable(["toolsListChanged": true, "bogus": 1] as [String: Any]))
            let handle = try await opening.value
            #expect(handle.notifications == .init(toolsListChanged: true))
            let params = AnyCodable(["_meta": [subscriptionKey: echo.value]])
            try await peer.notify("notifications/tools/list_changed", params)
            try await changes.waitForChange()
            #expect(await changes.changes == [params])
            try await Task.sleep(for: .milliseconds(100))
            await handle.close()
            try await handle.closed
            await handle.close()
            let deadline = ContinuousClock.now + .seconds(5)
            while await peer.notifications.isEmpty {
                try #require(ContinuousClock.now < deadline, "Waiting for the client to cancel the subscription")
                try await Task.sleep(for: .milliseconds(5))
            }
            let notes = await peer.notifications
            #expect(notes.map(\.method) == ["notifications/cancelled"])
            let cancellation = notes.first?.params?.value as? [String: Any]
            #expect(cancellation?["requestId"] as? Int == id)
        }
    }

    // client.test.ts:822
    @Test func serverCanEndWithResultOrCancellation() async throws {
        try await withListenPeer { client, peer, _ in
            let first = Task { try await client.listen(.init(toolsListChanged: true)) }
            let request = try await peer.listenRequest()
            try await peer.acknowledge(AnyCodable(try numericID(request)))
            let handle = try await first.value
            try await peer.finishListen(request.id)
            try await handle.closed

            let second = Task { try await client.listen(.init(toolsListChanged: true)) }
            let next = try await peer.listenRequest(1)
            #expect(next.id != request.id)
            let id = try numericID(next)
            try await peer.acknowledge(AnyCodable(id))
            let secondHandle = try await second.value
            try await peer.notify("notifications/cancelled", AnyCodable(["requestId": String(id), "reason": "shutdown"]))
            try await secondHandle.closed
            await secondHandle.close()
            #expect(await peer.notifications.isEmpty)
        }
    }

    // client.test.ts:847
    @Test func earlyResultFailsOpenAndDisconnectFailsCompletion() async throws {
        try await withListenPeer { client, peer, _ in
            let first = Task { try await client.listen(.init(toolsListChanged: true)) }
            let request = try await peer.listenRequest()
            try await peer.finishListen(request.id)
            do {
                _ = try await first.value
                Issue.record("Expected the listen request to fail before acknowledgement")
            } catch {
                #expect(error.localizedDescription == earlyEnd)
            }
            let second = Task { try await client.listen(.init(toolsListChanged: true)) }
            let next = try await peer.listenRequest(1)
            try await peer.acknowledge(AnyCodable(try numericID(next)))
            let handle = try await second.value
            await peer.close()
            await #expect(throws: McpError.connectionClosed) { try await handle.closed }
        }
    }

    // client.test.ts:861
    @Test func legacyConnectionRejectsListen() async throws {
        let peer = RequestPeer([:])
        let client = McpClient(requestTimeoutMs: 5_000)
        try await client.connect(transport: peer)
        do {
            _ = try await client.listen(.init(toolsListChanged: true))
            Issue.record("Expected the legacy connection to reject subscriptions/listen")
        } catch {
            #expect(error.localizedDescription == "subscriptions/listen needs a server on the stateless revision")
        }
        #expect(await peer.calls(listenMethod).isEmpty)
        await client.close()
    }

    @Test func acceptsOnlyBooleanFlagsAndStringResourceLists() async throws {
        let requested = McpSubscriptionFilter(toolsListChanged: false, promptsListChanged: true, resourcesListChanged: false,
                                              resourceSubscriptions: ["file:///one", "file:///two"])
        let all = AnyCodable([
            "toolsListChanged": false, "promptsListChanged": true, "resourcesListChanged": false,
            "resourceSubscriptions": ["file:///one", "file:///two"],
        ] as [String: Any])
        let mixed = AnyCodable(["toolsListChanged": 1, "promptsListChanged": "false", "resourcesListChanged": 0,
                                "resourceSubscriptions": ["file:///one", 3] as [Any]] as [String: Any])
        let cases: [(AnyCodable?, McpSubscriptionFilter)] = [
            (all, requested), (mixed, .init()), (nil, .init()), (AnyCodable("invalid"), .init()),
        ]
        for (reply, expected) in cases {
            try await withListenPeer { client, peer, _ in
                let opening = Task { try await client.listen(requested) }
                let request = try await peer.listenRequest()
                let params = request.params?.value as? [String: Any]
                #expect(params?["notifications"].map(AnyCodable.init) == all)
                try await peer.acknowledge(AnyCodable(try numericID(request)), notifications: reply)
                let handle = try await opening.value
                #expect(handle.notifications == expected)
                try await peer.finishListen(request.id)
                try await handle.closed
            }
        }
    }

    @Test func signalClosesTheListenBeforeOrAfterAcknowledgement() async throws {
        try await withListenPeer { client, peer, _ in
            let early = CancellationToken()
            let opening = Task { try await client.listen(.init(), signal: early) }
            _ = try await peer.listenRequest()
            early.cancel()
            do {
                _ = try await opening.value
                Issue.record("Expected cancellation before acknowledgement to end the listen request")
            } catch {
                #expect(error.localizedDescription == earlyEnd)
            }
            let signal = CancellationToken()
            let second = Task { try await client.listen(.init(), signal: signal) }
            let request = try await peer.listenRequest(1)
            try await peer.acknowledge(AnyCodable(try numericID(request)))
            let handle = try await second.value
            signal.cancel()
            try await handle.closed
        }
    }

    @Test func staleListenerCannotEndItsReplacement() async throws {
        try await withListenPeer { client, peer, _ in
            let signal = CancellationToken()
            let first = Task { try await client.listen(.init(toolsListChanged: true), signal: signal) }
            let request = try await peer.listenRequest()
            let oldID = try numericID(request)
            try await peer.acknowledge(AnyCodable(oldID))
            let oldHandle = try await first.value
            try await peer.finishListen(request.id)
            try await oldHandle.closed

            let second = Task { try await client.listen(.init(promptsListChanged: true)) }
            let next = try await peer.listenRequest(1)
            #expect(next.id != request.id)
            signal.cancel()
            await oldHandle.close()
            try await peer.acknowledge(AnyCodable(oldID))
            try await peer.acknowledge(AnyCodable(try numericID(next)), notifications: AnyCodable(["promptsListChanged": true]))
            let handle = try await second.value
            #expect(handle.notifications == .init(promptsListChanged: true))
            try await peer.notify("notifications/cancelled", AnyCodable(["requestId": oldID]))
            try await peer.finishListen(request.id)

            // Only the error for the current ID can complete this wait.
            try await peer.finishListen(next.id, error: .init(code: -32603, message: "listen failed"))
            await #expect(throws: McpError.rpcError(code: -32603, message: "listen failed")) {
                try await handle.closed
            }
            #expect(await peer.notifications.isEmpty)
        }
    }

    @Test func cancellingOneCompletionWaitLeavesTheOtherWaitActive() async throws {
        try await withListenPeer { client, peer, _ in
            let opening = Task { try await client.listen(.init(toolsListChanged: true)) }
            let request = try await peer.listenRequest()
            try await peer.acknowledge(AnyCodable(try numericID(request)))
            let handle = try await opening.value
            let (starts, started) = AsyncStream.makeStream(of: Void.self)
            func waitForCompletion() -> Task<Void, any Error> {
                Task {
                    started.yield(())
                    try await handle.closed
                }
            }
            let cancelled = waitForCompletion()
            let remaining = waitForCompletion()
            for await _ in starts.prefix(2) {}
            started.finish()
            cancelled.cancel()
            await #expect(throws: CancellationError.self) { try await cancelled.value }
            #expect(await peer.notifications.isEmpty)
            try await peer.finishListen(request.id, error: .init(code: -32603, message: "server stopped the stream"))
            let failure = McpError.rpcError(code: -32603, message: "server stopped the stream")
            await #expect(throws: failure) { try await remaining.value }
            await #expect(throws: failure) { try await handle.closed }
        }
    }
}
