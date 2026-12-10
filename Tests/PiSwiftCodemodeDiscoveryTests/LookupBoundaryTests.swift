import Foundation
import PiSwiftAI
import PiSwiftCodemodeDiscovery
import Testing

@Suite struct LookupBoundaryTests {
    @Test("A namespace view fits at 6000 UTF-16 units and gets a summary at 6001")
    func namespaceBudget() throws {
        let heading = "// ns\n// "
        let signature = "\ntools.run(args: unknown): Promise<unknown>;"
        let first = "Run. 😀"
        for size in [6000, 6001] {
            let padding = size - (heading + first + signature).utf16.count
            let description = first + String(repeating: "x", count: padding)
            let catalog = DiscoveryCatalog(tools: [.init(name: "run", description: description, namespace: "ns")],
                                           namespaces: [.init(name: "ns")])
            let view = try apiText(catalog, .string("ns"))
            #expect(view == heading + (size == 6000 ? description : "Run. …") + signature)
        }
    }

    @Test("The namespace index can exceed 6000 UTF-16 units")
    func indexBudget() throws {
        let tools = (0..<300).map {
            DiscoveryTool(name: "test__a_long_unique_tool_name_\($0)", namespace: "test")
        }
        let catalog = DiscoveryCatalog(tools: tools, namespaces: [.init(name: "test")])
        let view = try apiText(catalog, .string("test"))
        #expect(view.utf16.count > 6000)
        #expect(view.contains("// 300 tools, called as tools.test__<name>(args)."))
        #expect(view.hasSuffix("a_long_unique_tool_name_299"))
    }

    @Test("A search hit keeps 600 UTF-16 units and summarizes 601")
    func hitBudget() throws {
        for size in [600, 601] {
            let first = "Run. 😀"
            let description = first + String(repeating: "x", count: size - first.utf16.count)
            let catalog = DiscoveryCatalog(tools: [.init(name: "run", description: description)], namespaces: [])
            let view = try apiText(catalog, .object([("query", .string("run"))]))
            let comment = size == 600 ? description : "Run. …"
            #expect(view == """
                // best matches for "run"
                // \(comment)
                tools.run(args: unknown): Promise<unknown>;
                """)
        }
    }

    @Test("The globals keep distinct matching, empty result, and argument rules")
    func argumentRules() throws {
        let catalog = DiscoveryCatalog(tools: [.init(name: "a-b", namespace: "mcp__ns")], namespaces: [.init(name: "mcp__ns")])
        #expect(try apiText(catalog) == "")
        #expect(try apiText(catalog, .array([])) == "")
        let match = try apiText(catalog, .string("a_b"))
        #expect(try apiText(catalog, .array([.array([.string("a_b")])])) == match)
        #expect(try apiText(catalog, .number("1e2")).contains(#"// no namespace or tool named "100"; searching instead"#))
        #expect(try discover(catalog, global: .describeTool, args: [.string("a_b")])?.stringValue != nil)
        #expect(try discover(catalog, global: .describeTool, args: [.string("A_B")]) == nil)
        #expect(try discover(catalog, global: .describeNamespace, args: [.string("ns")]) == nil)
        #expect(try discover(catalog, global: .searchTools, args: [.string(" "), .null])?.serialized() == "[]")
        let bad: [(DiscoveryGlobal, [OrderedJSON], String)] = [
            (.api, [.array([.array([.object([("toString", .null)])])])], "Cannot convert object to primitive value"),
            (.describeTool, [], "describeTool() expects a tool name"),
            (.describeNamespace, [.null], "describeNamespace() expects a namespace name"),
            (.searchTools, [], "searchTools() expects a query string"),
            (.searchTools, [.string("x"), .object([("limit", .number("0.5"))])], "searchTools() limit must be a positive integer"),
            (.searchTools, [.string("x"), .object([("namespace", .bool(true))])], "searchTools() namespace must be a string")
        ]
        for (global, args, expected) in bad {
            do {
                _ = try discover(catalog, global: global, args: args)
                Issue.record("Expected \(global) to reject the arguments")
            } catch {
                #expect(error.localizedDescription == expected)
            }
        }
    }

    @Test("Suffix matches stop at five, and a namespace takes precedence over a full tool name")
    func precedenceAndLimit() throws {
        let tools = (0..<7).map { DiscoveryTool(name: "group\($0)__run") }
        let catalog = DiscoveryCatalog(tools: tools, namespaces: [])
        let signatures = (0..<5).map { "tools.group\($0)__run(args: unknown): Promise<unknown>;" }
        #expect(try apiText(catalog, .string("run")) == signatures.joined(separator: "\n"))
        let withExact = DiscoveryCatalog(tools: tools + [.init(name: "run")], namespaces: [])
        #expect(try apiText(withExact, .string("run")) == "tools.run(args: unknown): Promise<unknown>;")
        let withNamespace = DiscoveryCatalog(tools: withExact.tools, namespaces: [.init(name: "run")])
        #expect(try apiText(withNamespace, .string("run")) == "// run")
    }

    @Test("An api search rounds up its limit and shows a small scope even for an unrelated query")
    func queryLimits() throws {
        let tools = (0..<9).map { DiscoveryTool(name: "signal_\($0)", namespace: "pool") }
        let catalog = DiscoveryCatalog(tools: tools, namespaces: [.init(name: "pool")])
        let found = try apiText(catalog, .object([("query", .string("  signal ")), ("limit", .number("1.2"))]))
        #expect(found.contains("tools.signal_0("))
        #expect(found.contains("tools.signal_1("))
        #expect(!found.contains("signal_2"))
        let scope = try apiText(catalog, .object([("query", .string("no-match")), ("limit", .number("1")), ("namespace", .string("pool"))]))
        #expect(try scope == apiText(catalog, .string("pool")))
        let legacy = try discover(catalog, global: .searchTools, args: [.string("signal"), .object([("limit", .null)])])
        guard case .array(let hits) = legacy else { Issue.record("Expected a search result array"); return }
        #expect(hits.count == 8)
    }
}
