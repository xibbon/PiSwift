import Foundation
import PiSwiftAI
import PiSwiftChord
import PiSwiftDurableTesting
import PiSwiftTelemetry
import Testing
@testable import PiSwiftDurable

@Suite(.timeLimit(.minutes(1)))
struct HarnessPendingNamespaceTests {
    private func docs(_ tools: [ToolRegistration] = [], pending: Bool = true) -> Extension {
        Extension(name: "docs", namespace: .init(name: "docs", description: "Docs", pending: pending), tools: tools)
    }

    private func open(_ setup: HarnessChatSetup, names: [String],
                      results: SessionTestLog<NestedToolExecutionResult>) async throws -> OpenChatResult {
        let probe = try harnessTestTool("probe", execute: { _, api, context in
            for name in names {
                let namespace = name.utf16.starts(with: "blender__".utf16) ? "blender" : "docs"
                results.append(try await api.executeTool(name, arguments: ["text": "a"], context: context,
                                                         options: .init(namespace: namespace)))
            }
            return .init(output: [])
        })
        try installHarnessTool(probe, setup: setup)
        setup.models.setResponses([.message(try toolCalls([("probe", [:], "c")])), .message(chatAssistant("done"))])
        return try await openChat(setup: setup)
    }

    private func parked(_ opened: OpenChatResult, _ name: String) async throws -> TaskRecord {
        try await eventually {
            opened.harness.tasks.records().contains {
                $0.input["call"]?["name"] == .string(name) && $0.state.status == "sleeping"
            }
        }
        let record = try #require(opened.harness.tasks.records().first { $0.input["call"]?["name"] == .string(name) })
        #expect(record.version == 5)
        #expect(record.state.checkpoint == ["phase": "call"])
        #expect(record.input["namespace"] != nil)
        return record
    }

    // codemode.test.ts:1148, at the executeTool boundary.
    @Test func installThenClearPending() async throws {
        let setup = HarnessChatSetup(clock: TestClock(now: 1000))
        let results = SessionTestLog<NestedToolExecutionResult>(), hooks = SessionTestLog<String>()
        try setup.registry.install(docs())
        try setup.registry.install(Extension(name: "hooks", hooks: [hook(ToolHooks(beforeTool: { call, _, _ in
            if call.parent != nil { hooks.append(call.name) }
            return nil
        }))]))
        let opened = try await open(setup, names: ["docs__Search", "docs__missing"], results: results)
        let submission = try await generationSubmit(opened, "go")
        let waiting = try await parked(opened, "docs__Search")
        #expect(waiting.memos?["pi.tool.pendingUntil"] == 61000)
        let release = HarnessChatSignal()
        let search = try harnessTestTool("docs__search", execute: { args, api, context in
            try await api.details(["progress": 1], context)
            await release.wait()
            return .init(output: [.text(.init(text: "found " + (args["text"]?.stringValue ?? "")))])
        })
        try setup.registry.install(docs([search]))
        try await eventually {
            try await generationLive(opened)?.nestedTools?.first?.details == ["progress": 1]
        }
        let live = try #require(try await generationLive(opened)?.nestedTools?.first)
        #expect(harnessNamesEqual(live.name, "docs__search"))
        #expect(live.taskId == waiting.id)
        let intent = try #require(opened.harness.tasks.current(waiting.id))
        #expect(intent.state.checkpoint?["tool"] == "docs__search")
        #expect(intent.input["call"]?["name"] == "docs__Search")
        release.signal()
        _ = try await parked(opened, "docs__missing")
        try setup.registry.install(docs([search], pending: false))
        try await eventually { results.values.count == 2 }
        _ = try await submission.wait(context: .background)
        #expect(results.values[0].structuredOutput == "found a")
        #expect(results.values[0].structured == nil)
        let missing = results.values[1]
        #expect(missing.structured == nil)
        #expect(missing.diagnostics == [.init(severity: .error,
            message: "Tool docs__missing is not available: docs has no such tool. Its tools: docs__search", code: "tool_unavailable")])
        #expect(hooks.values.map { Array($0.utf16) } == [Array("docs__search".utf16)])
        try await opened.harness.close(context: .background)
    }

    // codemode.test.ts:1194. A registry wake must not extend the first deadline.
    @Test func stillConnecting() async throws {
        let clock = TestClock(now: 1000), results = SessionTestLog<NestedToolExecutionResult>()
        let setup = HarnessChatSetup(clock: clock)
        try setup.registry.install(Extension(name: "blender", namespaces: [
            .init(name: "blender", description: "Blender", pending: true)]))
        let opened = try await open(setup, names: ["blender__render"], results: results)
        let submission = try await generationSubmit(opened, "go")
        let waiting = try await parked(opened, "blender__render")
        let sleeps = SessionTestLog<TaskRecord>()
        let observer = try opened.harness.observeCommits(.init(advance: { change, _ in
            for case .task(let task) in change.changes where task.id == waiting.id && task.state.status == "sleeping" {
                sleeps.append(task)
            }
        }, end: { _ in }))
        clock.advance(by: 30_000)
        try setup.registry.install(Extension(name: "other"))
        try await eventually { sleeps.count > 0 }
        #expect(sleeps.values.last?.memos?["pi.tool.pendingUntil"] == 61000)
        clock.advance(by: 31_000)
        try setup.registry.install(Extension(name: "again"))
        try await eventually { results.count == 1 }
        _ = try await submission.wait(context: .background)
        #expect(results.values[0].diagnostics == [.init(severity: .error,
            message: "Tool blender__render is not available: blender is still connecting after a minute", code: "tool_unavailable")])
        observer.detach()
        try await opened.harness.close(context: .background)
    }

    @Test func registrationBetweenLookupAndPark() async throws {
        let setup = HarnessChatSetup(clock: TestClock(now: 1000))
        let results = SessionTestLog<NestedToolExecutionResult>(), states = SessionTestLog<String>()
        try setup.registry.install(docs())
        let opened = try await open(setup, names: ["docs__Search"], results: results)
        let installed = docs([try harnessTestTool("docs__search", execute: { _, _, _ in
            .init(output: [.text(.init(text: "arrived"))])
        })])
        let epoch = opened.harness.tasks.registryEpoch
        // The Session calls this observer synchronously before memo() returns.
        let observer = try opened.harness.observeCommits(.init(advance: { change, _ in
            for case .task(let task) in change.changes where task.memos?["pi.tool.pendingUntil"] != nil {
                if states.count == 0 {
                    #expect(task.state.status == "running")
                    try setup.registry.install(installed)
                    #expect(opened.harness.tasks.registryEpoch == epoch + 1)
                }
                states.append(task.state.status)
            }
        }, end: { _ in }))
        let submission = try await generationSubmit(opened, "go")
        do {
            try await eventually { results.count == 1 }
            _ = try await submission.wait(context: .background)
            #expect(results.values[0].structuredOutput == "arrived")
            #expect(states.values.prefix(2).elementsEqual(["running", "sleeping"], by: harnessNamesEqual))
            #expect(opened.harness.tasks.registryEpoch == epoch + 1)
        } catch {
            Issue.record("No result after the registry change. States \(states.values)")
        }
        observer.detach()
        try await opened.harness.close(context: .background)
    }

    @Test func namespaceInStartOptions() async throws {
        try await checkHandle { api, context in
            try await api.executeTool("docs__Search", arguments: [:], context: context,
                options: NestedToolStartOptions(wait: false, key: "lookup", progress: false, namespace: "docs"))
        }
    }

    @Test func namespaceInWaitOverload() async throws {
        try await checkHandle { api, context in
            try await api.executeTool("docs__Search", arguments: [:], context: context,
                wait: false, key: "lookup", progress: false, namespace: "docs")
        }
    }

    private func checkHandle(_ start: @escaping @Sendable (ToolExecutionApi, ChordContext) async throws -> NestedToolCall) async throws {
        let setup = HarnessChatSetup(clock: TestClock(now: 1000))
        let handles = SessionTestLog<TaskID>(), results = SessionTestLog<NestedToolExecutionResult>()
        try setup.registry.install(docs())
        try installHarnessTool(harnessTestTool("probe", execute: { _, api, context in
            let handle = try await start(api, context)
            handles.append(handle.taskId)
            results.append(try await handle.result(context: context))
            return .init(output: [])
        }), setup: setup)
        setup.models.setResponses([.message(try toolCalls([("probe", [:], "c")])), .message(chatAssistant("done"))])
        let opened = try await openChat(setup: setup)
        let submission = try await generationSubmit(opened, "go")
        let child = try await parked(opened, "docs__Search")
        try await eventually { handles.count == 1 }
        #expect(handles.values == [child.id])
        #expect(results.count == 0)
        #expect(child.input["namespace"] == "docs")
        #expect(child.input["key"] == "lookup")
        #expect(child.input["progress"] == false)
        try setup.registry.install(docs([try harnessTestTool("docs__search", execute: { _, _, _ in
            .init(output: [.text(.init(text: "found"))])
        })]))
        _ = try await submission.wait(context: .background)
        #expect(results.values.map(\.taskId) == [child.id])
        #expect(results.values.first?.structuredOutput == "found")
        try await opened.harness.close(context: .background)
    }

    @Test func firstDeclarationAndCollation() throws {
        func group(_ name: String, _ pending: Bool = true) -> ToolNamespace {
            .init(name: name, description: name, pending: pending)
        }
        let registrations = try ["a", "A", "ä"].map { name in
            try ToolRegistration(name: name, description: name, parameters: ["type": "object"],
                                 namespace: group(name)) { _, _, _ in .result(.init()) }
        }
        let extensions = [
            Extension(name: "first", namespace: group("a", false),
                      namespaces: [group("a"), group("A", false)], tools: registrations),
            Extension(name: "second", namespace: group("ä", false),
                      namespaces: ["Zoom", "zoom", "abc_", "a_", "a10", "a2", "É", "e", "_", "東京", "Ω", "1"].map { group($0) })
        ]
        let expected = ["_", "1", "a", "A", "ä", "a_", "a10", "a2", "abc_", "e", "É", "zoom", "Zoom", "Ω", "東京"]
        #expect(declaredNamespaces(extensions).map(\.name).elementsEqual(expected, by: harnessNamesEqual))
        #expect(pendingNamespaces(extensions).elementsEqual(expected.filter { !harnessNamesEqual($0, "a") && !harnessNamesEqual($0, "A") }, by: harnessNamesEqual))
        let forms = [Extension(name: "forms", namespace: group("é"), namespaces: [group("e\u{301}", false)])]
        #expect(declaredNamespaces(forms).count == 2)
        #expect(pendingNamespaces(forms).elementsEqual(["é"], by: harnessNamesEqual))
    }
}

extension HarnessPendingNamespaceTests {
    @Test func lookupAndList() async throws {
        let setup = HarnessChatSetup(), results = SessionTestLog<NestedToolExecutionResult>()
        let names = ["docs__one", "docs__ONE", "docs__two_words"] + (3...11).map { "docs__\($0)" }
        let tools = try (names + ["Docs__one", "docsX__twoWords"]).map { name in
            try harnessTestTool(name, execute: { _, _, _ in .init(output: [.text(.init(text: name))]) })
        }
        try setup.registry.install(docs(tools, pending: false))
        let opened = try await open(setup, names: ["docs__ONE", "docs__TwoWords", "docs__One"], results: results)
        _ = try await generationSubmit(opened, "go").wait(context: .background)
        try #require(results.count == 3)
        #expect(results.values[0].structuredOutput == "docs__ONE")
        #expect(results.values[1].structuredOutput == "docs__two_words")
        let listed = "docs__one, docs__ONE, docs__two_words, docs__3, docs__4, docs__5, docs__6, docs__7, docs__8, docs__9, ..."
        #expect(results.values[2].diagnostics == [.init(severity: .error,
            message: "Tool docs__One is not available: docs has no such tool. Its tools: " + listed, code: "tool_unavailable")])
        try await opened.harness.close(context: .background)
    }

    @Test func exactLookupWithoutNamespace() async throws {
        let setup = HarnessChatSetup(), results = SessionTestLog<NestedToolExecutionResult>()
        try setup.registry.install(docs([try harnessTestTool("docs__search", execute: { _, _, _ in
            .init(output: [.text(.init(text: "yes"))])
        })]))
        try installHarnessTool(harnessTestTool("probe", execute: { _, api, context in
            for name in ["docs__Search", "docs__search"] {
                results.append(try await api.executeTool(name, arguments: [:], context: context))
            }
            return .init(output: [])
        }), setup: setup)
        let (opened, entries) = try await runHarnessTools(setup, calls: [("docs__Search", [:], "m"), ("probe", [:], "p")])
        let model = try #require(try harnessToolResults(entries).first { harnessNamesEqual($0.toolCallId, "m") })
        #expect(harnessNamesEqual(harnessToolText(model), "<harness>\n[error] Tool docs__Search is not available\n</harness>"))
        try #require(results.count == 2)
        #expect(results.values[0].diagnostics == [.init(severity: .error,
            message: "Tool docs__Search is not available", code: "tool_unavailable")])
        #expect(results.values[1].structuredOutput == "yes")
        try await opened.harness.close(context: .background)
    }

    @Test func noToolsAndRejectedSchema() async throws {
        let setup = HarnessChatSetup(), results = SessionTestLog<NestedToolExecutionResult>()
        let tool = try ToolRegistration(name: "docs__deny", description: "deny", parameters: ["type": "object"],
            structuredOutputSchema: ["type": "string"]) { _, _, _ in .result(.init(structuredOutput: "bad")) }
        try setup.registry.install(docs([tool], pending: false))
        try setup.registry.install(Extension(name: "hook", hooks: [hook(ToolHooks(beforeTool: { call, _, _ in
            call.parent == nil ? nil : .init(block: "blocked")
        }))]))
        let opened = try await open(setup, names: ["blender__empty", "docs__Deny"], results: results)
        _ = try await generationSubmit(opened, "go").wait(context: .background)
        try #require(results.count == 2)
        #expect(results.values.first?.diagnostics == [.init(severity: .error,
            message: "Tool blender__empty is not available: blender has no tools", code: "tool_unavailable")])
        #expect(results.values.last?.diagnostics.first?.code == "blocked")
        for result in results.values { #expect(try JSONValue(encoding: result)["structured"] == nil) }
        try await opened.harness.close(context: .background)
    }
}

private func migrationOracle() throws -> [JSONValue] {
    let url = try #require(Bundle.module.url(forResource: "tool-migrations-v1100", withExtension: "json", subdirectory: "Fixtures"))
    let oracle = try JSONValue(jsonData: Data(contentsOf: url))
    #expect(oracle["tag"] == "v1.10.0")
    return try #require(oracle["migrations"]?.arrayValue)
}

func currentToolMigration(_ item: JSONValue) throws -> JSONValue {
    try #require(try migrationOracle().first {
        $0["fromVersion"] == item["fromVersion"] && $0["input"] == item["input"] && $0["checkpoint"] == item["checkpoint"]
    })
}

extension HarnessPendingNamespaceTests {
    @Test func taggedMigrationInputs() throws {
        let migrate = try #require(toolTask.eraseToAnyTaskDefinition().migrate)
        let inputs = try migrationOracle()
        #expect(Set(inputs.compactMap { $0["fromVersion"]?.intValue }) == [1, 2, 3, 4])
        for item in inputs {
            #expect(item["toVersion"]?.numberValue == toolTask.version)
            let actual = try migrate(#require(item["input"]), #require(item["checkpoint"]), #require(item["fromVersion"]?.numberValue))
            #expect(actual.input == item["result"]?["input"])
            #expect(actual.checkpoint == item["result"]?["checkpoint"])
        }
    }

    // harness-nested-tools.test.ts:1334. Reserve an old tagged call through SQLite.
    @Test func reserveVersionTwo() async throws {
        let dir = try sqliteTestDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("old.sqlite").path
        let setup = HarnessChatSetup(), runs = SessionTestLog<JSONValue>()
        try installHarnessTool(harnessTestTool(execute: { args, _, _ in
            runs.append(args)
            return .init(output: [.text(.init(text: "echo old"))])
        }), setup: setup)
        let seed = try await openChat(storage: SqliteStorage.open(path: path), setup: setup)
        let id = try await seed.root.commit({ tx in
            let entry = try await tx.appendEntry(seed.root.id, value: EntryDraft(kind: assistantEntry.kind,
                model: EntryRecord.encodeMessages([.assistant(try toolCalls([("echo", ["text": "old"], "c1")]))])))
            return try await tx.createTask(toolTask, input: .model(assistant: entry.id, callId: "c1"),
                                           options: .init(ownership: .conversation()))
        }, context: .background)
        try await seed.harness.close(context: .background)
        let store = try await SqliteStorage.open(path: path)
        let raw = try #require(try await store.task(id, context: .background))
        let old = TaskRecord(id: id, conversationId: raw.conversationId, kind: raw.kind, version: 2,
                             input: raw.input, state: raw.state)
        _ = try await store.commitOne([.task(value: old)], context: .background)
        try await store.close(context: .background)
        let opened = try await openChat(storage: SqliteStorage.open(path: path), setup: setup)
        #expect(try await opened.harness.getTask(id: id, context: .background)?.version == 2)
        try opened.harness.resume()
        let settled = try await opened.harness.waitForTask(id: id, context: .background)
        #expect(settled.record.version == 5)
        #expect(settled.record.input == raw.input)
        guard case .completed(let result, _) = settled.outcome else {
            Issue.record("Expected a completed model call")
            try await opened.harness.close(context: .background)
            return
        }
        #expect(result["kind"] == "model")
        #expect(runs.values == [["text": "old"]])
        let message = try #require(try harnessToolResults(await allEntries(opened.root)).first)
        #expect(harnessNamesEqual(message.toolCallId, "c1"))
        #expect(harnessNamesEqual(harnessToolText(message), "echo old"))
        try await opened.harness.close(context: .background)
    }
}

private final class NamespaceSpan: TelemetrySpan {
    let names = SessionTestLog<String>()
    func startSpan<Result>(_ options: SpanOptions, body: (any TelemetrySpan) throws -> Result) rethrows -> Result {
        try body(self)
    }
    func startSpan<Result: Sendable>(_ options: SpanOptions,
                                    body: @Sendable (any TelemetrySpan) async throws -> Result) async rethrows -> Result {
        try await body(self)
    }
    func addLink(_ link: SpanLink) {}
    func addEvent(_ name: String, attributes: SpanAttributes?) {}
    func setAttributes(_ attributes: SpanAttributes) {
        if case .string(let name) = attributes["tool.name"] { names.append(name) }
    }
    func setStatus(_ status: SpanStatus) {}
}

extension HarnessPendingNamespaceTests {
    @Test(arguments: [false, true])
    func storedNameOnRecoveryOrAbort(abort: Bool) async throws {
        let dir = try sqliteTestDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("restart.sqlite").path
        let setup = HarnessChatSetup(clock: TestClock(now: 1000))
        let reached = SessionTestLog<String>(), seen = SessionTestLog<String>(), results = SessionTestLog<NestedToolExecutionResult>()
        let context = ChordContext.background
        let parent = try ToolRegistration(name: "parent", description: "parent", parameters: ["type": "object"],
            replay: .safe) { _, api, context in
                let result = try await api.executeTool("docs__Search", arguments: [:], context: context,
                                                       options: .init(key: "q", namespace: "docs"))
                results.append(result)
                return .result(.init(output: []))
            }
        let search = try ToolRegistration(name: "docs__search", description: "search", parameters: ["type": "object"],
            replay: .safe, structuredOutputSchema: ["type": "string"], cancel: { _, api, _ in
                #expect(api.checkpoint == "cancel")
                reached.append("cancel")
            }) { _, _, context in
                reached.append("run")
                if abort { return .park(.sleep(until: 90000, checkpoint: "cancel")) }
                if reached.count == 1 { try await harnessToolAwaitAbort(context) }
                return .result(.init(structuredOutput: "ok"))
            }
        try setup.registry.install(docs([search]))
        try setup.registry.install(Extension(name: "parent", tools: [parent], hooks: [hook(ToolHooks(afterTool: { call, _, _, _ in
            if call.parent != nil { seen.append(call.name) }
            return nil
        }))]))
        setup.models.setResponses([.message(try toolCalls([("parent", [:], "c")])), .message(chatAssistant("done"))])
        let first = try await openChat(storage: SqliteStorage.open(path: path), setup: setup)
        _ = try await generationSubmit(first)
        try await eventually {
            reached.count == 1 && first.harness.tasks.records().contains {
                $0.state.checkpoint?["phase"] == (abort ? "parked" : "execute") && $0.state.checkpoint?["tool"] == "docs__search"
            }
        }
        let id = try #require(first.harness.tasks.records().first { $0.input["kind"] == "nested" }?.id)
        try await first.harness.close(context: context)
        // A new exact match for the original spelling must not take over the committed intent.
        try setup.registry.install(docs([search, try harnessTestTool("docs__Search")]))
        let span = NamespaceSpan()
        let second = try await openChat(storage: SqliteStorage.open(path: path), setup: setup, context: context.withTelemetry(span))
        try second.harness.resume()
        if abort { _ = try await second.harness.abortTask(id: id, context: context) }
        try await eventually { results.count == 1 }
        #expect(seen.values.elementsEqual(["docs__search"], by: harnessNamesEqual))
        #expect(span.names.values.contains { harnessNamesEqual($0, "docs__search") })
        #expect(reached.values.elementsEqual(["run", abort ? "cancel" : "run"], by: harnessNamesEqual))
        #expect(results.values[0].structured == (abort ? nil : true))
        if abort {
            #expect(results.values[0].diagnostics == [.init(severity: .error, message: "Tool docs__search was aborted", code: "aborted")])
        } else { #expect(results.values[0].structuredOutput == "ok") }
        try await second.harness.close(context: context)
    }
}
