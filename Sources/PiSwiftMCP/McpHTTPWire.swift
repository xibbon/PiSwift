import Foundation

/// Encode a value for an MCP request header.
func mcpEncodedHeaderValue(_ value: String) -> String {
    let bytes = value.utf8
    let wrapped = bytes.count >= 11 && value.hasPrefix("=?base64?") && value.hasSuffix("?=")
    if !wrapped, bytes.first != 0x20, bytes.last != 0x20,
       bytes.allSatisfy({ (0x20...0x7E).contains($0) }) {
        return value
    }
    return "=?base64?" + Data(bytes).base64EncodedString() + "?="
}

private struct McpHTTPErrorBody: Decodable {
    let jsonrpc: String
    let error: McpRPCResponseError
}

/// An HTTP error body can omit its ID or supply a different ID.
func mcpHTTPResponseError(in body: String) -> McpRPCResponseError? {
    guard let parsed = try? JSONDecoder().decode(McpHTTPErrorBody.self, from: Data(body.utf8)),
          parsed.jsonrpc == "2.0" else { return nil }
    return parsed.error
}

struct McpStatelessErrorResponse: Encodable {
    let jsonrpc = "2.0"
    let id: JsonRpcId
    let error: McpRPCResponseError
}

/// Read a stateless error when the legacy decoder cannot represent its code.
func mcpStatelessResponseError(in data: Data) -> (id: JsonRpcId, error: McpRPCResponseError)? {
    struct Response: Decodable {
        let id: JsonRpcId
        let error: McpRPCResponseError

        private enum CodingKeys: CodingKey { case jsonrpc, id, error, method, result }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            guard try values.decode(String.self, forKey: .jsonrpc) == "2.0",
                  !values.contains(.method), !values.contains(.result) else {
                throw McpError.protocolError("Invalid JSON-RPC error response")
            }
            id = try values.decode(JsonRpcId.self, forKey: .id)
            error = try values.decode(McpRPCResponseError.self, forKey: .error)
        }
    }

    guard let response = try? JSONDecoder().decode(Response.self, from: data) else { return nil }
    return (response.id, response.error)
}
