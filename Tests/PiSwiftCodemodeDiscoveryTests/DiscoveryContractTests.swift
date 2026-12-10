import PiSwiftAI
import PiSwiftCodemodeDiscovery
import Testing

struct DiscoveryContractTests {
    @Test func sharedDescriptionAndRegistrationOrder() {
        let expected = """
            Run JavaScript in a sandbox: the input is the raw body of an async function (not JSON, no code fence). Tools are `await tools.<name>(args)`: the tools you are offered, and the tools and namespaces in the `codemode` section. Calls resolve to JSON values, or text for tools without an output type, and reject on failure, unless a tool with an output type resolves with a value reporting it (check its fields). Only what you `return` or `text()` comes back, so filter, join and count inside the script.
            Before first use, `return await api(...)` shows APIs: a namespace (signatures, or its tool names when it is large), tools by name (with their whole documentation), or `{ query: "what you want to do", namespace? }` to search. Ask for everything you need in one call; "…" marks text cut short.
            Also: `console.log()`, `image(dataUrlOrImageBlock)`, `exit()`, `store(key, value)`/`load(key)` across calls, an optional first line `// @options: {"max_output_tokens": 10000, "timeout_ms": 60000}`.
            """
        #expect(codemodeDescription.utf8.elementsEqual(expected.utf8))
        #expect(DiscoveryGlobal.allCases.map(\.rawValue) == ["api", "searchTools", "describeTool", "describeNamespace"])
    }

    @Test func instructionLimitUsesUTF16AfterCollapsingWhitespace() throws {
        let text = "🦊" + String(repeating: "a", count: 398)
        func view(_ instructions: String) throws -> String? {
            let catalog = DiscoveryCatalog(tools: [], namespaces: [.init(name: "ns", instructions: instructions)])
            return try discover(catalog, global: .api, args: [.string("ns")])?.stringValue
        }
        #expect(try view("\u{FEFF}" + text + " ") == "// ns\n// " + text)
        #expect(try view(text + "x") == #"// ns (instructions: describeNamespace("ns"))"#)
    }

    @Test func shortNotesUseUTF16AndKeepTheWholeNoteAt120() throws {
        func hit(_ note: String) throws -> String {
            let input = OrderedJSON.object([("properties", .object([("x", .object([("description", .string(note))]))]))])
            let catalog = DiscoveryCatalog(tools: [.init(name: "find", inputSchema: input)], namespaces: [])
            return try discover(catalog, global: .api, args: [.object([("query", .string("find"))])])?.stringValue ?? ""
        }
        let prefix = "🦊" + String(repeating: "a", count: 117)
        #expect(try hit(prefix + "b.").contains(" /* " + prefix + "b */"))
        #expect(try hit(prefix + "bc.").contains(" /* " + prefix + "… */"))
    }

    @Test func onlySuccessfulLocalRefExpansionsCountToward32() throws {
        let ref = OrderedJSON.object([("$ref", .string("#/$defs/T"))])
        let members = [("missing", OrderedJSON.object([("$ref", .string("#/missing"))]))]
            + (1...33).map { ("x" + String($0), ref) }
        let input = OrderedJSON.object([
            ("$defs", .object([("T", .object([("type", .string("string"))]))])),
            ("properties", .object(members)),
        ])
        let catalog = DiscoveryCatalog(tools: [.init(name: "f", inputSchema: input, outputSchema: input)], namespaces: [])
        let result = try discover(catalog, global: .api, args: [.string("f")])?.stringValue ?? ""
        let fields = ["missing?: unknown"] + (1...32).map { "x\($0)?: string" } + ["x33?: unknown"]
        let body = "{ " + fields.joined(separator: "; ") + " }"
        #expect(result == "tools.f(args: \(body)): Promise<\(body)>;")
    }

    @Test func distinctUnicodeKeysAndLiteralsSurviveRendering() throws {
        let first = "é"
        let second = "e\u{301}"
        let field = OrderedJSON.object([("enum", .array([.string(first), .string(second)]))])
        let input = OrderedJSON.object([
            ("required", .array([.string(first)])),
            ("properties", .object([(first, field), (second, .bool(false))])),
        ])
        let catalog = DiscoveryCatalog(tools: [.init(name: "f", inputSchema: input)], namespaces: [])
        let result = try discover(catalog, global: .api, args: [.string("f")])?.stringValue ?? ""
        let expected = #"tools.f(args: { "\#(first)": "\#(first)" | "\#(second)"; "\#(second)"?: never }): Promise<unknown>;"#
        #expect(result.utf8.elementsEqual(expected.utf8))
    }

    @Test func literalUsesJavaScriptNumberAndObjectSpelling() throws {
        let literal = OrderedJSON.object([
            ("z", .number("-0.0")), ("2", .number("0.000001")), ("1", .number("1000000000000000000000")),
        ])
        let tool = DiscoveryTool(name: "f", outputSchema: .object([("const", literal)]))
        let catalog = DiscoveryCatalog(tools: [tool], namespaces: [])
        let result = try discover(catalog, global: .api, args: [.string("f")])?.stringValue
        #expect(result == #"tools.f(args: unknown): Promise<{"1":1e+21,"2":0.000001,"z":0}>;"#)
    }

    @Test func sectionChargesUTF16UnitsAndRoundsUp() throws {
        let tool = DiscoveryTool(name: "f", description: "🦊🦊🦊🦊")
        let catalog = DiscoveryCatalog(tools: [tool], namespaces: [])
        let sample = try #require(try discover(catalog, global: .describeTool, args: [.string("f")])?.stringValue)
        let declaration = "### `f`\n" + sample
        let cost = Double((declaration.utf16.count + 3) / 4)
        #expect(codemodeSection(catalog, budget: cost) == "\n" + declaration + "\n")
        #expect(codemodeSection(catalog, budget: cost - 0.5) == "Tools scripts can call: f")
    }

    @Test func namespaceDescriptionAllocationCountsUTF16() {
        // One two-character name leaves 4,089 UTF-16 units for its description.
        let prefix = "🦊" + String(repeating: "a", count: 4_086)
        func section(_ text: String) -> String {
            codemodeSection(.init(tools: [], namespaces: [.init(name: "ns", description: text)]), budget: 0) ?? ""
        }
        #expect(section(prefix + "b").hasSuffix("- ns: " + prefix + "b"))
        #expect(section(prefix + "bc").hasSuffix("- ns: " + prefix + "…"))
    }
}
