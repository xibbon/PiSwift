import Foundation
import PiSwiftAI
import PiSwiftCodemodeRuntime
import Testing

@Suite
struct PendingRuntimeTests {
    private let tools = [CodemodeRuntimeTool(name: "mcp__radius__members_list"), .init(name: "mcp__docs__list")]
    private let namespaces = ["mcp__docs", "mcp__docs__deep"]

    // sandbox.test.ts:506
    @Test("calls a pending namespace's tools by name, however the script spells them")
    func pendingCalls() async throws {
        let called = LockedState<[CodemodeRuntimeCall]>([])
        let result = await JSCCodemodeEngine.execute(code: """
            return [
                await tools.mcp__docs__search({ q: 1 }),
                await tools.mcp__docs.search({ q: 2 }),
                await tools.mcp.docs.search({ q: 3 }),
                await tools.MCP.Docs.Search({ q: 4 }),
                await tools.MCP__Docs__Search({ q: 5 }),
                await tools.mcp.docs.List(),
                await tools.MCP.Radius.members_list(),
                await tools.mcp.docs.deep.x({ q: 6 }),
                await tools.mcp.docs.a.b({ q: 7 }),
                "mcp__docs__search" in tools,
            ];
            """, tools: tools, pendingNamespaces: namespaces, timeoutMs: 10_000) { call in
            #expect(call.target == .tool)
            if call.pendingNamespace != nil {
                called.withLock { $0.append(call) }
                let json = OrderedJSON.string(call.name).serialized()
                return .init(ok: true, payloadJSON: "{\"name\":\(json),\"args\":\(call.argsJSON ?? "null")}")
            }
            #expect(call.argsJSON == nil)
            return .init(ok: true, payloadJSON: call.name == "mcp__docs__list" ? #""listed""# : #""members""#)
        }
        #expect(result.execution.failure == nil)
        let expected = try JSONDecoder().decode(AnyCodable.self, from: Data(#"""
            [{"name":"mcp__docs__search","args":{"q":1}},
             {"name":"mcp__docs__search","args":{"q":2}},
             {"name":"mcp__docs__search","args":{"q":3}},
             {"name":"mcp__docs__Search","args":{"q":4}},
             {"name":"mcp__docs__Search","args":{"q":5}},
             "listed","members",
             {"name":"mcp__docs__deep__x","args":{"q":6}},
             {"name":"mcp__docs__a__b","args":{"q":7}},false]
            """#.utf8))
        #expect(result.execution.returnedValue == expected)
        let routes = called.withLock { $0.map(\.pendingNamespace) }
        #expect(routes == Array(repeating: "mcp__docs", count: 5) + ["mcp__docs__deep", "mcp__docs"])

        let nested = await JSCCodemodeEngine.execute(code: "return await tools.mcp__docs__deep({});",
            tools: tools, pendingNamespaces: namespaces, timeoutMs: 10_000) { call in
            #expect(call.pendingNamespace == "mcp__docs")
            return .init(ok: true, payloadJSON: OrderedJSON.string(call.name).serialized())
        }
        #expect(nested.execution.returnedValue == AnyCodable("mcp__docs__deep"))
    }

    @Test func namespaceAndMissingMembers() async {
        func error(_ expression: String, _ tools: [CodemodeRuntimeTool], _ pending: [String]) async -> String? {
            let result = await JSCCodemodeEngine.execute(code: "return \(expression);", tools: tools,
                pendingNamespaces: pending, timeoutMs: 10_000) { _ in
                Issue.record("Unexpected host call")
                return .init(ok: false)
            }
            #expect(result.execution.failure?.name == "TypeError")
            return result.execution.failure?.message
        }
        #expect(await error("await tools.mcp({})", tools, namespaces) ==
            "tools.mcp is a namespace, not a tool: call one of its tools, tools.mcp.radius__members_list(args). ALL_TOOLS lists every tool.")
        #expect(await error("tools.mcp__other__search", tools, namespaces)?.hasPrefix("tools.mcp__other__search does not exist.") == true)
        #expect(await error("tools.mcp__docs__search", tools, [])?.hasPrefix("tools.mcp__docs__search does not exist.") == true)
        #expect(await error("tools.MCP.Docs()", [], namespaces) ==
            "tools.MCP__Docs is a namespace, not a tool: call one of its tools, tools.MCP__Docs.<tool>(args).")
        #expect(await error("tools.mcp.other", [], namespaces) == "tools.mcp.other does not exist.")
    }

    // sandbox.test.ts:565
    @Test("matches a namespace's members in any spelling once its tools are there",
          arguments: MemberLookupTests.Runtime.allCases)
    func registeredMembers(_ runtime: MemberLookupTests.Runtime) async throws {
        let result = try await runtime.execute("""
            return [await tools.MCP.Docs.Search(), await tools.mcp.DOCS.search(), await tools["M-C-P"]["D.o.cs"].Search()];
            """, tools: ["mcp__docs__search"])
        #expect(result.failure == nil)
        #expect(result.returnedValue == AnyCodable(Array(repeating: "tool.mcp__docs__search", count: 3)))
    }

    @Test(arguments: MemberLookupTests.Runtime.allCases)
    func toolPrecedenceAndAmbiguity(_ runtime: MemberLookupTests.Runtime) async throws {
        let result = try await runtime.execute("""
            return [await tools.MCP.Docs(), await tools.mcp__docs(), await tools.MCP.Docs__Search()];
            """, tools: ["mcp__docs", "mcp__docs__search"])
        #expect(result.returnedValue == AnyCodable(["tool.mcp__docs", "tool.mcp__docs", "tool.mcp__docs__search"]))
        try await runtime.expectError("tools.MCP.Docs.GetMe", tools: ["mcp__docs__get_me", "mcp__docs__getme"],
            message: #"tools.MCP__Docs.GetMe does not exist. Did you mean tools.MCP__Docs.get_me, tools.MCP__Docs.getme? ALL_TOOLS lists every tool. Check for a member with "GetMe" in tools.MCP__Docs."#)
    }

    @Test func proxyReflectionAndBridge() async {
        let result = await JSCCodemodeEngine.execute(code: """
            const ns = tools.MCP.X, member = ns.T;
            console.log("ready");
            const missing = await member();
            const literal = await member("undefined");
            await mcp__x__global();
            return [
                Object.hasOwn(ns, "T"), "T" in ns, "mcp__x__T" in tools,
                Object.keys(ns), Object.keys(member), Object.keys(tools),
                JSON.stringify(ns) === undefined, JSON.stringify({member}), JSON.stringify(tools),
                await ns === ns, await member === member, typeof member.then, typeof ns.toJSON,
                Object.isFrozen(console), missing === undefined, literal === "undefined"
            ];
            """, tools: [], globals: [.init(name: "mcp__x__global")], pendingNamespaces: ["mcp__x"],
            timeoutMs: 10_000) { call in
            if call.target == .global {
                #expect(call.pendingNamespace == nil)
            } else {
                #expect(call.name == "mcp__x__T")
                #expect(call.pendingNamespace == "mcp__x")
                #expect(call.argsJSON == (call.id == 1 ? nil : #""undefined""#))
            }
            return .init(ok: true, payloadJSON: call.argsJSON)
        }
        #expect(result.execution.failure == nil)
        #expect(result.execution.returnedValue == AnyCodable([
            false, false, false, [String](), [String](), [String](), true, "{}", "{}",
            true, true, "undefined", "undefined", true, true, true
        ] as [Any]))
        #expect(result.execution.output.count == 1)
    }

    @Test func registeredNamesUseCodeUnits() async {
        let result = await JSCCodemodeEngine.execute(code: """
            // y__é has identifier y___. Its comparable name is y, so it wins over the namespace.
            return [await tools["x__café"](), await tools.x["cafe\u{301}"](), tools.y === tools["y__é"]];
            """, tools: [.init(name: "x__café"), .init(name: "y__é")],
            pendingNamespaces: ["x", "y"], timeoutMs: 10_000) { call in
            .init(ok: true, payloadJSON: call.pendingNamespace == nil ? "false" : "true")
        }
        #expect(result.execution.failure == nil)
        #expect(result.execution.returnedValue == AnyCodable([false, true, true]))
    }

    @Test func missingHostRoute() async {
        let result = await JSCCodemodeEngine.execute(code: "return await tools.MCP.X.T()", tools: [],
            pendingNamespaces: ["mcp__x"], timeoutMs: 10_000) { call in
            .init(ok: false, payloadJSON: "Unknown tool \"\(call.name)\"")
        }
        #expect(result.execution.failure?.message == #"Unknown tool "mcp__x__T""#)
    }

    @Test func abortWhileWaiting() async {
        let signal = CancellationToken()
        let result = await JSCCodemodeEngine.execute(code: "return await tools.mcp.docs.search()", tools: [],
            pendingNamespaces: namespaces, timeoutMs: 10_000, signal: signal) { call in
            signal.cancel()
            await withCheckedContinuation { continuation in
                _ = call.signal.onCancel { continuation.resume() }
            }
            return .init(ok: false)
        }
        #expect(result.execution.failure?.kind == .aborted)
        #expect(result.unfinishedCalls.first?.pendingNamespace == "mcp__docs")
        #expect(result.unfinishedCalls.first?.signal.isCancelled == true)
    }

    // deterministic.test.ts:236
    @Test("hands a pending namespace's calls to onCall by their full names", arguments: [false, true])
    func deterministicCalls(_ watchdog: Bool) async throws {
        let calls = LockedState<[CodemodeRuntimeCall]>([])
        let run = try await JSCCodemodeEngine.start(code: "return await tools.mcp.docs.search({ q: 1 });",
            options: .init(startedAt: 0, seed: 1, pendingNamespaces: ["mcp__docs"], timeoutMs: 10_000,
                           forceWatchdog: watchdog, onCall: { call, run in
                calls.withLock { $0.append(call) }
                do {
                    try await run.deliver(seq: 1, now: 1, id: call.id, outcome: .success(json: call.argsJSON))
                } catch {
                    Issue.record(error)
                    await run.abort()
                }
            }))
        let result = await run.result
        #expect(result.execution.failure == nil)
        #expect(result.execution.returnedValue == AnyCodable(["q": 1]))
        let recorded = calls.withLock { $0 }
        #expect(recorded.count == 1)
        let call = try #require(recorded.first)
        #expect(call.id == 1)
        #expect(call.target == .tool)
        #expect(call.name == "mcp__docs__search")
        #expect(call.pendingNamespace == "mcp__docs")
        #expect(call.argsJSON == #"{"q":1}"#)
    }
}
