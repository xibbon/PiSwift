import Foundation
import PiSwiftAI

struct McpConnectionResult {
    let version: String
    let capabilities: AnyCodable
    let serverInfo: AnyCodable?
    let instructions: String?

    static func initialize(_ value: AnyCodable?) throws -> Self {
        let invalid = McpError.rpcError(code: -32600, message: "Invalid MCP initialize result")
        guard let object = value?.value as? [String: Any],
              object["protocolVersion"] == nil || object["protocolVersion"] is String,
              object["capabilities"] == nil || object["capabilities"] is [String: Any],
              object["instructions"] == nil || object["instructions"] is String else { throw invalid }

        // Older Swift hosts use servers that omit the version, capabilities, or identity.
        let version = object["protocolVersion"] as? String ?? "2024-11-05"
        let identity = object["serverInfo"] as? [String: Any]
        if object["serverInfo"] != nil {
            guard identity?["name"] is String, identity?["version"] is String else { throw invalid }
        }
        if version == STATELESS_PROTOCOL_VERSION {
            guard identity != nil, object["capabilities"] != nil else { throw invalid }
            throw StatelessInitializeAnswer()
        }
        guard SUPPORTED_PROTOCOL_VERSIONS.contains(version) else {
            throw McpError.initializationFailed("MCP server selected unsupported protocol version \(version)")
        }
        return Self(version: version,
                    capabilities: AnyCodable(object["capabilities"] ?? [String: Any]()),
                    serverInfo: AnyCodable(identity ?? ["name": "", "version": ""]),
                    instructions: object["instructions"] as? String)
    }

    static func discover(_ value: AnyCodable?) throws -> Self {
        guard let object = value?.value as? [String: Any],
              let versions = object["supportedVersions"] as? [String],
              let capabilities = object["capabilities"] as? [String: Any],
              object["instructions"] == nil || object["instructions"] is String else {
            throw McpError.rpcError(code: -32600, message: "Invalid MCP server/discover result")
        }
        guard versions.contains(STATELESS_PROTOCOL_VERSION) else {
            let list = versions.joined(separator: ",")
            throw McpError.initializationFailed("MCP server supports none of this client's protocol versions: \(list)")
        }
        let meta = object["_meta"] as? [String: Any]
        var serverInfo: AnyCodable?
        if let identity = meta?["io.modelcontextprotocol/serverInfo"] as? [String: Any],
           let name = identity["name"] as? String, let version = identity["version"] as? String {
            var info = ["name": name, "version": version]
            info["title"] = identity["title"] as? String
            serverInfo = AnyCodable(info)
        }
        return Self(version: STATELESS_PROTOCOL_VERSION, capabilities: AnyCodable(capabilities),
                    serverInfo: serverInfo, instructions: object["instructions"] as? String)
    }
}

private struct StatelessInitializeAnswer: LocalizedError {
    var errorDescription: String? { "MCP server answered initialize with the stateless protocol revision" }
}

enum McpInitializeRejection {
    case stateless, unknown

    init?(_ error: any Error) {
        if error is StatelessInitializeAnswer {
            self = .stateless
            return
        }
        let code: Double?
        if let rpcCode = Self.rpcCode(error) {
            code = rpcCode
        } else if let http = error as? McpHTTPError, http.status == 400 {
            code = mcpHTTPResponseError(in: http.body)?.code
        } else {
            return nil
        }
        switch code {
        case -32020, -32021, -32022: self = .stateless
        default: self = .unknown
        }
    }

    func failure(rejection: any Error, discovery: any Error) -> any Error {
        let answered = Self.rpcCode(discovery) != nil
        if self == .stateless, !answered, !Self.connectionLost(discovery) { return discovery }
        let cause = self == .stateless && answered ? discovery : rejection
        return McpInitializeRejectedError(message: cause.localizedDescription,
                                          rejection: rejection, discoverError: discovery)
    }

    private static func rpcCode(_ error: any Error) -> Double? {
        if let error = error as? McpRPCResponseError { return error.code }
        if let error = error as? McpError, case .rpcError(let code, _) = error { return Double(code) }
        return nil
    }

    private static func connectionLost(_ error: any Error) -> Bool {
        if let error = error as? McpError {
            return error == .transportClosed || error == .connectionClosed
        }
        if let error = error as? McpTransportError, case .connectionClosed = error { return true }
        return (error as? POSIXError)?.code == .EPIPE
    }
}
