import Foundation
import PiSwiftAI
import PiSwiftChord
import PiSwiftCodemodeDiscovery
import PiSwiftDurable
import PiSwiftDurableTesting
import Testing

@Suite(.timeLimit(.minutes(1)))
struct CodemodeDescribeTests {
    @Test func readDeclarationMatchesTaggedText() throws {
        // v1.9.0 codemode/src/discovery.ts:105–107 surrounds each inline sample with newlines.
        // The verbose read declaration is the v1.5.2 durable/src/tools/read.ts:34–56 sample.
        let expected = """
        ### `read`
        Read the contents of a file. Supports text files and images (jpg, png, gif, webp). Images are sent as attachments. For text files, output is truncated to 2000 lines or 50KB (whichever is hit first). Use offset/limit for large files. When you need the full file, continue with offset until complete.

        codemode tool declaration:
        ```ts
        declare const tools: { read(args: {
          // Maximum number of lines to read
          limit?: number;
          // Line number to start reading from (1-indexed)
          offset?: number;
          // Path to the file to read (relative or absolute)
          path: string;
        }): Promise<string | { data: string; mimeType: string; type: "image"; }>; };
        ```
        """
        #expect(try codemodeSection(tools: [createReadTool()], extensions: [], inlineBudget: 10_000) == "\n" + expected + "\n")
    }

    @Test func malformedLocalReferenceRendersUnknown() {
        // v1.5.2 codemode/test/declarations.test.ts:246; codemode/src/declarations.ts:160-181.
        let schema = AnyCodable(["$defs": ["ok": ["type": "string"]], "$ref": "#/$defs/%E0"] as [String: Any])
        #expect(schemaToType(schema) == "unknown")
    }
    let github = ToolNamespace(name: "mcp__github", description: "GitHub MCP server", instructions: "Pass repositories as owner/name.")

    // v1.9.0 codemode-describe.test.ts:41 · keeps the tool description the same for every conversation
    @Test func fixedDescription() throws {
        let text = codemodeDescription(models: false)
        #expect(text == PiSwiftCodemodeDiscovery.codemodeDescription)
        #expect(text.contains("`await tools.<name>(args)`"))
        #expect(text.contains("`return await api(...)`"))
        #expect(!text.contains("searchTools"))
        #expect(!text.contains("`models`"))
        let withModels = codemodeDescription(models: true)
        #expect(withModels.hasPrefix(text + "\n\n`models` (all functions return promises):\n"))
        let sandbox = DeterministicCodemodeSandbox()
        #expect(try createCodemodeTool(options: .init(sandbox: sandbox, models: false)).description == text)
        #expect(try createCodemodeTool(options: .init(sandbox: sandbox)).description == withModels)
        #expect(!text.contains("QuickJS"))
    }
    // v1.9.0 codemode-describe.test.ts:62 · lists each namespace in one line, then the names of the other tools
    @Test func zeroBudgetSection() throws {
        let read = try e10Tool("read", description: "Read a file.")
        let issues = try e10Tool("list_issues", description: "List issues.")
        let extensions = [Extension(name: "coding", tools: [read]), Extension(name: "github", namespace: github, tools: [issues])]
        #expect(try codemodeSection(tools: [read, issues], extensions: extensions, inlineBudget: 0, offered: []) == """
        Tools scripts can call: read
        Namespaces of tools scripts can call; a namespace is not a tool, api("<namespace>") shows its tools:
        - mcp__github: GitHub MCP server
        """)
    }

    // v1.9.0 codemode-describe.test.ts:75 · with a budget, lists ungrouped tools first, then each namespace's line, then its declarations
    @Test func namespaceDeclarations() throws {
        let read = try e10Tool("read", description: "Read a file.")
        let issues = try e10Tool("list_issues", description: "List issues.")
        let extensions = [Extension(name: "coding", tools: [read]), Extension(name: "github", namespace: github, tools: [issues])]
        let text = try #require(try codemodeSection(tools: [read, issues], extensions: extensions, inlineBudget: 3000))
        #expect(text.contains("### `read`\nRead a file."))
        #expect(text.contains("read(args: {"))
        #expect(text.contains("- mcp__github: GitHub MCP server"))
        #expect(!text.contains("owner/name"))
        #expect(!text.contains("Tools scripts can call:"))
        #expect(try #require(text.range(of: "### `read`")) .lowerBound < #require(text.range(of: "- mcp__github")).lowerBound)
        #expect(try #require(text.range(of: "- mcp__github")).lowerBound < #require(text.range(of: "### `list_issues`")) .lowerBound)
        #expect(text.contains("Promise<string>"))
    }
    private func bashTool() throws -> ToolRegistration {
        try e10Tool("bash", description: "Run a command.", schema: [
            "type": "object", "properties": ["output": ["type": "string"], "exitCode": ["type": "number"]],
            "required": ["output", "exitCode"]
        ])
    }

    // v1.9.0 codemode-describe.test.ts:94 · starts with what offered tools resolve to in scripts, saying nothing of those that resolve to text
    @Test func offeredResults() throws {
        let read = try e10Tool("read", description: "Read a file.")
        let bash = try bashTool()
        let extensions = [Extension(name: "coding", tools: [read, bash])]
        #expect(try codemodeSection(tools: [], extensions: extensions, inlineBudget: 0, offered: [read, bash]) ==
                "In scripts, the tools you are offered resolve to text, except: `tools.bash()` to `{ output, exitCode }`.")
        #expect(try codemodeSection(tools: [], extensions: extensions, inlineBudget: 0, offered: [read]) == nil)
    }

    // v1.9.0 codemode-describe.test.ts:104 · lists a namespace without tools, and nothing without tools and namespaces
    // :110 · keeps the section identical before and after a namespace's (deferred) tools appear
    @Test func namespaceWithoutToolsAndStableDeferredSection() throws {
        let read = try e10Tool("read")
        let before = try codemodeSection(tools: [read], extensions: [Extension(name: "coding", tools: [read]), Extension(name: "github", namespace: github)], inlineBudget: 0, offered: [])
        let deferred = try e10Tool("list_issues", deferred: true)
        let after = try codemodeSection(tools: [read], extensions: [Extension(name: "coding", tools: [read]), Extension(name: "github", namespace: github, tools: [deferred])], inlineBudget: 0, offered: [])
        #expect(before == after)
        #expect(before?.contains("- mcp__github: GitHub MCP server") == true)
        #expect(try codemodeSection(tools: [], extensions: [Extension(name: "github", namespace: github)], inlineBudget: 0, offered: [])?.contains("- mcp__github") == true)
        #expect(try codemodeSection(tools: [], extensions: [], inlineBudget: 0, offered: []) == nil)
    }
    // v1.9.0 codemode-describe.test.ts:121 · lists what fits the budget, every namespace before any is complete, with no counts in headings
    @Test func budgetRoundsAndOmissions() throws {
        let tools = try (0..<30).map { try e10Tool("tool\($0)", description: String(repeating: "x", count: 200)) }
        let read = try e10Tool("read", description: "Read a file.")
        let text = try #require(try codemodeSection(tools: [read] + tools, extensions: [Extension(name: "coding", tools: [read]), Extension(name: "github", namespace: github, tools: tools)], inlineBudget: 400))
        #expect(text.contains("### `read`"))
        #expect(text.contains("- mcp__github: GitHub MCP server"))
        #expect(!text.contains("tool29"))
        #expect(!text.contains("not listed)"))
    }
    // v1.9.0 codemode-describe.test.ts:50 · puts a tool in its extension's namespace; the first extension naming a tool wins
    @Test func firstExtensionNamingAToolWins() throws {
        let shared = try e10Tool("read")
        let issues = try e10Tool("list_issues")
        let first = namespacesOf([Extension(name: "coding", tools: [shared]), Extension(name: "github", namespace: github, tools: [issues, shared])])
        #expect(first["read"] == nil)
        #expect(first["list_issues"] == github)
        let second = namespacesOf([Extension(name: "github", namespace: github, tools: [issues, shared]), Extension(name: "coding", tools: [shared])])
        #expect(second["read"] == github)
    }

    private func namespacedTool(_ name: String, description: String, namespace: ToolNamespace,
                                deferred: Bool? = nil) throws -> ToolRegistration {
        try defineTool(name: name, description: description,
                       parameters: ["type": "object", "properties": ["path": ["type": "string", "description": "File path"]]],
                       args: JSONValue.self, namespace: namespace, deferred: deferred) { _, _, _ -> ToolExecutionOutcome in
            .result(.init(output: []))
        }
    }

    // v1.9.1 codemode-describe.test.ts:62
    @Test func toolNamespacesOverrideTheExtensionNamespace() throws {
        let slack = ToolNamespace(name: "mcp__slack", description: "Slack MCP server")
        let mcp = ToolNamespace(name: "mcp", description: "MCP")
        let issues = try namespacedTool("list_issues", description: "List issues.", namespace: github)
        let channels = try namespacedTool("list_channels", description: "List channels.", namespace: slack)
        let other = try e10Tool("other", description: "Another tool.")
        let tools = [issues, channels, other]
        let extensions = [Extension(name: "mcp", namespace: mcp, tools: tools)]

        #expect(namespacesOf(extensions) == ["list_issues": github, "list_channels": slack, "other": mcp])
        let section = try #require(try codemodeSection(tools: tools, extensions: extensions, inlineBudget: 0, offered: []))
        #expect(section.contains("- mcp__github: GitHub MCP server"))
        #expect(section.contains("- mcp__slack: Slack MCP server"))

        let catalog = try discoveryCatalog(Agent(extensions: extensions, callable: tools))
        #expect(catalog.tools.map(\.namespace) == [github.name, slack.name, mcp.name])
        let api = try #require(discover(catalog, global: .api, args: [.string(github.name)])?.stringValue)
        #expect(api.contains("tools.list_issues("))
        #expect(!api.contains("tools.list_channels("))
        let described = try #require(try discover(catalog, global: .describeNamespace, args: [.string(github.name)]))
        #expect(described["description"]?.stringValue == github.description)
        #expect(described["instructions"]?.stringValue == github.instructions)
        #expect(described["tools"]?.serialized() == #"["list_issues"]"#)
    }

    @Test func duplicateToolUsesTheFirstRegistrationsNamespace() throws {
        let slack = ToolNamespace(name: "mcp__slack", description: "Slack MCP server")
        let first = try namespacedTool("lookup", description: "First lookup.", namespace: github)
        let second = try namespacedTool("lookup", description: "Second lookup.", namespace: slack)
        let later = Extension(name: "second", tools: [second])
        let grouped = Extension(name: "first", tools: [first])
        let ungrouped = Extension(name: "first", tools: [try e10Tool("lookup")])

        #expect(namespacesOf([grouped, later])["lookup"] == github)
        #expect(namespacesOf([ungrouped, later])["lookup"] == nil)
        #expect(declaredNamespaces([grouped, later]) == [github, slack])
    }

    @Test func firstNamespaceDeclarationSuppliesTheMetadata() throws {
        let shadowed = ToolNamespace(name: github.name, description: "Later description.", instructions: "Later instructions.")
        let first = try namespacedTool("issues", description: "List issues.", namespace: github)
        let second = try namespacedTool("lookup", description: "Look up an issue.", namespace: shadowed)

        #expect(declaredNamespaces([Extension(name: "mcp", namespace: github, tools: [second])]) == [github])
        #expect(declaredNamespaces([Extension(name: "mcp", tools: [first, second])]) == [github])
        #expect(declaredNamespaces([Extension(name: "mcp", tools: [first]), Extension(name: "other", namespace: shadowed)]) == [github])
    }

    @Test func removingTheLastToolRegistrationRemovesItsNamespace() async throws {
        let empty = ToolNamespace(name: "empty", description: "No tools yet.")
        let issues = try namespacedTool("list_issues", description: "List issues.", namespace: github, deferred: true)
        let emptyExtension = Extension(name: "empty", namespace: empty)
        let before = Agent(extensions: [Extension(name: "mcp", tools: [issues]), emptyExtension], callable: [issues], deferred: [issues])
        let after = Agent(extensions: [Extension(name: "mcp"), emptyExtension])
        let ext = try createCodemodeExtension(options: .init(sandbox: DeterministicCodemodeSandbox()))
        let section = try #require(ext.sections.first)

        #expect(try discoveryCatalog(before).namespaces.map(\.name) == [empty.name, github.name])
        #expect(try discoveryCatalog(after).namespaces.map(\.name) == [empty.name])
        let beforeText = try #require(await section.render(.init(conversationId: rootConversationID, agent: before), .background))
        let afterText = try #require(await section.render(.init(conversationId: rootConversationID, agent: after), .background))
        #expect(beforeText.contains("- mcp__github: GitHub MCP server"))
        #expect(!afterText.contains("mcp__github"))
        #expect(afterText.contains("- empty: No tools yet."))
    }

    @Test func resolvedCatalogRetainsCallableOrderAndFirstNamespace() throws {
        let loose = try e10Tool("read")
        let deferred = try e10Tool("issues", deferred: true)
        let hidden = try e10Tool("pi.codemode.internal")
        let offeredOnly = try e10Tool("offered", callers: [.model])
        let empty = ToolNamespace(name: "Zoo", description: "Empty.")
        let other = ToolNamespace(name: "mcp__github", description: "Second declaration.")
        let agent = Agent(extensions: [
            Extension(name: "ungrouped", tools: [loose, offeredOnly]),
            Extension(name: "empty", namespace: empty),
            Extension(name: "first", namespace: github, tools: [deferred, loose]),
            Extension(name: "second", namespace: other)
        ], tools: [offeredOnly, loose], callable: [hidden, deferred, loose], deferred: [deferred])
        let catalog = try discoveryCatalog(agent)
        #expect(catalog.tools.map(\.name) == ["issues", "read"])
        #expect(catalog.tools.map(\.namespace) == [github.name, nil])
        #expect(catalog.namespaces.map(\.name) == [github.name, empty.name])
        #expect(catalog.namespaces.first?.description == github.description)
        #expect(catalog.namespaces.first?.instructions == github.instructions)
    }

    @Test func discoveryUsesTheRegisteredSchemaAndPreservesUnchangedKeysOnDictionaryEdits() async throws {
        let composed = "\u{00e9}"
        let decomposed = "e\u{0301}"
        var tool = try e10Tool("lookup", deferred: true)
        let properties: [(String, JSONValue)] = [
            ("path", ["type": "string", "description": "Original description."]),
            (composed, ["type": "number", "description": "quartzneedle"]),
            (decomposed, ["type": "string", "description": "basaltneedle"])
        ]
        tool.orderedDeclaration["parameters"] = ["type": "object", "properties": .object(JSONObject(properties))]
        func fields(_ tool: ToolRegistration) throws -> [(String, OrderedJSON)] {
            let catalog = try discoveryCatalog(Agent(callable: [tool]))
            return try #require(catalog.tools.first?.inputSchema?["properties"]?.objectEntries)
        }
        let keys = [Array("path".utf8), Array(composed.utf8), Array(decomposed.utf8)]
        #expect(try fields(tool).map { Array($0.0.utf8) } == keys)

        // A direct edit to the old dictionary changes one nested description.
        tool.declaration.parameters["properties"] = AnyCodable(["path": ["type": "string", "description": "Current."]])
        let updated = try fields(tool)
        #expect(updated.map { Array($0.0.utf8) } == keys)
        #expect(updated.map { $0.1["description"]?.stringValue } == ["Current.", "quartzneedle", "basaltneedle"])
        var api = try toolTestApi()
        let agent = Agent(deferred: [tool])
        api.agent = { _ in agent }
        let search = try createToolSearchTool()
        for query in ["quartzneedle", "basaltneedle"] {
            let outcome = try await search.executeOutcome(["query": .string(query)], api, .background)
            guard case .result(let result) = outcome else {
                Issue.record("Tool search parked")
                return
            }
            #expect(result.control?.addTools == ["lookup"])
        }
    }

    // v1.9.0 codemode.ts:255–269 also excludes a deferred-marked tool after it is loaded.
    @Test func loadingDeferredStructuredToolLeavesSectionUnchanged() async throws {
        var tool = try bashTool()
        tool.deferred = true
        var agent = Agent(extensions: [Extension(name: "github", namespace: github, tools: [tool])],
                          callable: [tool], deferred: [tool])
        let ext = try createCodemodeExtension(options: .init(sandbox: DeterministicCodemodeSandbox()))
        let section = try #require(ext.sections.first)
        let before = try await section.render(.init(conversationId: rootConversationID, agent: agent), .background)
        agent.deferred = []
        agent.tools = [tool]
        let after = try await section.render(.init(conversationId: rootConversationID, agent: agent), .background)
        #expect(before == after)
        #expect(after == """
        Namespaces of tools scripts can call; a namespace is not a tool, api("<namespace>") shows its tools:
        - mcp__github: GitHub MCP server
        """)
    }

    // v1.9.0 codemode-describe.test.ts:132 · renders the section from the conversation's extensions and callable tools into the system prompt
    @Test func callablePromptSectionAndGrammar() async throws {
        let setup = HarnessChatSetup()
        try setup.registry.install(createCodemodeExtension(options: .init(sandbox: DeterministicCodemodeSandbox())))
        try setup.registry.install(Extension(name: "tools", tools: [
            e10Tool("read", description: "Read a file."), bashTool(), e10Tool("grep", description: "Search files.", callers: [.tools])
        ]))
        try setup.registry.install(Extension(name: "github", namespace: github, tools: [e10Tool("list_issues", callers: [.tools]), e10Tool("get_issue", deferred: true)]))
        setup.models.setResponses([.message(chatAssistant("hi"))])
        let opened = try await e10Open(setup: setup)
        try await e10Submit(opened)
        let system = try #require(await allEntries(opened.root).first { $0.kind == "pi.system" }?.model?.first)
        let section = try #require(system["sections"]?["codemode"]?.stringValue)
        #expect(section == """
        <codemode>
        In scripts, the tools you are offered resolve to text, except: `tools.bash()` to `{ output, exitCode }`.
        Tools scripts can call: grep
        Namespaces of tools scripts can call; a namespace is not a tool, api("<namespace>") shows its tools:
        - mcp__github: GitHub MCP server
        </codemode>
        """)
        let tool = try #require(system["toolsAdded"]?.arrayValue?.first { $0["name"] == "codemode" })
        // v1.9.0 codemode-describe.test.ts:161–164 compares the complete grammar declaration.
        #expect(tool["constrainedSampling"] == ["type": "grammar", "variants": ["openai_lark": .string(codemodeSourceGrammar)]])
        let registered = try #require(setup.registry.snapshot().tools().first { $0.tool.name == "codemode" }?.tool)
        #expect(registered.callers == [.model])
        #expect(registered.replay == .safe)
        #expect(setup.registry.snapshot().tools().filter { $0.tool.name.hasPrefix("pi.codemode.models.") }.allSatisfy { $0.tool.callers == [.tools] })
        try await opened.harness.close(context: .background)
    }
}
