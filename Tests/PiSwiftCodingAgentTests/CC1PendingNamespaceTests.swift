import Foundation
import PiSwiftAI
import PiSwiftAgent
import Testing
@testable import PiSwiftCodingAgent

private struct ConnectionError: LocalizedError {
    var errorDescription: String? { "connection refused" }
}

private struct Gate: Sendable {
    let ready: Task<Void, any Error>
    let release: @Sendable () -> Void

    init(fails: Bool = false) {
        let (stream, control) = AsyncStream<Void>.makeStream()
        release = { control.finish() }
        ready = Task {
            for await _ in stream {}
            try Task.checkCancellation()
            if fails { throw ConnectionError() }
        }
    }
}

private func sessionWith(_ extensionUnderTest: InlineExtension) async throws -> AgentSession {
    let model = getModel(provider: .openai, modelId: "gpt-4o-mini")
    let auth = AuthStorage(":memory:")
    auth.setRuntimeApiKey(model.provider, "test")
    let session = try await createAgentSession(.init(authStorage: auth, model: model, offline: true,
        resourceLoader: TestResourceLoader(), inlineExtensions: [createCodemodeExtension(), extensionUnderTest],
        sessionManager: .inMemory(), settingsManager: .inMemory())).session
    session.setActiveToolsByName(["codemode"])
    return session
}

private func script(_ code: String, in session: AgentSession) async throws -> String {
    c1QueueToolCalls([ToolCall(id: "script", name: "codemode", arguments: ["code": AnyCodable(code)])], in: session)
    try await session.prompt("go")
    let results = session.messages.compactMap { message -> ToolResultMessage? in
        guard case .toolResult(let result) = message, result.toolName == "codemode" else { return nil }
        return result
    }
    let result = try #require(results.last)
    #expect(!result.isError)
    let items = result.content.compactMap { if case .text(let block) = $0 { block.text } else { nil } }
    let header = try #require(items.first)
    #expect(header.wholeMatch(of: /^Script (completed|failed)\nWall time \d+\.\d seconds\nOutput:\n/) != nil)
    return items.dropFirst().joined(separator: "\n")
}

private func echo(_ namespace: ToolNamespace, member: String = "echo", exposure: ToolExposure = .codemode) -> CustomTool {
    CustomTool(name: namespace.name + "__" + member, label: member, description: "Echo text.",
        parameters: ["type": AnyCodable("object"), "properties": AnyCodable(["text": ["type": "string"]]),
                     "required": AnyCodable(["text"])],
        execute: { _, args, _, _, _ in
            AgentToolResult(content: [.text(TextContent(text: "echo: " + (args["text"]?.value as? String ?? "")))])
        }, exposure: exposure, namespace: namespace)
}

private func openLab(_ open: @escaping @Sendable () throws -> Void) -> CustomTool {
    CustomTool(name: "open_lab", label: "open_lab", description: "Register the lab's tools.",
        parameters: ["type": AnyCodable("object")],
        execute: { _, _, _, _, _ in
            try open()
            return AgentToolResult(content: [.text(TextContent(text: "opened"))])
        }, exposure: .codemode)
}

@Suite(.timeLimit(.minutes(1)))
struct CC1PendingSessionTests {
    // v1.10.0 agent-session-codemode.test.ts:256–310
    @Test("lists a pending namespace as connecting, and a script's call to its tool waits for the tool")
    func lab() async throws {
        let lab = ToolNamespace(name: "lab", description: "Lab tools")
        let gate = Gate()
        defer { gate.release() }
        let session = try await sessionWith(InlineExtension(name: "lab") { pi in
            try pi.registerPendingNamespace(lab, ready: gate.ready).get()
            try pi.registerTool(openLab {
                try pi.registerTool(echo(lab)).get()
                gate.release()
            }).get()
        })
        defer { session.dispose() }
        let result = try await script(#"const echoed = tools.lab.echo({ text: "hi" }); await tools.open_lab({}); return await echoed;"#, in: session)
        let section = try #require(getCurrentSystemMessage(session.messages)?.sections?["codemode"])
        #expect(section.contains("\n- lab (connecting: its tools are not listed yet; a call to one by name waits for it): Lab tools"))
        #expect(result == "echo: hi")
        let updates = session.messages.compactMap { message -> [[String: Any]]? in
            guard case .toolResult(let result) = message, result.toolName == "codemode" else { return nil }
            return (result.details?.value as? [String: Any])?["calls"] as? [[String: Any]]
        }
        let rows = try #require(updates.last)
        #expect(rows.compactMap { $0["name"] as? String } == ["lab__echo", "open_lab"])
        #expect(rows.compactMap { $0["status"] as? String } == ["ok", "ok"])
    }

    @Test func lateToolsUseValidationAndHooks() async throws {
        let lab = ToolNamespace(name: "lab")
        let gate = Gate()
        defer { gate.release() }
        let calls = LockedState<[String]>([])
        let session = try await sessionWith(InlineExtension(name: "policies") { pi in
            pi.registerPendingNamespace(lab, ready: gate.ready)
            pi.on("tool_call") { (event: ToolCallEvent, _) in
                guard event.toolName.hasPrefix("lab__") else { return nil }
                calls.withLock { $0.append(event.toolName) }
                return ToolCallEventResult(block: true, reason: "permission denied")
            }
            try pi.registerTool(openLab {
                try pi.registerTool(echo(lab)).get()
                try pi.registerTool(echo(lab, member: "secret", exposure: .hidden)).get()
                try pi.registerTool(echo(lab, member: "model", exposure: .modelOnly)).get()
                gate.release()
            }).get()
        })
        defer { session.dispose() }
        let result = try await script("""
            await tools.open_lab({});
            const reasons = [];
            for (const call of [() => tools.lab.echo({}), () => tools.lab.echo({text:"hi"}),
                                () => tools.lab.secret({}), () => tools.lab.model({})]) {
                try { await call() } catch(e) { reasons.push(e.message) }
            }
            return reasons.join("|");
            """, in: session)
        #expect(result.contains("text"))
        #expect(result.contains("permission denied"))
        #expect(result.components(separatedBy: "Its tools: lab__echo").count == 3)
        #expect(calls.withLock { $0 } == ["lab__echo"])
    }

    @Test func reloadAndReplacement() async throws {
        let captured = LockedState<[HookAPI]>([])
        let fixture = InlineExtension(name: "capture") { pi in captured.withLock { $0.append(pi) } }
        let initial = try await sessionWith(fixture)
        let runtime = AgentSessionRuntime(agentDir: ".", factory: { _ in try await sessionWith(fixture) },
                                          initialSession: initial)
        defer { runtime.dispose() }
        let gate = Gate()
        defer { gate.release() }
        let ns = ToolNamespace(name: "lab")
        for reload in [true, false] {
            let old = try #require(captured.withLock { $0.last })
            try old.registerPendingNamespace(ns, ready: gate.ready).get()
            #expect(old.getPendingNamespaces().count == 1)
            if reload {
                _ = await initial.reloadExtensions()
            } else {
                try await runtime.replaceSession(args: .init(cwd: ".", agentDir: ".", sessionManager: .inMemory(),
                                                             sessionStartEvent: .init(reason: .new)))
            }
            let new = try #require(captured.withLock { $0.last })
            #expect(new !== old)
            #expect(new.getPendingNamespaces().isEmpty)
            #expect(old.getPendingNamespaces().isEmpty)
            #expect(throws: HookAPIError.self) { try old.validateActive() }
            #expect(throws: HookAPIError.self) { try old.registerPendingNamespace(ns, ready: gate.ready).get() }
            #expect(throws: HookAPIError.self) { try old.registerTool(echo(ns)).get() }
            #expect(!gate.ready.isCancelled)
        }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct CC1PendingRegistryTests {
    @Test func replacementAndExactKeys() async throws {
        let api = HookAPI()
        let old = Gate(fails: true), current = Gate(), other = Gate()
        defer { old.release(); current.release(); other.release() }
        let names = ["é", "e\u{301}", "É"]
        for name in names {
            try api.registerPendingNamespace(.init(name: name), ready: name.utf8.elementsEqual(names[0].utf8)
                ? old.ready : other.ready).get()
        }
        var original = api.getPendingNamespaces()
        let first = try #require(original.first)
        original.removeAll()
        api.registerPendingNamespace(.init(name: names[0], description: "new"), ready: current.ready)
        old.release()
        await #expect(throws: ConnectionError.self) { try await first.ready.value }
        let snapshot = api.getPendingNamespaces()
        #expect(snapshot.map { Array($0.namespace.name.utf8) } == names.map { Array($0.utf8) })
        #expect(snapshot.first?.namespace.description == "new")
        current.release()
        try await snapshot.first?.ready.value
        #expect(api.getPendingNamespaces().count == 2)
        other.release()
        for entry in snapshot { try await entry.ready.value }
        #expect(api.getPendingNamespaces().isEmpty)
    }

    @Test func knownNamespaceKeepsMetadata() throws {
        let api = HookAPI(), gate = Gate()
        defer { gate.release() }
        api.registerPendingNamespace(.init(name: "lab", description: "pending"), ready: gate.ready)
        let tools = [ToolInfo(name: "lab__echo", description: "echo", exposure: .deferred,
                              namespace: .init(name: "lab", description: "known"))]
        let section = try #require(createCodemodeSection(tools, pending: api.getPendingNamespaces(),
                                                        active: [], mode: .on, budget: 0))
        #expect(section.contains("- lab (connecting: its tools are not listed yet; a call to one by name waits for it): known"))
        #expect(!section.contains("pending"))
        let namespaces = codemodeNamespaces(tools, pending: api.getPendingNamespaces(), keepFirst: true)
        #expect(namespaces.count == 1)
        #expect(namespaces.first?.pending == true)
        #expect(namespaces.first?.description == "known")
    }

    #if os(macOS)
    @Test func sdkDylibAndInlineShareRegistration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Pending.swift")
        try """
        import PiExtensionSDK
        @_cdecl("piExtensionMain")
        public func piExtensionMain(_ raw: UnsafeMutableRawPointer) {
            withExtensionAPI(raw) { pi in
                let pending: [PendingNamespace] = pi.getPendingNamespaces()
                if let shared = pending.first {
                    pi.registerPendingNamespace(ToolNamespace(name: "plugin"), ready: shared.ready)
                }
            }
        }
        """.write(to: source, atomically: true, encoding: .utf8)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let sdk = try #require(ExtensionCompiler.sdkPathsAt(root.appendingPathComponent(".build/out/Products/Debug").path)
                               ?? ExtensionCompiler.resolveSDKPaths())
        let path = try await ExtensionCompiler.compileSingleFile(sourcePath: source.path, cacheDir: directory.path,
                                                                sdkPaths: sdk)
        let registry = ToolRegistrationRegistry(), bus = createEventBus(), gate = Gate()
        defer { gate.release() }
        let captured = LockedState<HookAPI?>(nil)
        let inline = ExtensionLoader.load(InlineExtension(name: "inline") { api in
            captured.withLock { $0 = api }
            try api.registerPendingNamespace(.init(name: "inline"), ready: gate.ready).get()
        }, cwd: directory.path, eventBus: bus, toolRegistrationRegistry: registry)
        defer { inline.hook?.dispose() }
        let hook = try ExtensionDylibLoader.loadAndInitialize(dylibPath: path, extensionPath: source.path,
            eventBus: bus, cwd: directory.path, toolRegistrationRegistry: registry)
        defer { hook.dispose() }
        let api = try #require(captured.withLock { $0 })
        let snapshot = api.getPendingNamespaces()
        #expect(snapshot.map(\.namespace.name) == ["inline", "plugin"])
        gate.release()
        for entry in snapshot { try await entry.ready.value }
        #expect(api.getPendingNamespaces().isEmpty)
    }
    #endif
}

private func output(_ result: AgentToolResult) -> String {
    result.content.dropFirst().compactMap { if case .text(let block) = $0 { block.text } else { nil } }
        .joined(separator: "\n")
}

private func rows(_ result: AgentToolResult) -> [[String: Any]] {
    (result.details?.value as? [String: Any])?["calls"] as? [[String: Any]] ?? []
}

private func placeholder(_ name: String) -> AgentTool {
    AgentTool(label: name, name: name, description: "Example tool", parameters: ["type": AnyCodable("object")]) {
        _, _, _, _ in AgentToolResult(content: [])
    }
}

private struct PendingScript: Sendable {
    let api = HookAPI()
    let gate: Gate
    let available = LockedState<[AgentTool]>([])
    let called = LockedState<[String]>([])
    let namespace = ToolNamespace(name: "ns", description: "Namespace")
    let entries: [PendingNamespace]

    init(fails: Bool = false) {
        gate = Gate(fails: fails)
        api.registerPendingNamespace(namespace, ready: gate.ready)
        entries = api.getPendingNamespaces()
    }

    func run(_ code: String, wait: Duration = .seconds(60), signal: CancellationToken? = nil,
             update: AgentToolUpdateCallback? = nil) async throws -> AgentToolResult {
        var context = CustomToolContext(sessionManager: .inMemory(),
            modelRegistry: ModelRegistry(.inMemory(), modelsStore: InMemoryModelsStore(), networkEnabled: false),
            model: nil, isIdle: { true }, hasPendingMessages: { false }, abort: {},
            events: createEventBus(), sendMessage: { _, _ in })
        context.setNestedToolHost(tools: []) { name, args, _ in
            called.withLock { $0.append(name) }
            return AgentToolCallOutcome(toolCall: AgentToolCall(id: "script/1", name: name, arguments: args),
                result: AgentToolResult(content: [.text(TextContent(text: name))]), isError: false)
        }
        context.liveTools = { available.withLock { $0 } }
        var options = CodemodeToolOptions(getToolNamespace: { _ in namespace }, defaultTimeoutMs: 5_000,
                                          getPendingNamespaces: { api.getPendingNamespaces() })
        options.pendingWait = wait
        return try await executeCodemode(toolCallId: "script", params: ["code": AnyCodable(code)],
                                         signal: signal, onUpdate: update, context: context, options: options)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct CC1PendingExecutionTests {
    @Test(arguments: [0, 10, 11, -1])
    func unavailable(_ count: Int) async throws {
        let host = PendingScript(fails: count < 0)
        defer { host.gate.release() }
        let names = (0..<max(0, count)).map { "ns__tool\($0)" }
        let result = try await host.run("try { await tools.ns.missing({}) } catch(e) { return e.message }") { update in
            if rows(update).first?["status"] as? String == "running" {
                host.available.withLock { $0 = names.map(placeholder) + [placeholder("ns2__foreign")] }
                host.gate.release()
            }
        }
        let prefix = #"Tool "ns__missing" is not available: ns "#
        let reason = count < 0 ? "failed to connect: connection refused" : count == 0 ? "has no tools" :
            "has no such tool. Its tools: ns__tool0, ns__tool1, ns__tool2, ns__tool3, ns__tool4, ns__tool5, ns__tool6, ns__tool7, ns__tool8, ns__tool9" + (count == 11 ? ", ..." : "")
        #expect(output(result) == prefix + reason)
        #expect(rows(result).first?["status"] as? String == "error")
        #expect(rows(result).first?["error"] as? String == prefix + reason)
        #expect(host.api.getPendingNamespaces().isEmpty)
    }

    @Test(arguments: [true, false])
    func mixedSpellingAndProgress(evenAfterRejection: Bool) async throws {
        let host = PendingScript(fails: evenAfterRejection)
        defer { host.gate.release() }
        let running = LockedState<[String]>([])
        let result = try await host.run("return await tools.Ns.Tool({})") { update in
            guard let row = rows(update).first, row["status"] as? String == "running",
                  let name = row["name"] as? String else { return }
            running.withLock { $0.append(name) }
            if name == "ns__Tool" {
                host.available.withLock { $0 = [placeholder("ns__tool")] }
                host.gate.release()
            }
        }
        #expect(running.withLock { $0 } == ["ns__Tool", "ns__tool"])
        #expect(output(result) == "ns__tool")
        #expect(host.called.withLock { $0 } == ["ns__tool"])
        #expect(rows(result).count == 1)
        #expect(rows(result).first?["name"] as? String == "ns__tool")
        #expect(rows(result).first?["id"] as? String == "script/1")
        #expect(rows(result).first?["status"] as? String == "ok")
    }

    @Test func callAndLookupCeilings() async throws {
        let host = PendingScript()
        defer { host.gate.release() }
        #expect(CodemodeToolOptions().pendingWait == .milliseconds(60_000))
        let start = ContinuousClock.now
        let result = try await host.run("""
            const status = await api('ns');
            try { await tools.ns.tool({}) } catch(e) { return status + "\\n" + e.message }
            """, wait: .milliseconds(15))
        #expect(start.duration(to: .now) >= .milliseconds(30))
        #expect(output(result) == """
            // ns (connecting: its tools are not listed yet; a call to one by name waits for it)
            Tool "ns__tool" is not available: ns is still connecting after a minute
            """)
        #expect(host.api.getPendingNamespaces().count == 1)
    }

    @Test(arguments: [true, false])
    func endingWaitDoesNotCancelSharedTask(abort: Bool) async throws {
        let host = PendingScript()
        defer { host.gate.release() }
        let token = CancellationToken()
        let code = abort ? "return await tools.ns.tool({})" :
            "tools.ns.tool({}); await api({query:'x'}); return 'done'"
        let result = try await host.run(code, signal: token) { update in
            if abort, rows(update).first?["status"] as? String == "running" { token.cancel() }
        }
        #expect((result.isError == true) == abort)
        if !abort { #expect(output(result) == "done") }
        #expect(rows(result).count == 1)
        #expect(rows(result).first?["status"] as? String == "cancelled")
        #expect(!host.gate.ready.isCancelled)
        #expect(host.api.getPendingNamespaces().count == 1)
        let next = try await host.run("return await tools.ns.tool({})") { update in
            if rows(update).first?["status"] as? String == "running" {
                host.available.withLock { $0 = [placeholder("ns__tool")] }
                host.gate.release()
            }
        }
        try await host.entries.first?.ready.value
        #expect(output(next) == "ns__tool")
        #expect(host.called.withLock { $0 } == ["ns__tool"])
    }
}

extension CC1PendingSessionTests {
    @Test func namedLookupsAndUnscopedSearch() async throws {
        let lab = ToolNamespace(name: "lab", description: "Lab tools")
        let second = ToolNamespace(name: "second")
        let first = Gate(), other = Gate()
        defer { first.release(); other.release() }
        let session = try await sessionWith(InlineExtension(name: "discovery") { pi in
            try pi.registerPendingNamespace(lab, ready: first.ready).get()
            try pi.registerPendingNamespace(second, ready: other.ready).get()
            try pi.registerTool(openLab {
                try pi.registerTool(echo(lab)).get()
                first.release()
                try pi.registerTool(echo(second, exposure: .deferred)).get()
                other.release()
            }).get()
        })
        defer { session.dispose() }
        let result = try await script("""
            // @options: {"timeout_ms":5000}
            const first = await api({query: "echo"});
            const named = Promise.all([api("lab", "second"), describeTool("lab__echo"),
                describeNamespace("lab"), searchTools("echo", {namespace: "lab"})]);
            const early = await searchTools("echo");
            await tools.open_lab({});
            const [both, tool, ns, hits] = await named;
            return [first.includes("not searched, still connecting: lab, second"),
                !early.some(x => x.name == "lab__echo"),
                both.includes("lab__echo"), both.includes("second__echo"),
                tool.includes("lab__echo"), ns.tools.includes("lab__echo"),
                hits.some(x => x.name == "lab__echo"),
                !ALL_TOOLS.some(x => x.name == "lab__echo")].join(",");
            """, in: session)
        #expect(result == "true,true,true,true,true,true,true,true")
    }
}

extension CC1PendingRegistryTests {
    @Test func failedFactoryRejectsLaterCalls() throws {
        let captured = LockedState<HookAPI?>(nil)
        let result = ExtensionLoader.load(InlineExtension(name: "failure") { api in
            captured.withLock { $0 = api }
            throw ConnectionError()
        }, cwd: ".", eventBus: createEventBus())
        #expect(result.error != nil)
        let api = try #require(captured.withLock { $0 })
        let gate = Gate()
        defer { gate.release() }
        guard case .failure(let error) = api.registerPendingNamespace(.init(name: "lab"), ready: gate.ready) else {
            Issue.record("An inactive API accepted a namespace")
            return
        }
        #expect(error.localizedDescription == #"Extension "<inline:failure>" failed to load and its API is no longer active."#)
        #expect(api.getPendingNamespaces().isEmpty)
    }
}

extension CC1PendingExecutionTests {
    @Test func replacementDoesNotRedirectCapturedWait() async throws {
        let host = PendingScript(fails: true), next = Gate()
        defer { host.gate.release(); next.release() }
        let result = try await host.run("try { await tools.ns.tool({}) } catch(e) { return e.message }") { update in
            if rows(update).first?["status"] as? String == "running" {
                host.api.registerPendingNamespace(host.namespace, ready: next.ready)
                host.gate.release()
            }
        }
        #expect(output(result) == #"Tool "ns__tool" is not available: ns failed to connect: connection refused"#)
        #expect(host.api.getPendingNamespaces().count == 1)
    }

    @Test func rejectedLookupRebuildsWithoutConnectionError() async throws {
        let host = PendingScript(fails: true)
        defer { host.gate.release() }
        let result = try await host.run("""
            const lookup = api({namespace:"ns"});
            try { await tools.ns.missing({}) } catch {}
            return await lookup;
            """) { update in
            if rows(update).first?["status"] as? String == "running" { host.gate.release() }
        }
        #expect(output(result) == #"// no namespace named "ns""#)
    }
}
