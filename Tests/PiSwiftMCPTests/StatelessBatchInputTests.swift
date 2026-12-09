import Foundation
import PiSwiftAI
import Testing
@testable import PiSwiftMCP

private actor BatchInputLog {
    var methods: [String] = []

    func record(_ method: String) { methods.append(method) }
}

@Test func batchedHTTPResultKeepsInputHandlerOrder() async throws {
    let server = try LoopbackHTTPServer { request in
        guard let call = try? JSONDecoder().decode(JsonRpcRequest.self, from: Data(request.body.utf8)),
              case .integer(let id) = call.id else { return FixtureReply(400) }
        let result: String
        if call.method == "server/discover" {
            result = #"{"supportedVersions":["2026-07-28"],"capabilities":{}}"#
        } else if (call.params?.value as? [String: Any])?["inputResponses"] == nil {
            result = #"{"resultType":"input_required","inputRequests":{"z":{"method":"first"},"3":{"method":"index"},"a":{"method":"last"}}}"#
        } else {
            result = #"{"contents":[{"uri":"file:///sample","text":"done"}]}"#
        }
        let body = #"[{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}]"#
        return FixtureReply(200, headers: ["Content-Type": "application/json"], body: body)
    }
    let client = McpClient(requestTimeoutMs: 5_000, protocolMode: .stateless20260728)
    let log = BatchInputLog()
    for method in ["first", "index", "last"] {
        await client.setRequestHandler(method) { _, _ in
            await log.record(method)
            return nil
        }
    }
    do {
        try await client.connect(transport: StreamableHTTPTransport(url: await server.start()))
        let contents = try await client.readResource(uri: "file:///sample")
        #expect(contents.first?.text == "done")
        #expect(await log.methods == ["index", "first", "last"])
    } catch {
        await client.close()
        await server.stop()
        throw error
    }
    await client.close()
    await server.stop()
}
