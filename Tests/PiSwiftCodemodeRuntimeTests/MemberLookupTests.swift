import PiSwiftAI
import PiSwiftCodemodeRuntime
import Testing

@Suite
struct MemberLookupTests {
    enum Runtime: CaseIterable, Sendable {
        case ordinary, deterministic

        func execute(_ code: String, tools: [String], globals: [String] = []) async throws -> CodemodeExecutionResult {
            let tools = tools.map { CodemodeRuntimeTool(name: $0) }
            let globals = globals.map { CodemodeRuntimeGlobal(name: $0) }
            // Each fixture name contains only ASCII letters, digits, hyphens, underscores, or dots.
            @Sendable func reply(_ call: CodemodeRuntimeCall) -> String {
                "\"\(call.target.rawValue).\(call.name)\""
            }
            switch self {
            case .ordinary:
                let result = await JSCCodemodeEngine.execute(
                    code: code, tools: tools, globals: globals, timeoutMs: 10_000
                ) { call in
                    .init(ok: true, payloadJSON: reply(call))
                }
                return result.execution
            case .deterministic:
                let run = try await JSCCodemodeEngine.start(code: code, options: .init(
                    startedAt: 0, seed: 1, tools: tools, globals: globals, timeoutMs: 10_000,
                    onCall: { call, run in
                        do {
                            try await run.deliver(seq: call.id, now: Double(call.id), id: call.id,
                                                  outcome: .success(json: reply(call)))
                        } catch {
                            Issue.record(error)
                            await run.abort()
                        }
                    }))
                return await run.result.execution
            }
        }

        func expectError(_ expression: String, tools: [String], globals: [String] = [], message: String,
                         sourceLocation: SourceLocation = #_sourceLocation) async throws {
            let result = try await execute("return \(expression);", tools: tools, globals: globals)
            let failure = try #require(result.failure, sourceLocation: sourceLocation)
            #expect(failure.kind == .script, sourceLocation: sourceLocation)
            #expect(failure.name == "TypeError", sourceLocation: sourceLocation)
            #expect(failure.message == message, sourceLocation: sourceLocation)
        }
    }

    // sandbox.test.ts:423 · calls the one tool a member names but for case and punctuation, as models trained on other harnesses write
    @Test(arguments: Runtime.allCases)
    func uniqueFoldedMemberCallsOriginal(runtime: Runtime) async throws {
        let result = try await runtime.execute("""
        return [tools.Echo === tools.echo, tools.Bash === tools.bash, tools.WebSearch === tools["web-search"],
                await tools.WebSearch({}), await tools.mcp__radius.MembersList(), await models.Classify()];
        """, tools: ["echo", "bash", "web-search", "mcp__radius__members_list"], globals: ["models.classify"])
        #expect(result.failure == nil)
        #expect(result.returnedValue == AnyCodable([
            true, true, true, "tool.web-search", "tool.mcp__radius__members_list", "global.models.classify",
        ] as [Any]))
    }

    // sandbox.test.ts:437 · names close matches when a script reads a tool that does not exist
    @Test(arguments: Runtime.allCases)
    func missingToolNamesCloseMatches(runtime: Runtime) async throws {
        let names = ["echo", "e-cho", "web-search"]
        try await runtime.expectError("tools.Echo", tools: names, message:
            #"tools.Echo does not exist. Did you mean tools.echo, tools.e_cho? ALL_TOOLS lists every tool. Check for a member with "Echo" in tools."#)
        try await runtime.expectError("tools.search", tools: names, message:
            #"tools.search does not exist. Did you mean tools.web_search? ALL_TOOLS lists every tool. Check for a member with "search" in tools."#)
        try await runtime.expectError("tools.nothing", tools: names, message:
            #"tools.nothing does not exist. Available: echo, e_cho, web_search. ALL_TOOLS lists every tool. Check for a member with "nothing" in tools."#)
        try await runtime.expectError("tools.billing", tools: ["echo"], globals: ["api"], message:
            #"tools.billing does not exist. Available: echo. await api("billing") shows the APIs it may mean. Check for a member with "billing" in tools."#)
    }

    @Test(arguments: Runtime.allCases)
    func toolReflectionUsesActualKeys(runtime: Runtime) async throws {
        let result = try await runtime.execute("""
        return ['echo' in tools, 'Echo' in tools, 'nothing' in tools, String(tools.toString),
                JSON.stringify(tools), typeof tools[Symbol.iterator], typeof tools.then, typeof tools.toJSON];
        """, tools: ["echo"])
        #expect(result.failure == nil)
        #expect(result.returnedValue == AnyCodable([
            true, false, false, "undefined", "{}", "undefined", "undefined", "undefined",
        ] as [Any]))
    }

    private static let members = ["mcp__radius__members_list", "mcp__radius__orgs_list"]

    // sandbox.test.ts:470 · reads a dotted namespace as the flat tool names below it
    @Test(arguments: Runtime.allCases)
    func dottedPathsShareNamespaceAndToolIdentity(runtime: Runtime) async throws {
        let result = try await runtime.execute("""
        const ns = tools.mcp__radius;
        return [await ns.members_list(), await tools.mcp.radius.orgs_list(), await tools.mcp.radius__orgs_list(),
                Boolean(ns), ns === tools.mcp.radius, ns.members_list === tools.mcp__radius__members_list,
                'mcp__radius' in tools, Object.keys(tools), Object.keys(ns), Object.isFrozen(ns), ALL_TOOLS.map(tool => tool.name)];
        """, tools: Self.members)
        #expect(result.failure == nil)
        #expect(result.returnedValue == AnyCodable([
            "tool.mcp__radius__members_list", "tool.mcp__radius__orgs_list", "tool.mcp__radius__orgs_list",
            true, true, true, false, Self.members, ["members_list", "orgs_list"], true, Self.members,
        ] as [Any]))
    }

    @Test(arguments: Runtime.allCases, [false, true])
    func namespaceErrorNamesMemberAndDiscoveryMethod(runtime: Runtime, hasApi: Bool) async throws {
        let globals = hasApi ? ["api"] : []
        let missHint = hasApi ? #"await api("mcp__radius__member_list") shows the APIs it may mean."#
                              : "ALL_TOOLS lists every tool."
        let callHint = hasApi ? #"await api("mcp__radius") shows them."# : "ALL_TOOLS lists every tool."
        try await runtime.expectError("tools.mcp__radius.member_list", tools: Self.members, globals: globals, message:
            "tools.mcp__radius.member_list does not exist. Available: members_list, orgs_list. \(missHint) " +
            #"Check for a member with "member_list" in tools.mcp__radius."#)
        try await runtime.expectError("await tools.mcp__radius({})", tools: Self.members, globals: globals, message:
            "tools.mcp__radius is a namespace, not a tool: call one of its tools, tools.mcp__radius.members_list(args). \(callHint)")
    }

    @Test(arguments: Runtime.allCases)
    func prefixRequiresExactSpellingAndExplicitToolWins(runtime: Runtime) async throws {
        try await runtime.expectError("tools.mcp__radiu", tools: Self.members, message:
            "tools.mcp__radiu does not exist. Did you mean tools.mcp__radius__members_list, tools.mcp__radius__orgs_list? " +
            #"ALL_TOOLS lists every tool. Check for a member with "mcp__radiu" in tools."#)
        try await runtime.expectError("tools.McpRadius", tools: Self.members, message:
            "tools.McpRadius does not exist. Did you mean tools.mcp__radius__members_list, tools.mcp__radius__orgs_list? " +
            #"ALL_TOOLS lists every tool. Check for a member with "McpRadius" in tools."#)
        let result = try await runtime.execute("""
        return [await tools.mcp__radius(), tools.mcp.radius === tools.mcp__radius];
        """, tools: Self.members + ["mcp__radius"])
        #expect(result.failure == nil)
        #expect(result.returnedValue == AnyCodable(["tool.mcp__radius", true] as [Any]))
    }

    @Test(arguments: Runtime.allCases)
    func suggestionsStopAtFiveAndListingsStopAtTwenty(runtime: Runtime) async throws {
        let names = (1...21).map { "entry\($0)" }
        try await runtime.expectError("tools.entry", tools: names, message:
            "tools.entry does not exist. Did you mean tools.entry1, tools.entry2, tools.entry3, tools.entry4, tools.entry5? " +
            #"ALL_TOOLS lists every tool. Check for a member with "entry" in tools."#)
        let hint = #"ALL_TOOLS lists every tool. Check for a member with "missing" in tools."#
        let firstTwenty = Array(names.prefix(20))
        try await runtime.expectError("tools.missing", tools: firstTwenty, message:
            "tools.missing does not exist. Available: \(firstTwenty.joined(separator: ", ")). \(hint)")
        try await runtime.expectError("tools.missing", tools: names, message: "tools.missing does not exist. \(hint)")
    }

    // v1.9.0 packages/codemode/test/sandbox.test.ts:619–633.
    @Test(arguments: Runtime.allCases)
    func groupedGlobalSuggestsItsOwnMembers(runtime: Runtime) async throws {
        try await runtime.expectError("await models.generateImage()", tools: [],
                                      globals: ["models.classify", "models.generateImages", "api"], message:
            #"models.generateImage does not exist. Did you mean models.generateImages? Check for a member with "generateImage" in models."#)
    }
}
