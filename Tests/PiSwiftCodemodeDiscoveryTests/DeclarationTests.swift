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

    @Test func duplicateObjectTypesStopWithinOneSecond() {
        let objectType = DiscoverySchema(.string("object"))
        let duplicateTypes = DiscoverySchema(array: [objectType, objectType])
        let schema = (0..<40).reduce(DiscoverySchema(.bool(false))) { child, _ in
            DiscoverySchema(object: [
                ("type", duplicateTypes),
                ("properties", DiscoverySchema(object: [("child", child)]))
            ])
        }
        let started = ContinuousClock.now
        var writer = TypeWriter()
        #expect(writer.render(schema, full: true, input: true) == "unknown")
        #expect(started.duration(to: .now) < .seconds(1))
    }

    @Test func typeWriterBoundsDepthNodesAndUTF16Length() {
        let string = DiscoverySchema(.object([("type", .string("string"))]))
        func nest(_ levels: Int) -> DiscoverySchema {
            (0..<levels).reduce(string) { child, _ in
                DiscoverySchema(object: [("anyOf", DiscoverySchema(array: [child]))])
            }
        }
        func variants(_ count: Int) -> DiscoverySchema {
            DiscoverySchema(object: [("anyOf", DiscoverySchema(array: Array(repeating: string, count: count)))])
        }
        let literal = DiscoverySchema(.object([("const", .string(String(repeating: "😀", count: 500_000)))]))
        #expect(TypeWriter.verbose(nest(63)) == "string")
        #expect(TypeWriter.verbose(nest(64)) == "unknown")
        #expect(TypeWriter.verbose(variants(9_999)) == "string")
        #expect(TypeWriter.verbose(variants(10_000)) == "unknown")
        #expect(TypeWriter.verbose(literal) == "unknown")
    }

    @Test func deepSchemaWithSmallOutputIsNotRefused() {
        // 50 levels around a 40,000-unit literal: the output is small, but a sum of the
        // text of each level would pass 1,000,000 units.
        let literal = DiscoverySchema(.object([("const", .string(String(repeating: "a", count: 40_000)))]))
        let deep = (0..<50).reduce(literal) { child, _ in
            DiscoverySchema(object: [("anyOf", DiscoverySchema(array: [child]))])
        }
        let text = TypeWriter.verbose(deep)
        #expect(text != "unknown")
        #expect(text.utf16.count < 50_000)
    }

    @Test func overLimitTypeDiscardsNewAliases() {
        let alias = DiscoverySchema(.object([
            ("title", .string("Item")),
            ("properties", .object([("id", .object([("type", .string("number"))]))]))
        ]))
        let large = DiscoverySchema(.object([("const", .string(String(repeating: "a", count: 1_000_000)))]))
        let root = DiscoverySchema(object: [("properties", DiscoverySchema(object: [
            ("item", alias), ("large", large)
        ]))])
        var writer = TypeWriter()
        #expect(writer.render(root, full: true, input: true) == "unknown")
        #expect(writer.declarations.isEmpty)
    }

    @Test func orderedSearchTextBoundsNodesAndUTF8Bytes() {
        let item = DiscoverySchema(.object([("description", .string("item"))]))
        let tail = DiscoverySchema(.object([("description", .string("past the node limit"))]))
        let input = DiscoverySchema(object: [
            ("anyOf", DiscoverySchema(array: Array(repeating: item, count: 4_095) + [tail]))
        ])
        let text = toolSearchText(DiscoveryTool(name: "many", input: input, output: nil))
        #expect(text.split(separator: " ").count == 4_095)
        #expect(!text.contains("past the node limit"))
        let prefix = String(repeating: "é", count: 499_999)
        #expect(toolSearchText(DiscoveryTool(name: "long", description: prefix + "😀")) == prefix)
    }
}
