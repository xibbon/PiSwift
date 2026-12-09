import Foundation
import PiSwiftAI
import PiSwiftSchema
import Testing
@testable import PiSwiftMCP

private func bindings(_ json: String) throws -> [McpToolHeaderBinding] {
    guard case .object(let schema) = try SchemaValue.parse(json: json) else {
        throw McpError.protocolError("Expected object in test schema")
    }
    return try mcpToolHeaderBindings(schema)
}

@Suite("MCP tool header values and annotations")
struct M4ToolHeaderTests {
    @Test(arguments: [
        ("us-west1", "us-west1"), ("us west 1", "us west 1"), ("", ""),
        ("Hello, 世界", "=?base64?SGVsbG8sIOS4lueVjA==?="),
        (" padded ", "=?base64?IHBhZGRlZCA=?="), ("line1\nline2", "=?base64?bGluZTEKbGluZTI=?="),
        ("\tindented", "=?base64?CWluZGVudGVk?="),
        ("=?base64?literal?=", "=?base64?PT9iYXNlNjQ/bGl0ZXJhbD89?="),
    ])
    func encodesHeaderValue(input: String, expected: String) {
        #expect(mcpEncodedHeaderValue(input) == expected)
    }

    @Test(arguments: [
        ("tools/list", "{}", nil as String?),
        ("tools/call", #"{"name":"my-tool"}"#, "my-tool"),
        ("prompts/get", #"{"name":"greet"}"#, "greet"),
        ("resources/read", #"{"uri":"file:///a%20b.txt"}"#, "file:///a%20b.txt"),
        ("tools/call", #"{"name":"café"}"#, "=?base64?Y2Fmw6k=?="),
    ])
    func standardRequestHeaders(method: String, params: String, expectedName: String?) throws {
        let data = Data(#"{"id":1,"method":"\#(method)","params":\#(params)}"#.utf8)
        let request = try JSONDecoder().decode(McpOutgoingMessageInfo.self, from: data)
        var expected = ["Mcp-Method": method]
        expected["Mcp-Name"] = expectedName
        #expect(request.standardHeaders == expected)
    }

    @Test func findsNestedBindings() throws {
        let schema = #"""
        {"type":"object","properties":{
          "region":{"type":"string","x-mcp-header":"Region"},
          "options":{"type":"object","properties":{"verbose":{"type":["null","boolean","null"],"x-mcp-header":"Verbose"}}},
          "count":{"type":"integer","x-mcp-header":"Count"},"query":{"type":"string"}
        }}
        """#
        #expect(try bindings(schema) == [.init(path: ["region"], header: "Region"),
                                         .init(path: ["options", "verbose"], header: "Verbose"),
                                         .init(path: ["count"], header: "Count")])
    }

    @Test(arguments: ["const", "default", "examples", "enum"])
    func ignoresInstanceData(keyword: String) throws {
        let schema = #"{"properties":{"config":{"type":"object","\#(keyword)":{"x-mcp-header":"nope"}}}}"#
        #expect(try bindings(schema).isEmpty)
    }

    @Test(arguments: [
        (#"{"v":{"type":"string","x-mcp-header":""}}"#, "must be a non-empty string"),
        (#"{"v":{"type":"string","x-mcp-header":3}}"#, "must be a non-empty string"),
        (#"{"v":{"type":"object","x-mcp-header":"Data"}}"#, #""Data" must be on a string, integer, or boolean property"#),
        (#"{"v":{"type":"array","items":{"type":"string"},"x-mcp-header":"Items"}}"#, #""Items" must be on a string, integer, or boolean property"#),
        (#"{"v":{"type":"null","x-mcp-header":"Nil"}}"#, #""Nil" must be on a string, integer, or boolean property"#),
        (#"{"v":{"type":"number","x-mcp-header":"Ratio"}}"#, #""Ratio" must be on a string, integer, or boolean property"#),
        (#"{"v":{"x-mcp-header":"Value"}}"#, #""Value" must be on a string, integer, or boolean property"#),
        (#"{"a":{"type":"string","x-mcp-header":"Region"},"b":{"type":"string","x-mcp-header":"Region"}}"#, #""Region" is not unique"#),
        (#"{"z":{"type":"string","x-mcp-header":"MyField"},"a":{"type":"string","x-mcp-header":"myfield"}}"#, #""myfield" is not unique"#),
        (#"{"v":{"type":"string","x-mcp-header":"My Region"}}"#, #""My Region" is not a valid header name"#),
        (#"{"v":{"type":"string","x-mcp-header":"Region:Primary"}}"#, #""Region:Primary" is not a valid header name"#),
        (#"{"v":{"type":"string","x-mcp-header":"Région"}}"#, #""Région" is not a valid header name"#),
        (#"{"v":{"type":"string","x-mcp-header":"Region\t1"}}"#, "\"Region\t1\" is not a valid header name"),
        (#"{"v":{"items":{"type":"string","x-mcp-header":"Item"}}}"#, "outside of nested properties"),
        (#"{"v":{"anyOf":[{"type":"string","x-mcp-header":"Value"}]}}"#, "outside of nested properties"),
        (#"{"v":{"type":["boolean","integer"],"x-mcp-header":"Value"}}"#, #""Value" must be on a string, integer, or boolean property"#),
    ])
    func rejectsBadProperties(properties: String, detail: String) {
        #expect(throws: McpHeaderAnnotationError(detail)) {
            try bindings(#"{"type":"object","properties":\#(properties)}"#)
        }
    }

    @Test func rejectsAnnotationsInDefinitionsAndOnRoot() {
        #expect(throws: McpHeaderAnnotationError("outside of nested properties")) {
            try bindings(#"{"$defs":{"id":{"type":"string","x-mcp-header":"Id"}}}"#)
        }
        #expect(throws: McpHeaderAnnotationError("on the schema root")) {
            try bindings(#"{"type":"object","x-mcp-header":"Root"}"#)
        }
    }

    @Test func stopsAfterDepth64() throws {
        func nested(_ depth: Int) -> String {
            String(repeating: #"{"properties":{"v":"#, count: depth)
                + #"{"type":"string","x-mcp-header":"Deep"}"# + String(repeating: "}}", count: depth)
        }
        #expect(try bindings(nested(64)) == [.init(path: Array(repeating: "v", count: 64), header: "Deep")])
        #expect(try bindings(nested(65)).isEmpty)
    }

    private let exampleBindings = [
        McpToolHeaderBinding(path: ["region"], header: "Region"), .init(path: ["priority"], header: "Priority"),
        .init(path: ["verbose"], header: "Verbose"), .init(path: ["options", "mode"], header: "Mode"),
    ]

    @Test func mirrorsPrimitiveArguments() {
        let args: [String: Any] = ["region": " us-west1", "priority": 42, "verbose": false, "options": ["mode": "fast"]]
        #expect(mcpToolParamHeaders(exampleBindings, arguments: args) == [
            "Mcp-Param-Region": "=?base64?IHVzLXdlc3Qx?=", "Mcp-Param-Priority": "42",
            "Mcp-Param-Verbose": "false", "Mcp-Param-Mode": "fast",
        ])
    }

    @Test func omitsMissingAndNonPrimitiveArguments() {
        let args: [String: Any] = ["region": NSNull(), "priority": 1.5, "options": "flat"]
        #expect(mcpToolParamHeaders(exampleBindings, arguments: args).isEmpty)
        #expect(mcpToolParamHeaders(exampleBindings, arguments: ["region": ["nested": 0], "verbose": [1, 2]]).isEmpty)
        #expect(mcpToolParamHeaders(exampleBindings, arguments: [:]).isEmpty)
    }

    @Test(arguments: [(-0.0, "0"), (1e20, "100000000000000000000"), (1e21, "1e+21"),
                      (1.0000000000000001e18, "1000000000000000100")])
    func usesJavaScriptNumberText(number: Double, expected: String) {
        #expect(mcpToolParamHeaders(exampleBindings, arguments: ["region": number]) == ["Mcp-Param-Region": expected])
    }
}
