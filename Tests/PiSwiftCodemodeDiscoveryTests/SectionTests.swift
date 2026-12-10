import Foundation
import PiSwiftAI
@testable import PiSwiftCodemodeDiscovery
import Testing

private let stringSchema = OrderedJSON.object([("type", .string("string"))])

private func sectionFixture() -> DiscoveryCatalog {
    func tool(_ name: String, _ description: String, _ namespace: String? = nil) -> DiscoveryTool {
        .init(name: name, description: description,
              inputSchema: .object([("type", .string("object")), ("properties", .object([]))]),
              outputSchema: stringSchema, namespace: namespace)
    }
    let github = ["a", "b", "c"].map { tool("mcp__github__\($0)", "GitHub \($0).", "mcp__github") }
    let tools = [tool("read_notes", "Read notes.")] + github + [
        tool("mcp__docs__search", "Search docs.", "mcp__docs"),
        tool("mcp__docs__long", String(repeating: "Long ", count: 200), "mcp__docs")
    ]
    return DiscoveryCatalog(tools: tools, namespaces: [
        .init(name: "mcp__github", description: "GitHub server", instructions: "Long usage guide."),
        .init(name: "mcp__docs")
    ])
}

@Suite struct SectionTests {
    @Test("lists tool names and namespaces, without instructions, with a zero budget")
    func zeroBudget() {
        #expect(codemodeSection(sectionFixture(), budget: 0) == """
            Tools scripts can call: read_notes
            Namespaces of tools scripts can call; a namespace is not a tool, api("<namespace>") shows its tools:
            - mcp__docs
            - mcp__github: GitHub server
            """)
    }

    @Test("fills the budget round-robin, cheapest first")
    func roundRobin() throws {
        let catalog = sectionFixture()
        let section = try #require(codemodeSection(catalog, budget: 170))
        #expect(section.contains("### `read_notes`"))
        #expect(!section.contains("Tools scripts can call:"))
        #expect(section.contains("""
            - mcp__docs

            ### `mcp__docs__search`
            """))
        #expect(!section.contains("### `mcp__docs__long`"))
        #expect(section.contains("""
            - mcp__github: GitHub server

            ### `mcp__github
            """))
        #expect(codemodeSection(catalog, budget: 170) == section)
    }

    @Test func equalCostDeclarationsUseCatalogOrder() throws {
        let first = SectionEntry(name: "z", text: "", cost: 10, index: 0)
        let second = SectionEntry(name: "a", text: "", cost: 10, index: 1)
        #expect([second, first].sorted(by: SectionEntry.precedes).map(\.name) == ["z", "a"])

        let catalog = DiscoveryCatalog(tools: [.init(name: first.name), .init(name: second.name)], namespaces: [])
        let text = try #require(codemodeSection(catalog, budget: 35))
        #expect(text.contains("### `z`"))
        #expect(text.contains("Tools scripts can call: a"))
    }

    @Test("shortens namespace descriptions to fit, keeping every name")
    func namespaceDescriptions() throws {
        let many = DiscoveryCatalog(tools: [], namespaces: (0..<100).map {
            .init(name: "ns\($0)", description: String(repeating: "x", count: 400))
        })
        let section = try #require(codemodeSection(many, budget: 0))
        let lines = section.components(separatedBy: "\n").dropFirst()
        #expect(lines.count == 100)
        #expect(lines.joined(separator: "\n").utf16.count <= 4096)
        #expect(lines.last?.range(of: #"^- ns99: x+…$"#, options: .regularExpression) != nil)
    }

    @Test("shows inline tools whatever the budget, and nothing for an empty catalog")
    func forcedInline() throws {
        let section = try #require(codemodeSection(sectionFixture(), budget: 0, inline: ["mcp__docs__long"]))
        #expect(section.contains("""
            - mcp__docs

            ### `mcp__docs__long`
            """))
        #expect(!section.contains("### `mcp__docs__search`"))
        #expect(codemodeSection(DiscoveryCatalog(tools: [], namespaces: []), budget: 1000) == nil)
    }

    @Test("names the script call and result of tools that do not resolve to text, sharing entries of the same shape")
    func offeredShapes() throws {
        let result = try OrderedJSON.parse(#"""
            {"type":"object","properties":{"content":{"type":"array"},"structuredContent":{},"isError":{"type":"boolean"}},"required":["content"]}
            """#)
        let bash = try OrderedJSON.parse(#"""
            {"type":"object","properties":{"output":{"type":"string"},"exitCode":{"type":"number"}},"required":["output","exitCode"]}
            """#)
        let line = offeredToolsLine([
            .init(name: "read", outputSchema: stringSchema),
            .init(name: "bash", outputSchema: bash),
            .init(name: "mcp__billing__list_invoices", outputSchema: result),
            .init(name: "mcp__dev-radius__search", outputSchema: result)
        ])
        #expect(line == """
            In scripts, the tools you are offered resolve to text, except: `tools.bash()` to `{ output, exitCode }`; `tools.mcp__billing__list_invoices()`, `tools.mcp__dev_radius__search()` to `{ content, structuredContent?, isError? }`.
            """)
    }

    @Test("says nothing when every tool resolves to text")
    func allText() {
        #expect(offeredToolsLine([.init(name: "edit", outputSchema: stringSchema)]) == nil)
        #expect(offeredToolsLine([]) == nil)
    }
}
