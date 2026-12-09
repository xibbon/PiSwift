import CoreFoundation
import Foundation
import PiSwiftSchema

/// A property whose argument value also goes into an HTTP request header.
struct McpToolHeaderBinding: Equatable, Sendable {
    let path: [String]
    let header: String
}

struct McpHeaderAnnotationError: Error, Equatable {
    let reason: String

    init(_ detail: String) { reason = "x-mcp-header " + detail }
}

private let annotationKey = "x-mcp-header"
private let dataKeywords: Set<String> = ["const", "default", "enum", "examples"]
private let tokenBytes = Set("!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8)

/// Visit the schema in JSON property order so that the first error names the offending annotation.
func mcpToolHeaderBindings(_ schema: SchemaObject) throws(McpHeaderAnnotationError) -> [McpToolHeaderBinding] {
    var seen = Set<String>()
    var bindings: [McpToolHeaderBinding] = []

    func visit(_ value: SchemaValue, path: [String]?, depth: Int) throws(McpHeaderAnnotationError) {
        guard depth <= 64 else { return }
        if case .array(let values) = value {
            for item in values { try visit(item, path: nil, depth: depth + 1) }
            return
        }
        guard case .object(let object) = value else { return }
        if let annotation = object[annotationKey] {
            guard let path else { throw McpHeaderAnnotationError("outside of nested properties") }
            guard case .string(let header) = annotation, !header.isEmpty else {
                throw McpHeaderAnnotationError("must be a non-empty string")
            }
            guard header.utf8.allSatisfy(tokenBytes.contains) else {
                throw McpHeaderAnnotationError("\"\(header)\" is not a valid header name")
            }
            guard seen.insert(header.lowercased()).inserted else {
                throw McpHeaderAnnotationError("\"\(header)\" is not unique")
            }
            let types: [SchemaValue]
            if case .array(let items) = object["type"] {
                types = items.filter { $0 != .string("null") }
            } else {
                types = [object["type"] ?? .null]
            }
            guard types.count == 1, [.string("string"), .string("integer"), .string("boolean")].contains(types[0]) else {
                throw McpHeaderAnnotationError("\"\(header)\" must be on a string, integer, or boolean property")
            }
            bindings.append(.init(path: path, header: header))
        }
        for (key, child) in object {
            if key == "properties", let path, case .object(let properties) = child {
                for (name, property) in properties {
                    try visit(property, path: path + [name], depth: depth + 1)
                }
            } else if key != annotationKey && !dataKeywords.contains(key) {
                try visit(child, path: nil, depth: depth + 1)
            }
        }
    }

    if case .object(let properties) = schema["properties"] {
        for (name, property) in properties { try visit(property, path: [name], depth: 1) }
    }
    for (key, child) in schema {
        if key == annotationKey { throw McpHeaderAnnotationError("on the schema root") }
        if key != "properties" && !dataKeywords.contains(key) { try visit(child, path: nil, depth: 1) }
    }
    return bindings
}

func mcpToolParamHeaders(_ bindings: [McpToolHeaderBinding], arguments: [String: Any]) -> [String: String] {
    var headers: [String: String] = [:]
    for binding in bindings {
        var value: Any? = arguments
        for key in binding.path { value = (value as? [String: Any])?[key] }
        let name = "Mcp-Param-" + binding.header
        if let text = value as? String {
            headers[name] = mcpEncodedHeaderValue(text)
        } else if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                headers[name] = number.boolValue ? "true" : "false"
            } else {
                let n = number.doubleValue
                if n.isFinite && n.rounded() == n { headers[name] = javaScriptNumberText(n) }
            }
        }
    }
    return headers
}

/// The decoded tool model uses dictionaries. Read the original JSON to retain property order.
func mcpListedToolHeaders(in data: Data) throws -> [Result<[McpToolHeaderBinding], McpHeaderAnnotationError>] {
    guard case .object(let response) = try SchemaValue.parse(json: data),
          case .object(let result) = response["result"], case .array(let tools) = result["tools"] else {
        throw McpError.protocolError("Invalid MCP tools/list result")
    }
    return try tools.map { tool in
        guard case .object(let tool) = tool, case .object(let schema) = tool["inputSchema"] else {
            throw McpError.protocolError("Invalid entry in MCP tools/list result")
        }
        return Result { () throws(McpHeaderAnnotationError) in try mcpToolHeaderBindings(schema) }
    }
}
