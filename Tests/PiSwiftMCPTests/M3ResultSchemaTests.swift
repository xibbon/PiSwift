import PiSwiftAI
import PiSwiftMCP
import Testing

@Suite("createMcpResultSchema")
struct M3ResultSchemaTests {
    @Test("declares the CallToolResult, with any structured content without an output schema")
    func declaresCallToolResultWithoutOutputSchema() throws {
        let schema = createMcpResultSchema(nil)
        let properties = try #require(schema["properties"] as? [String: Any])
        #expect(Set(properties.keys) == ["content", "structuredContent", "isError"])
        #expect(AnyCodable(try #require(properties["structuredContent"])) == AnyCodable([String: Any]()))
        #expect(AnyCodable(try #require(schema["required"])) == AnyCodable(["content"]))
        #expect(schema["additionalProperties"] as? Bool == true)

        let content = try #require(properties["content"] as? [String: Any])
        let block = try #require(content["items"] as? [String: Any])
        #expect(AnyCodable(try #require(block["required"])) == AnyCodable(["type"]))
        #expect(block["additionalProperties"] as? Bool == true)
    }

    @Test("moves the output schema's local references below structuredContent, keeping data and remote references")
    func relocatesLocalReferencesAndKeepsDataAndRemoteReferences() throws {
        let hit: [String: Any] = ["type": "object", "properties": ["id": ["type": "string"]]]
        var hitWithDefault = hit
        hitWithDefault["default"] = ["$ref": "#/stays"]
        let outputSchema: [String: Any] = [
            "type": "object",
            "properties": [
                "hits": ["type": "array", "items": ["$ref": "#/$defs/Hit"]],
                "children": ["type": "array", "items": ["$ref": "#"]],
                "default": ["$ref": "#/definitions/Hit"],
                "remote": ["$ref": "https://example.com/schema.json"],
            ],
            "$defs": ["Hit": hitWithDefault],
            "definitions": ["Hit": hit],
        ]
        let schema = createMcpResultSchema(outputSchema)
        let properties = try #require(schema["properties"] as? [String: Any])
        let moved = try #require(properties["structuredContent"] as? [String: Any])
        let movedProperties = try #require(moved["properties"] as? [String: Any])
        let pointer = "#/properties/structuredContent"
        #expect(AnyCodable(try #require(movedProperties["hits"])) ==
                AnyCodable(["type": "array", "items": ["$ref": "\(pointer)/$defs/Hit"]]))
        #expect(AnyCodable(try #require(movedProperties["children"])) ==
                AnyCodable(["type": "array", "items": ["$ref": pointer]]))
        #expect(AnyCodable(try #require(movedProperties["default"])) ==
                AnyCodable(["$ref": "\(pointer)/definitions/Hit"]))
        #expect(AnyCodable(try #require(movedProperties["remote"])) ==
                AnyCodable(["$ref": "https://example.com/schema.json"]))
        let definitions = try #require(moved["$defs"] as? [String: Any])
        let movedHit = try #require(definitions["Hit"] as? [String: Any])
        #expect(AnyCodable(try #require(movedHit["default"])) == AnyCodable(["$ref": "#/stays"]))
    }
}
