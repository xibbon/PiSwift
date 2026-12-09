import Foundation
import PiSwiftAI
import Testing
@testable import PiSwiftMCP

private let regionTool = #"{"name":"deploy","inputSchema":{"type":"object","properties":{"region":{"type":"string","x-mcp-header":"Region"}}}}"#
private let brokenTool = #"{"name":"broken","inputSchema":{"type":"object","properties":{"data":{"type":"object","x-mcp-header":"Data"}}}}"#
private let listedTools = #"{"tools":[\#(regionTool),\#(brokenTool)]}"#
private let emptyContent = #"{"content":[]}"#
private let mismatch = #"error:{"code":-32020,"message":"Header mismatch"}"#
private let detailedMismatch = #"error:{"code":-32020,"message":"Second mismatch","data":{"header":"Region"}}"#

private actor HeaderDiagnostics {
    private(set) var messages: [String] = []
    func record(_ message: String) { messages.append(message) }
}

@Suite("MCP tool headers on a connection", .timeLimit(.minutes(1)))
struct M4ToolClientTests {
    @Test func filtersInvalidAnnotationsAndSendsHeaders() async throws {
        let peer = RequestPeer(["tools/list": [listedTools], "tools/call": [emptyContent]])
        let diagnostics = HeaderDiagnostics()
        let client = McpClient(protocolMode: .stateless20260728, onError: { await diagnostics.record($0) })
        try await client.connect(transport: peer)
        #expect(try await client.listAllTools().map(\.name) == ["deploy"])
        #expect(await diagnostics.messages == [
            #"Excluded MCP tool "broken": x-mcp-header "Data" must be on a string, integer, or boolean property"#
        ])
        _ = try await client.callTool(name: "deploy", arguments: ["region": AnyCodable("us-west1")])
        #expect(await peer.calls("tools/call").last?.headers == ["Mcp-Param-Region": "us-west1"])
        await client.close()
    }

    @Test(arguments: [true, false])
    func keepsInvalidToolsOnHeaderlessOrLegacyConnections(legacy: Bool) async throws {
        let peer = RequestPeer(["tools/list": [listedTools], "tools/call": [emptyContent]], sendsHeaders: legacy)
        let diagnostics = HeaderDiagnostics()
        let client = McpClient(protocolMode: legacy ? .auto : .stateless20260728,
                               onError: { await diagnostics.record($0) })
        try await client.connect(transport: peer)
        #expect(try await client.listAllTools().map(\.name) == ["deploy", "broken"])
        _ = try await client.callTool(name: "broken", arguments: ["data": AnyCodable([String: String]())])
        #expect(await peer.calls("tools/call").last?.headers == [:])
        #expect(await diagnostics.messages.isEmpty)
        await client.close()
    }

    @Test(arguments: [true, false])
    func refreshesAllPagesAndRetriesOnce(withErrorData: Bool) async throws {
        let firstPage = #"{"tools":[],"nextCursor":"two"}"#
        let secondPage = #"{"tools":[\#(regionTool)]}"#
        let peer = RequestPeer(["tools/list": [firstPage, secondPage],
                                "tools/call": [withErrorData ? detailedMismatch : mismatch, emptyContent]])
        let client = McpClient(protocolMode: .stateless20260728)
        try await client.connect(transport: peer)
        let options = McpRequestOptions(signal: CancellationToken(), onProgress: { _ in }, logLevel: .debug,
                                        headers: ["X-Route": "one", "mcp-param-region": "stale"])
        let result = try await client.callTool(name: "deploy", arguments: ["region": AnyCodable("eu")], options: options)
        #expect(result.content.isEmpty)
        let lists = await peer.calls("tools/list")
        let calls = await peer.calls("tools/call")
        try #require(lists.count == 2 && calls.count == 2)
        #expect(lists.map(\.headers) == [[:], [:]])
        #expect(lists[1].params["cursor"] as? String == "two")
        for list in lists {
            #expect(list.meta["io.modelcontextprotocol/logLevel"] == nil)
            #expect(list.meta["progressToken"] == nil)
        }
        #expect(calls[0].headers == options.headers)
        #expect(calls[1].headers == ["X-Route": "one", "Mcp-Param-Region": "eu"])
        #expect([calls[0], lists[0], lists[1], calls[1]].map(\.request.id) == [.integer(2), .integer(3), .integer(4), .integer(5)])
        await client.close()
    }

    @Test func secondMismatchPropagatesOnHeaderlessTransport() async throws {
        let peer = RequestPeer(["tools/list": [#"{"tools":[]}"#], "tools/call": [mismatch, detailedMismatch]],
                               sendsHeaders: false)
        let client = McpClient(protocolMode: .stateless20260728)
        try await client.connect(transport: peer)
        let error = McpRPCResponseError(code: -32020, message: "Second mismatch", data: AnyCodable(["header": "Region"]))
        await #expect(throws: error) { _ = try await client.callTool(name: "deploy") }
        #expect(await peer.calls("tools/list").count == 1)
        #expect(await peer.calls("tools/call").count == 2)
        await client.close()
    }

    @Test func failedRefreshPropagates() async throws {
        let failure = #"error:{"code":-32603,"message":"Cannot list tools"}"#
        let peer = RequestPeer(["tools/list": [failure], "tools/call": [mismatch]])
        let client = McpClient(protocolMode: .stateless20260728)
        try await client.connect(transport: peer)
        await #expect(throws: McpError.rpcError(code: -32603, message: "Cannot list tools")) {
            _ = try await client.callTool(name: "deploy")
        }
        #expect(await peer.calls("tools/call").count == 1)
        await client.close()
    }

    @Test func legacyMismatchPropagatesWithoutARefresh() async throws {
        let peer = RequestPeer(["tools/call": [mismatch]])
        let client = McpClient()
        try await client.connect(transport: peer)
        await #expect(throws: McpError.rpcError(code: -32020, message: "Header mismatch")) {
            _ = try await client.callTool(name: "deploy")
        }
        #expect(await peer.calls("tools/list").isEmpty)
        await client.close()
    }

    @Test func cancellationStopsTheRefresh() async throws {
        let peer = RequestPeer(["tools/list": [""], "tools/call": [mismatch]])
        let client = McpClient(requestTimeoutMs: 5_000, protocolMode: .stateless20260728)
        try await client.connect(transport: peer)
        let token = CancellationToken()
        let call = Task { try await client.callTool(name: "deploy", options: .init(signal: token)) }
        let deadline = ContinuousClock.now + .seconds(4)
        while await peer.calls("tools/list").isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await peer.calls("tools/list").count == 1)
        token.cancel()
        await #expect(throws: CancellationError.self) { _ = try await call.value }
        #expect(await peer.calls("tools/call").count == 1)
        await client.close()
    }

    @Test func pagesKeepOtherToolsAndFailedRefreshKeepsSnapshot() async throws {
        let other = #"{"name":"other","inputSchema":{"properties":{"region":{"type":"string","x-mcp-header":"Other"}}},"outputSchema":{"type":"integer"}}"#
        let initial = #"{"tools":[\#(regionTool),\#(other)]}"#
        let changed = regionTool.replacingOccurrences(of: "Region", with: "Zone")
        let partial = #"{"tools":[\#(changed),\#(brokenTool)],"nextCursor":"next"}"#
        let incomplete = #"{"tools":[\#(regionTool)],"nextCursor":"next"}"#
        let failure = #"error:{"code":-32603,"message":"Page unavailable"}"#
        let badOutput = #"{"content":[],"structuredContent":"not an integer"}"#
        let peer = RequestPeer(["tools/list": [initial, partial, incomplete, failure, #"{"tools":[]}"#],
                                "tools/call": [badOutput, emptyContent, badOutput]])
        let client = McpClient(protocolMode: .stateless20260728)
        try await client.connect(transport: peer)
        _ = try await client.listAllTools()
        let page = try await client.listTools()
        #expect(page.tools.map(\.name) == ["deploy"])
        #expect(page.nextCursor == "next")
        let args = ["region": AnyCodable("eu")]
        await #expect(throws: McpError.self) { _ = try await client.callTool(name: "other", arguments: args) }
        await #expect(throws: McpError.rpcError(code: -32603, message: "Page unavailable")) {
            _ = try await client.listAllTools()
        }
        _ = try await client.callTool(name: "deploy", arguments: args)
        _ = try await client.listAllTools()
        #expect(try await client.callTool(name: "other", arguments: args).structuredContent == AnyCodable("not an integer"))
        #expect(await peer.calls("tools/call").map(\.headers) == [
            ["Mcp-Param-Other": "eu"], ["Mcp-Param-Zone": "eu"], [:],
        ])
        await client.close()
    }
}
