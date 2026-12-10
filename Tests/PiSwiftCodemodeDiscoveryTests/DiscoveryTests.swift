import Foundation
import PiSwiftAI
import PiSwiftCodemodeDiscovery
import Testing

private func json(_ text: String) throws -> OrderedJSON { try .parse(text) }

private func catalogFixture() throws -> DiscoveryCatalog {
    let content = try DiscoverySchema(json(#"""
        {"title":"McpContent","type":"object","properties":{"type":{"enum":["text","image"]},"text":{"type":"string"}},"required":["type"]}
        """#))
    func result(_ structured: String) throws -> DiscoverySchema {
        DiscoverySchema(object: [
            ("type", DiscoverySchema(.string("object"))),
            ("properties", DiscoverySchema(object: [
                ("content", DiscoverySchema(object: [
                    ("type", DiscoverySchema(.string("array"))), ("items", content)
                ])),
                ("structuredContent", try DiscoverySchema(json(structured)))
            ])),
            ("required", DiscoverySchema(.array([.string("content")])))
        ])
    }
    return try DiscoveryCatalog(tools: [
        DiscoveryTool(
            name: "mcp__github__get_release",
            description: "Get the latest release of a repository. Drafts are left out.",
            input: DiscoverySchema(json(#"""
                {"type":"object","properties":{"repo":{"type":"string","description":"Repository, e.g. octo/cat."}},"required":["repo"]}
                """#)),
            output: result(#"""
                {"type":"object","properties":{"tag":{"type":"string"},"author":{"type":"object","properties":{"login":{"type":"string"}}}}}
                """#),
            namespace: "mcp__github"
        ),
        DiscoveryTool(
            name: "mcp__github__list_issues", description: "List issues of a repository.",
            input: DiscoverySchema(json(#"{"type":"object","properties":{"repo":{"type":"string"},"state":{"enum":["open","closed"]}}}"#)),
            output: result("{}"), namespace: "mcp__github"
        ),
        DiscoveryTool(
            name: "list_invoices",
            description: """
                List invoices of an account.
                Pages hold 10; pass next_cursor for the next page.
                """,
            inputSchema: json(#"""
                {"type":"object","properties":{"account":{"type":"string","description":"Account slug"}},"required":["account"]}
                """#),
            outputSchema: json(#"{"type":"object","properties":{"amount":{"type":"integer","description":"Cents"}}}"#),
            namespace: "billing"
        ),
        DiscoveryTool(name: "read", description: "Read a file.", inputSchema: json(#"{"type":"object","properties":{"path":{"type":"string"}}}"#))
    ], namespaces: [
        DiscoveryNamespace(name: "mcp__github", description: "GitHub", instructions: "Repositories are owner/name."),
        DiscoveryNamespace(name: "billing", description: "Invoices", aliases: ["money"])
    ])
}

func apiText(_ catalog: DiscoveryCatalog, _ args: OrderedJSON...) throws -> String {
    try #require(discover(catalog, global: .api, args: args)?.stringValue)
}

@Suite struct DiscoveryTests {
    @Test("shows a small namespace whole, under its header, in any spelling")
    func smallNamespace() throws {
        let catalog = try catalogFixture()
        let text = try apiText(catalog, .string("GitHub"))
        #expect(try text == apiText(catalog, .string("mcp__github")))
        #expect(text.contains("""
            // mcp__github
            // Repositories are owner/name.
            """))
        #expect(text.contains("// Get the latest release of a repository. Drafts are left out."))
        #expect(text.contains("""
            tools.mcp__github__get_release(args: { repo: string /* Repository, e.g. octo/cat */ }): Promise<{ content: McpContent[]; structuredContent?: { tag?: string; author?: { login?: string } } }>;
            """))
        #expect(text.components(separatedBy: "type McpContent = ").count - 1 == 1)
        #expect(text.components(separatedBy: "content: McpContent[]").count - 1 == 2)
        #expect(try apiText(catalog, .string("money")).contains("tools.list_invoices("))
    }

    @Test("shows a large namespace as an index of its tool names")
    func namespaceIndex() throws {
        let input = try json(#"{"type":"object","properties":{"id":{"type":"string"}}}"#)
        let many = DiscoveryCatalog(tools: (0..<300).map { index in
            DiscoveryTool(name: "big__tool_\(index)",
                          description: "Tool number \(index) does a thing with a long description of what exactly it does.",
                          inputSchema: input, namespace: "big")
        }, namespaces: [.init(name: "big")])
        let text = try apiText(many, .string("big"))
        #expect(text.hasPrefix("""
            // big
            // 300 tools, called as tools.big__<name>(args). Signatures, several names at once: api("tool_0", "tool_1"); search: api({ query: "what you want to do", namespace: "big" }).
            tool_0, tool_1,\u{20}
            """))
        #expect(try apiText(many, json(#"{"tool":"tool_7"}"#)) ==
                "// api() takes tool and namespace names, { query, namespace?, limit? } and { namespace }")
        #expect(try apiText(many, .string("tool_7")).contains("tools.big__tool_7("))
    }

    @Test("shows tools by name with their whole description and field notes")
    func wholeDescription() throws {
        let catalog = try catalogFixture()
        let text = try apiText(catalog, .string("billing.list_invoices"))
        #expect(try text == apiText(catalog, .string("list_invoices")))
        #expect(text.contains("""
            // List invoices of an account.
            // Pages hold 10; pass next_cursor for the next page.
            """))
        #expect(text.contains("Promise<{ amount?: number /* Cents */ }>"))
    }

    @Test("never shows a titled type with less detail than a use asks for")
    func titleDetail() throws {
        let note = "The item's name, " + String(repeating: "long ", count: 40) + "end."
        let input = try json(#"""
            {"type":"object","properties":{"item":{"title":"Item","type":"object","properties":{"name":{"type":"string","description":"\#(note)"}}}}}
            """#)
        let shop = DiscoveryCatalog(tools: [
            .init(name: "shop_create", description: "Create an item.", inputSchema: input)
        ], namespaces: [])
        let text = try apiText(shop, json(#"{"query":"create item"}"#), .string("shop_create"))
        #expect(text.contains(String(note.dropLast()) + " */"))
    }

    @Test("finds a tool by its name within its namespace, and every tool a spelling fits")
    func matchingNames() throws {
        func tool(_ name: String) -> DiscoveryTool {
            DiscoveryTool(name: name, description: "\(name).", namespace: "notes")
        }
        let notes = DiscoveryCatalog(tools: [tool("notes__list"), tool("notes__read")], namespaces: [.init(name: "notes")])
        for name in ["notes.list", "Notes/list", "notes__list", "list"] {
            #expect(try apiText(notes, .string(name)) == """
                // notes
                // notes__list.
                tools.notes__list(args: unknown): Promise<unknown>;
                """)
        }
        let withList = DiscoveryCatalog(tools: notes.tools + [tool("list")], namespaces: notes.namespaces)
        let named = try apiText(withList, .string("notes.list"))
        #expect(named.contains("tools.notes__list("))
        #expect(!named.contains("tools.list("))
        let books = DiscoveryTool(name: "books__list", description: "books__list.", namespace: "books")
        let shelves = DiscoveryCatalog(tools: notes.tools + [books], namespaces: notes.namespaces + [.init(name: "books")])
        let both = try apiText(shelves, .string("list"))
        #expect(both.contains("tools.notes__list("))
        #expect(both.contains("tools.books__list("))
        let single = DiscoveryCatalog(tools: [tool("notes_list")], namespaces: notes.namespaces)
        #expect(try apiText(single, .string("notes.list")).contains(#"// no namespace or tool named "notes.list""#))
    }

    @Test("searches, showing the first hits as signatures and the rest one line each")
    func searchHitLayout() throws {
        let catalog = try catalogFixture()
        let text = try apiText(catalog, json(#"{"query":"repository issues release invoices file"}"#))
        #expect(text.contains(#"// best matches for "repository issues release invoices file""#))
        #expect(text.contains(#"// full signatures: api("<name>")"#))
        #expect(text.range(of: #"\n\w+\([a-z?, ]*\) — "#, options: .regularExpression) != nil)
        #expect(try apiText(catalog, .string("latest release")).contains(#"// no namespace or tool named "latest release"; searching instead"#))
        let billing = try apiText(catalog, .string("billing"))
        #expect(try apiText(catalog, json(#"{"namespace":"billing"}"#)) == billing)
        #expect(try apiText(catalog, json(#"{"query":"invoices","namespace":"billing"}"#)) == billing)
        #expect(try apiText(catalog, json(#"{"query":"x","namespace":"nope"}"#)) == #"// no namespace named "nope""#)
    }

    @Test("shows a search hit's short description whole")
    func shortHit() throws {
        let catalog = try catalogFixture()
        #expect(try apiText(catalog, json(#"{"query":"invoices account","limit":1}"#)).contains("""
            // List invoices of an account.
            // Pages hold 10; pass next_cursor for the next page.
            """))
    }

    @Test("outlines outputs in search hits")
    func outline() throws {
        let catalog = try catalogFixture()
        let text = try apiText(catalog, json(#"{"query":"latest release","limit":1}"#))
        #expect(text.contains("structuredContent?: { tag?: string; author?: {…} }"))
    }

    @Test("leaves the namespace's own text out when searching within it")
    func scopedSearch() throws {
        let catalog = try catalogFixture()
        let options = try json(#"{"namespace":"github"}"#)
        let found = try discover(catalog, global: .searchTools, args: [.string("drafts"), options])
        let names: [String]
        if case .array(let tools) = found { names = tools.compactMap { $0["name"]?.stringValue } }
        else { names = [] }
        #expect(names == ["mcp__github__get_release"])
        #expect(try discover(catalog, global: .searchTools, args: [.string("owner name"), options])?.serialized() == "[]")
    }

    @Test("keeps answering searchTools(), describeTool() and describeNamespace()")
    func legacyGlobals() throws {
        let catalog = try catalogFixture()
        #expect(try discover(catalog, global: .describeTool, args: [.string("read")])?.stringValue?.contains("codemode tool declaration:") == true)
        #expect(try discover(catalog, global: .describeTool, args: [.string("nope")]) == nil)
        #expect(try discover(catalog, global: .describeNamespace, args: [.string("money")])?.serialized() ==
                #"{"name":"billing","description":"Invoices","tools":["list_invoices"]}"#)
        do {
            _ = try discover(catalog, global: .searchTools, args: [.number("1")])
            Issue.record("Expected searchTools() to reject a numeric query")
        } catch {
            #expect(error.localizedDescription == "searchTools() expects a query string")
        }
    }
}
