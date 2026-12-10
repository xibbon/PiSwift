/// Build the schema for the complete MCP tool result. The tool's output schema
/// describes `structuredContent` inside that result.
public func createMcpResultSchema(_ structuredContentSchema: [String: Any]?) -> [String: Any] {
    let contentBlockSchema: [String: Any] = [
        "title": "McpContent",
        "type": "object",
        "properties": [
            "type": ["enum": ["text", "image", "audio", "resource_link", "resource"]],
            "text": ["type": "string"],
            "data": ["type": "string"],
            "mimeType": ["type": "string"],
        ],
        "required": ["type"],
        "additionalProperties": true,
    ]
    return [
        "type": "object",
        "properties": [
            "content": ["type": "array", "items": contentBlockSchema],
            "structuredContent": structuredContentSchema.map {
                relocateMcpResultSchema($0, pointer: "#/properties/structuredContent")
            } ?? [String: Any](),
            "isError": ["type": "boolean"],
        ],
        "required": ["content"],
        "additionalProperties": true,
    ]
}

let mcpSchemaDataKeywords: Set<String> = ["const", "enum", "default", "examples"]
private let mcpSchemaMapKeywords: Set<String> = [
    "properties", "patternProperties", "dependentSchemas", "dependencies", "$defs", "definitions",
]

/// Relocate local references when a schema becomes a subschema of the result.
private func relocateMcpResultSchema(_ schema: Any, pointer: String) -> Any {
    if let values = schema as? [Any] {
        return values.map { relocateMcpResultSchema($0, pointer: pointer) }
    }
    guard let fields = schema as? [String: Any] else { return schema }
    return fields.reduce(into: [String: Any]()) { relocated, field in
        let (key, value) = field
        if key == "$ref", let reference = value as? String,
           reference == "#" || reference.hasPrefix("#/") {
            relocated[key] = pointer + reference.dropFirst()
        } else if mcpSchemaDataKeywords.contains(key) {
            relocated[key] = value
        } else if mcpSchemaMapKeywords.contains(key), let schemas = value as? [String: Any] {
            relocated[key] = schemas.mapValues { relocateMcpResultSchema($0, pointer: pointer) }
        } else {
            relocated[key] = relocateMcpResultSchema(value, pointer: pointer)
        }
    }
}
