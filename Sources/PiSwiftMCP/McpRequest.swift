import CoreFoundation
import Foundation
import PiSwiftAI
import PiSwiftSchema

/// Return the state for the next attempt, or throw to end the request.
public typealias McpExtensionResultHandler = @Sendable (
    _ result: AnyCodable, _ signal: CancellationToken
) async throws -> String

public typealias McpRequestHandler = @Sendable (
    _ params: AnyCodable?, _ signal: CancellationToken
) async throws -> AnyCodable?

public struct McpRequestOptions: Sendable {
    public var signal: CancellationToken?
    /// Each send starts a new timeout.
    public var timeoutMs: Int?
    public var onProgress: McpProgressHandler?
    /// Override the client log level for this stateless request.
    public var logLevel: McpLoggingLevel?
    public var headers: [String: String]
    public var onExtensionResult: McpExtensionResultHandler?

    public init(
        signal: CancellationToken? = nil,
        timeoutMs: Int? = nil,
        onProgress: McpProgressHandler? = nil,
        logLevel: McpLoggingLevel? = nil,
        headers: [String: String] = [:],
        onExtensionResult: McpExtensionResultHandler? = nil
    ) {
        self.signal = signal
        self.timeoutMs = timeoutMs
        self.onProgress = onProgress
        self.logLevel = logLevel
        self.headers = headers
        self.onExtensionResult = onExtensionResult
    }
}

struct McpInputRequest {
    let key: String
    let method: String
    let params: AnyCodable?
}

/// An input handler can provide an empty answer by returning nil or JSON null.
func mcpInputResponse(_ value: AnyCodable?) -> AnyCodable {
    guard let value, !(value.value is NSNull) else { return AnyCodable([String: Any]()) }
    return value
}

enum McpResultContinuation {
    case input([McpInputRequest], state: String?)
    case extended(type: String, result: AnyCodable)
}

struct McpRequestReply {
    let result: AnyCodable?
    let data: Data

    func continuation(for method: String) throws -> McpResultContinuation? {
        func invalid(_ message: String) -> McpError { .rpcError(code: -32600, message: message) }
        guard let result, let object = result.value as? [String: Any] else {
            throw invalid("Invalid MCP \(method) result")
        }
        guard let type = object["resultType"] else { return nil }
        guard let type = type as? String else {
            throw invalid("Unsupported MCP \(method) result type: \(Self.typeDescription(type))")
        }
        if type == "complete" { return nil }
        if type != "input_required" { return .extended(type: type, result: result) }

        let requests = try inputRequests(object["inputRequests"], method: method)
        if let state = object["requestState"], !(state is String) {
            throw invalid("Invalid request state in MCP \(method) result")
        }
        if object["inputRequests"] == nil && object["requestState"] == nil {
            throw invalid("MCP \(method) result requires input but names neither input requests nor request state")
        }
        return .input(requests, state: object["requestState"] as? String)
    }

    private func inputRequests(_ value: Any?, method: String) throws -> [McpInputRequest] {
        guard let value else { return [] }
        let invalid = McpError.rpcError(code: -32600, message: "Invalid input requests in MCP \(method) result")
        guard let inputs = value as? [String: Any] else { throw invalid }
        let keys: [String]
        if inputs.count > 1 {
            // Dictionary decoding loses wire order. Object.entries visits index keys first.
            guard case .object(let response) = try? SchemaValue.parse(json: data),
                  case .object(let result) = response["result"],
                  case .object(let entries) = result["inputRequests"] else { throw invalid }
            keys = entries.keys
        } else {
            keys = Array(inputs.keys)
        }
        return try keys.map { key in
            guard let input = inputs[key] as? [String: Any], let method = input["method"] as? String,
                  input["params"] == nil || input["params"] is [String: Any] else { throw invalid }
            return McpInputRequest(key: key, method: method, params: input["params"].map(AnyCodable.init))
        }
    }

    /// Match String(resultType) for JSON values outside the string domain.
    private static func typeDescription(_ value: Any) -> String {
        switch value {
        case is NSNull: return "null"
        case let string as String: return string
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            return javaScriptNumberText(number.doubleValue)
        case let array as [Any]:
            return array.map { $0 is NSNull ? "" : typeDescription($0) }.joined(separator: ",")
        default: return "[object Object]"
        }
    }
}
