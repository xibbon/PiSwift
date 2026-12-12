import PiSwiftAI
import PiSwiftCodemodeDiscovery
import Testing

@Suite
struct PendingDiscoveryTests {
    private let note = "connecting: its tools are not listed yet; a call to one by name waits for it"
    private let comment = "// not searched, still connecting: mcp__blender; look again in a later script, or call a tool by name"
    private let catalog = DiscoveryCatalog(tools: [
        .init(name: "mcp__docs__search", description: "Search.", namespace: "mcp__docs")
    ], namespaces: [
        .init(name: "mcp__blender", description: "Blender", pending: true),
        .init(name: "mcp__docs", pending: true),
        .init(name: "mcp__github", aliases: ["gh"])
    ])

    // discovery.test.ts:255
    @Test("marks a pending namespace without tools as connecting, in the section, api() and searches")
    func connecting() throws {
        let section = try #require(codemodeSection(catalog, budget: 0))
        #expect(section.contains("- mcp__blender (\(note)): Blender"))
        #expect(section.split(separator: "\n").contains("- mcp__docs"))
        func api(_ arg: OrderedJSON) throws -> String? {
            try discover(catalog, global: .api, args: [arg])?.stringValue
        }
        let title = "// mcp__blender (\(note))"
        #expect(try api(.string("mcp__blender")) == title)
        let query = OrderedJSON.object([("query", .string("search"))])
        #expect(try api(query)?.hasSuffix("\n\n" + comment) == true)
        #expect(try api(.object([("query", .string("unrelated"))])) == "// nothing matches \"unrelated\"\n\n" + comment)
        // A scoped search can return the full namespace before ranking.
        #expect(try api(.object([("query", .string("q")), ("namespace", .string("blender"))])) == title)
        #expect(try api(.object([("query", .string("q")), ("namespace", .string("absent"))])) ==
                "// no namespace named \"absent\"")
        let hits = try discover(catalog, global: .searchTools, args: [.string("search")])
        guard case .array(let items) = hits else { Issue.record("Expected an array"); return }
        #expect(items.count == 1)
        #expect(items.first?["name"]?.stringValue == "mcp__docs__search")
    }

    @Test func scopedSearchOnlyNamesConnectingGroupsInScope() throws {
        let catalog = DiscoveryCatalog(tools: [
            .init(name: "big__search", description: String(repeating: "x", count: 6100), namespace: "big")
        ], namespaces: [
            .init(name: "big", aliases: ["both"]),
            .init(name: "mcp__blender", instructions: "  Use   wisely.", aliases: ["both"], pending: true),
            .init(name: "outside", pending: true)
        ])
        let query = OrderedJSON.object([("query", .string("search")), ("namespace", .string("both"))])
        let text = try discover(catalog, global: .api, args: [query])?.stringValue
        #expect(text?.hasSuffix(comment) == true)
        #expect(text?.contains("outside") == false)
        let header = try discover(catalog, global: .api, args: [.string("blender")])?.stringValue
        #expect(header == "// mcp__blender (\(note))\n// Use wisely.")
    }

    @Test func headingUsesSummaryBudget() throws {
        let heading = "😀 (\(note))"
        let group = DiscoveryNamespace(name: "😀", description: String(repeating: "x", count: 4096), pending: true)
        let section = try #require(codemodeSection(.init(tools: [], namespaces: [group]), budget: 0))
        let summary = String(repeating: "x", count: 4096 - heading.utf16.count - 3 - 2 - 1) + "…"
        #expect(section.hasSuffix("- \(heading): \(summary)"))
    }

    // discovery.test.ts:272
    @Test("names the namespaces a lookup reads, not those a search across namespaces would")
    func namedLookups() {
        func named(_ global: DiscoveryGlobal, _ args: [OrderedJSON]) -> [String] {
            namedNamespaces(catalog, global: global, args: args).map(\.name)
        }
        let query = OrderedJSON.object([("query", .string("q"))])
        #expect(named(.api, [.string("docs"), .string("mcp__docs__search"), query]) == ["mcp__docs"])
        #expect(named(.api, [.object([("query", .string("q")), ("namespace", .string("github"))])]) == ["mcp__github"])
        #expect(named(.api, [.string("Docs.Search")]) == ["mcp__docs"])
        #expect(named(.api, [.string("search the docs")]).isEmpty)
        #expect(named(.searchTools, [.string("q")]).isEmpty)
        #expect(named(.searchTools, [.string("q"), .object([("namespace", .string("docs"))])]) == ["mcp__docs"])
        #expect(named(.describeTool, [.string("mcp__docs__search")]) == ["mcp__docs"])
        #expect(named(.describeNamespace, [.string("GitHub")]) == ["mcp__github"])
        #expect(named(.api, [.array([.string(" GH/pull "), .object([("namespace", .string("docs"))])]),
                             .array([.array([.string("blender")])]), .string("github")]) == ["mcp__github", "mcp__docs"])
    }
}
