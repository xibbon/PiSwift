import Foundation
import PiSwiftAI
import PiSwiftMCP
import Testing

@Suite("MCP v1.9.0 schema and naming")
struct McpSchemaNamingV190Tests {
    // packages/mcp/test/input-schema.test.ts
    @Test("accepts property names every provider takes, at any depth")
    func acceptsNames() {
        #expect(isMcpInputSchemaDeclarable(["type": "object", "properties": ["a.b-c_1": ["type": "string"]]]))
        #expect(isMcpInputSchemaDeclarable(["properties": ["op": ["enum": ["$gt"], "default": ["$gt": 1]]]]))
        #expect(isMcpInputSchemaDeclarable(["properties": [String(repeating: "X", count: 64): true]]))

        let data = ["properties": ["$gt": 1]]
        for keyword in ["const", "enum", "default", "examples"] {
            #expect(isMcpInputSchemaDeclarable(["properties": ["op": [keyword: [data]]]]))
            #expect(isMcpInputSchemaDeclarable(["$defs": [keyword: data]]))
        }
        for value in [false, 3, "x", NSNull()] as [Any] {
            #expect(isMcpInputSchemaDeclarable(value))
            #expect(isMcpInputSchemaDeclarable(["properties": value]))
        }
        #expect(isMcpInputSchemaDeclarable(nil))
    }

    // packages/mcp/test/input-schema.test.ts
    @Test("rejects other property names, also nested and in definitions")
    func rejectsNames() {
        let invalid = ["properties": ["$vectorSearch": [String: Any]()]]
        #expect(!isMcpInputSchemaDeclarable(invalid))
        #expect(!isMcpInputSchemaDeclarable(["properties": ["filter": ["properties": ["StartTime<": [:]]]]]))
        #expect(!isMcpInputSchemaDeclarable(["properties": [:], "$defs": ["x": ["properties": ["a b": [:]]]]]))
        for name in ["", "á", "x\n", String(repeating: "x", count: 65)] {
            #expect(!isMcpInputSchemaDeclarable(["properties": [name: false]]))
        }
        #expect(!isMcpInputSchemaDeclarable([invalid]))
        #expect(!isMcpInputSchemaDeclarable(["properties": [invalid]]))
        #expect(!isMcpInputSchemaDeclarable(["properties": ["default": invalid]]))
        let tool = McpTool(name: "query", inputSchema: AnyCodable(invalid))
        #expect(!isMcpInputSchemaDeclarable(tool.inputSchema))
        #expect(!isMcpInputSchemaDeclarable(invalid.mapValues(AnyCodable.init)))
    }

    @Test("checks ordered entries and schemas in mixed containers")
    func checksOrderedEntries() throws {
        let invalid = try OrderedJSON.parse(#"{"properties":{"a b":{}}}"#)
        let valid = try OrderedJSON.parse(#"{"properties":{"a_b":{}}}"#)
        let mixed: [Any] = [AnyCodable(["type": "null"]), valid, invalid]
        for keyword in ["oneOf", "anyOf", "allOf"] {
            #expect(!isMcpInputSchemaDeclarable(["items": [keyword: mixed]]))
        }
        #expect(isMcpInputSchemaDeclarable(OrderedJSON.array([valid])))
        #expect(!isMcpInputSchemaDeclarable(OrderedJSON.array([valid, invalid])))
        #expect(isMcpInputSchemaDeclarable(OrderedJSON.object([("examples", invalid)])))
        // These two keys compare equal as Swift strings. Each wire name needs a check.
        let properties = OrderedJSON.object([("K", .null), ("\u{212A}", .null)])
        #expect(!isMcpInputSchemaDeclarable(["properties": properties]))
        #expect(!isMcpInputSchemaDeclarable(OrderedJSON.object([("properties", properties)])))
    }

    // packages/mcp/test/naming.test.ts
    @Test("skips heading lines that end in a colon")
    func skipsHeadings() {
        #expect(mcpServerSummary(description: nil, instructions: "Azure MCP server usage rules:\n- Use azd for deployments.")
            == "- Use azd for deployments.")
        #expect(mcpServerSummary(description: nil, instructions: "Only a heading:") == "Only a heading:")
        #expect(mcpServerSummary(description: "\u{FEFF} First: \r\n\n Second:  \n", instructions: "Ignored.") == "First:")
        #expect(mcpServerSummary(description: "\u{FEFF}", instructions: "First:\r\n\n Second: \n Details. ")
            == "Details.")
        #expect(mcpServerSummary(description: "\u{85}Detail\u{85}", instructions: nil) == "\u{85}Detail\u{85}")
        #expect(mcpServerSummary(description: "First:\u{2028}Details.", instructions: nil) == "First:\u{2028}Details.")
    }

    @Test("sets the result schema title on content items")
    func setsContentItemTitle() {
        let expected: [String: Any] = [
            "type": "object",
            "properties": [
                "content": [
                    "type": "array",
                    "items": [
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
                    ],
                ],
                "isError": ["type": "boolean"],
                "structuredContent": [String: Any](),
            ],
            "required": ["content"],
            "additionalProperties": true,
        ]
        #expect(AnyCodable(createMcpResultSchema(nil)) == AnyCodable(expected))
    }
}
