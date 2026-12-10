import PiSwiftAI
import Testing
@testable import PiSwiftCodemodeDiscovery

struct DeclarationTests {
    @Test("names nothing for a string, an object's fields one level deep with const values, and union variants' fields")
    func outputFields() throws {
        #expect(describeToolOutput("t", schema: try .parse(#"{"type":"string"}"#)) == nil)
        let result = try OrderedJSON.parse("""
            {
              "type":"object",
              "properties":{
                "kind":{"const":"page"},
                "items":{"type":"array"},
                "meta":{"type":"object","properties":{"next":{"type":"string"}},"required":["next"]}
              },
              "required":["kind","items"]
            }
            """)
        #expect(describeToolOutput("t", schema: result) == #"`{ kind: "page", items, meta?: { next } }`"#)
        let withDefs = try OrderedJSON.parse("""
            {
              "anyOf":[{"$ref":"#/$defs/Ok"},{"type":"object","properties":{"error":{"type":"string"}}}],
              "$defs":{"Ok":{"type":"object","properties":{"value":{}},"required":["value"]}}
            }
            """)
        #expect(describeToolOutput("t", schema: withDefs) == "`{ value } | { error? }`")
    }

    @Test("renders a short type whole and points to api() for a long one (#11501)")
    func typeOrLookup() throws {
        #expect(describeToolOutput("count", schema: try .parse(#"{"type":"number"}"#)) == "`number`")
        let entries = try OrderedJSON.parse("""
            {"type":"array","items":{"type":"object","properties":{"id":{"type":"string","description":"Id"}}}}
            """)
        #expect(describeToolOutput("entries", schema: entries) == #"a value; `await api("entries")` shows its type"#)
    }

    @Test func orderedPropertiesAndDictionaryFallback() throws {
        let ordered = DiscoverySchema(try .parse("""
            {"type":"object","properties":{"z":{"type":"number"},"a":{"type":"string"}}}
            """))
        let legacy = DiscoverySchema(dictionary: [
            "type": AnyCodable("object"),
            "properties": AnyCodable(["z": ["type": "number"], "a": ["type": "string"]]),
        ])
        let tools = [DiscoveryTool(name: "ordered", input: ordered, output: nil),
                     DiscoveryTool(name: "legacy", input: legacy, output: nil)]
        let catalog = DiscoveryCatalog(tools: tools, namespaces: [])
        let answer = try discover(catalog, global: .api, args: [.string("ordered"), .string("legacy")])
        #expect(answer?.stringValue == """
            tools.ordered(args: { z?: number; a?: string }): Promise<unknown>;

            tools.legacy(args: { a?: string; z?: number }): Promise<unknown>;
            """)
    }

    @Test func sameTitleUsesNodeIdentityAndNoteMode() throws {
        let json = try OrderedJSON.parse("""
            {"title":"Item","type":"object","properties":{"x":{"type":"string","description":"An x."}}}
            """)
        let shared = DiscoverySchema(json)
        let independent = DiscoverySchema(json)
        func input(_ node: DiscoverySchema) -> DiscoverySchema {
            DiscoverySchema(object: [("properties", DiscoverySchema(object: [("child", node)]))])
        }
        var writer = TypeWriter()
        #expect(writer.render(input(shared), full: true, input: true) == "{ child?: Item }")
        #expect(writer.render(input(shared), full: true, input: true) == "{ child?: Item }")
        #expect(writer.render(input(independent), full: true, input: true) == "{ child?: { x?: string /* An x */ } }")
        #expect(writer.render(input(shared), full: false, input: true) == "{ child?: { x?: string /* An x */ } }")
        #expect(writer.declarations == ["type Item = { x?: string /* An x */ };"])
    }
}
