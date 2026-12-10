import Foundation
import Synchronization
import Testing
import PiSwiftAI
import PiSwiftChord
import PiSwiftDurable
import PiSwiftDurableJSC
import PiSwiftDurableTesting

// These tests use the real JavaScript engine. The wrapper observes delivery and
// changes one input for the tests that must detect a different replay path.
private actor DIObservedRun: CodemodeRun {
    let base: any CodemodeRun
    let observe: @Sendable (Int, Int) async throws -> Void
    init(_ base: any CodemodeRun, observe: @escaping @Sendable (Int, Int) async throws -> Void) {
        self.base = base; self.observe = observe
    }
    var result: CodemodeResult { get async { await base.result } }
    var finished: Bool { get async { await base.finished } }
    func deliver(seq: Int, now: Double, id: Int, outcome: CodemodeOutcome) async throws {
        try await observe(seq, id)
        try await base.deliver(seq: seq, now: now, id: id, outcome: outcome)
    }
    func abort(message: String) async { await base.abort(message: message) }
}

private actor DIObservedSandbox: CodemodeSandbox {
    enum Change: Sendable, Equatable { case none, source, seed, fingerprint, interruptedAfterRecording(String) }
    struct Start: Sendable {
        let source: String
        let name: String
        let options: CodemodeRunOptions
    }
    let base: JSCCodemodeSandbox
    #if os(macOS)
    let alternate: JSCCodemodeSandbox
    #endif
    let change: Change
    let fixed: (Double, UInt32)?
    let observe: @Sendable (Int, Int) async throws -> Void
    private(set) var starts: [Start] = []
    let observeCall: @Sendable (CodemodeHostCall) -> Void
    let interrupted = HarnessChatSignal()
    init(forceWatchdog: Bool, change: Change = .none, fixed: (Double, UInt32)? = nil,
         observeCall: @escaping @Sendable (CodemodeHostCall) -> Void = { _ in },
         observe: @escaping @Sendable (Int, Int) async throws -> Void = { _, _ in }) {
        base = JSCCodemodeSandbox(forceWatchdog: forceWatchdog)
        #if os(macOS)
        alternate = JSCCodemodeSandbox(forceWatchdog: !forceWatchdog)
        #endif
        self.change = change; self.fixed = fixed; self.observe = observe
        self.observeCall = observeCall
    }
    func start(source: String, name: String, options: CodemodeRunOptions) async throws -> any CodemodeRun {
        starts.append(Start(source: source, name: name, options: options))
        let second = starts.count > 1
        let holder = Mutex<DIObservedRun?>(nil)
        var altered = options
        if let fixed { altered.startedAt = fixed.0; altered.seed = fixed.1 }
        if second, change == .seed { altered.seed = options.seed &+ 1 }
        let observe = self.observe
        let change = self.change
        altered.onStarted = { [interrupted] fingerprint, run in
            let wrapped = DIObservedRun(run, observe: observe)
            holder.withLock { $0 = wrapped }
            if case .interruptedAfterRecording(let savedFingerprint) = change {
                await options.onStarted(savedFingerprint, wrapped)
                await run.abort(message: "Sandbox closed")
                interrupted.signal()
                return
            }
            #if os(macOS)
            await options.onStarted(fingerprint, wrapped)
            #else
            // iOS always uses the watchdog. Change the reported fingerprint there.
            await options.onStarted(second && change == .fingerprint ? fingerprint + "-changed" : fingerprint, wrapped)
            #endif
        }
        altered.onCall = { [observeCall] call, _ in
            observeCall(call)
            if let run = holder.withLock({ $0 }) { await options.onCall(call, run) }
        }
        altered.onIdle = { seq, issued, _ in
            if let run = holder.withLock({ $0 }) { await options.onIdle(seq, issued, run) }
        }
        let changedSource = second && change == .source
            ? source.replacingOccurrences(of: "text: \"a\"", with: "text: \"changed\"") : source
        #if os(macOS)
        // Resume with the other real backend to test its runtime fingerprint.
        let engine = second && change == .fingerprint ? alternate : base
        #else
        let engine = base
        #endif
        _ = try await engine.start(source: changedSource, name: name, options: altered)
        return try #require(holder.withLock { $0 })
    }
    func close() async {
        await base.close()
        #if os(macOS)
        await alternate.close()
        #endif
    }
}

private final class DIChatState: Sendable {
    let runs = Mutex<[String]>([])
    let blocked = Mutex(true)
}

private final class DIChat: Sendable {
    let setup: HarnessChatSetup
    let sandbox: DIObservedSandbox
    let state = DIChatState()
    let held = HarnessChatSignal()
    init(forceWatchdog: Bool, change: DIObservedSandbox.Change = .none,
         fixed: (Double, UInt32)? = nil,
         setup: HarnessChatSetup = HarnessChatSetup(),
         observe: @escaping @Sendable (Int, Int) async throws -> Void = { _, _ in }) throws {
        self.setup = setup
        sandbox = DIObservedSandbox(forceWatchdog: forceWatchdog, change: change, fixed: fixed, observe: observe)
        try setup.registry.install(createCodemodeExtension(options: .init(sandbox: sandbox, models: false)))
        try add(ToolRegistration(name: "echo", description: "echo", parameters: ["type": "object"], replay: .safe) { [state] args, _, _ in
            let text = args["text"]?.stringValue ?? ""
            state.runs.withLock { $0.append(text) }
            return .init(output: [.text(.init(text: "echo " + text))])
        })
        try add(ToolRegistration(name: "hold", description: "hold", parameters: ["type": "object"], replay: .safe) { [state, held] _, _, context in
            state.runs.withLock { $0.append("hold") }
            held.signal()
            if state.blocked.withLock({ $0 }) { try await diAwaitAbort(context) }
            return .init(output: [.text(.init(text: "held"))])
        })
    }
    func add(_ tool: ToolRegistration) throws {
        try setup.registry.install(Extension(name: "di-tool-" + tool.name,
            namespace: tool.name == "mcp__github__list_issues" ? .init(name: "github", description: "GitHub tools") : nil,
            tools: [tool]))
    }
    func responses(_ source: String) {
        var call = chatAssistant("", reason: .toolUse)
        call.content = [.toolCall(ToolCall(id: "di-code", name: "codemode", arguments: ["code": AnyCodable(source)]))]
        setup.models.setResponses([.message(call), .message(chatAssistant("done"))])
    }
}

private func diAwaitAbort(_ context: ChordContext) async throws {
    let signal = try #require(context.abortSignal), gate = HarnessChatSignal()
    let registration = signal.addAbortListener { _ in gate.signal() }
    defer { signal.removeAbortListener(registration) }
    if signal.aborted { gate.signal() }
    await gate.wait()
    try signal.throwIfAborted()
}
private func diTask(_ opened: OpenChatResult) async throws -> TaskID {
    let tasks = try await opened.harness.commit({ tx in
        try await tx.scanTasks(.init(kind: "pi.tool"), limit: 100).items
    }, context: .background)
    return try #require(tasks.first { $0.input["kind"] == "model" }).id
}
private func diNested(_ opened: OpenChatResult) async throws -> [TaskRecord] {
    try await opened.harness.commit({ tx in
        try await tx.scanTasks(.init(kind: "pi.tool"), limit: 100).items.filter { $0.input["kind"] == "nested" }
    }, context: .background)
}
private func diMessage(_ opened: OpenChatResult) async throws -> JSONValue {
    try #require(await allEntries(opened.root).last { $0.kind == "pi.tool-result" }?.model?.first)
}
private func diText(_ message: JSONValue) -> String {
    message["content"]?.arrayValue?.compactMap { $0["text"]?.stringValue }.joined() ?? ""
}
private func diOutput(_ message: JSONValue) -> String {
    let text = diText(message)
    guard let marker = text.range(of: "\nOutput:\n") else { return text }
    return String(text[marker.upperBound...])
}
private func diWait(_ opened: OpenChatResult, _ id: SubmissionID) async throws {
    let submission = try #require(try await opened.harness.submission(id: id, context: .background))
    let observer = settled { try await submission.wait(context: .background) }
    try await eventually(timeout: .seconds(15)) { observer.isSettled }
    #expect(try #require(observer.result).get().status == "done")
    try await opened.harness.waitForIdle(context: .background)
}
private func diRun(_ chat: DIChat, source: String) async throws -> JSONValue {
    chat.responses(source)
    let opened = try await openChat(setup: chat.setup)
    do {
        let id = try await opened.root.submit(.input(content: .text("go")), context: .background).id
        try await diWait(opened, id)
        let message = try await diMessage(opened)
        try await opened.harness.close(context: .background)
        await chat.sandbox.close()
        return message
    } catch {
        try? await opened.harness.close(context: .background)
        await chat.sandbox.close()
        throw error
    }
}
private struct DIRestartResult: Sendable {
    let message: JSONValue
    let nested: [TaskRecord]
    let starts: [DIObservedSandbox.Start]
}
private func diPendingTool(_ chat: DIChat, _ opened: OpenChatResult) async throws -> TaskID {
    try await eventually(timeout: .seconds(15)) { chat.held.isSignalled }
    let task = try await diTask(opened)
    try await eventually {
        let journal = try await opened.harness.snapshot(CodemodeJournalDoc, taskId: task, context: .background)
        return journal?["entries"]?.arrayValue?.last?["issuedAfter"] != nil || journal?["firstIssued"] != nil && journal?["entries"]?.arrayValue?.isEmpty == true
    }
    return task
}
private func diRestart(_ chat: DIChat, source: String,
    checkpoint: @Sendable (DIChat, OpenChatResult) async throws -> TaskID = diPendingTool,
    beforeClose: @Sendable (OpenChatResult, TaskID) async throws -> Void = { _, _ in },
    mutate: @Sendable (OpenChatResult, TaskID) async throws -> Void = { _, _ in },
    replacement: DIObservedSandbox? = nil
) async throws -> DIRestartResult {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pi-jsc-di-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("session.sqlite").path
    chat.responses(source)
    let first = try await openChat(storage: SqliteStorage.open(path: path), setup: chat.setup)
    let id = try await first.root.submit(.input(content: .text("go")), context: .background).id
    do {
        let task = try await checkpoint(chat, first)
        try await beforeClose(first, task)
        try await first.harness.close(context: .background)
        if let replacement {
            try chat.setup.registry.install(createCodemodeExtension(options: .init(sandbox: replacement, models: false)))
        }
        let second = try await openChat(storage: SqliteStorage.open(path: path), setup: chat.setup)
        do {
            try await mutate(second, task)
            chat.state.blocked.withLock { $0 = false }
            try second.harness.resume()
            try await diWait(second, id)
            let result = try await DIRestartResult(message: diMessage(second), nested: diNested(second), starts: chat.sandbox.starts)
            try await second.harness.close(context: .background)
            await chat.sandbox.close()
            if let replacement { await replacement.close() }
            return result
        } catch {
            try? await second.harness.close(context: .background)
            throw error
        }
    } catch {
        try? await first.harness.close(context: .background)
        await chat.sandbox.close()
        if let replacement { await replacement.close() }
        throw error
    }
}

@Suite("PiSwiftDurableJSC Codemode durable integration", .timeLimit(.minutes(1)))
struct CodemodeDurableIntegrationTests {
    // v1.6.0 codemode.ts:833 awaits a nested tool through its park.
    @Test func scriptWaitsForParkedNestedToolResult() async throws {
        let chat = try DIChat(forceWatchdog: false)
        let done = try defineSignal(name: "test.codemode-park", version: 1, schema: [
            "type": "object", "properties": ["text": ["type": "string"]], "required": ["text"],
        ]) as SignalToken<JSONValue>
        let key = try done.key("done")
        let runs = Mutex(0)
        try chat.add(ToolRegistration(name: "ci", description: "Wait for CI", parameters: ["type": "object"],
            execute: { _, api, context in
                runs.withLock { $0 += 1 }
                if case .value(let value) = try await api.readSignal(done, key: "done", context: context) {
                    return .result(.init(output: [.text(.init(text: value["text"]?.stringValue ?? ""))]))
                }
                return .park(.sleep(signals: [key], checkpoint: "waiting"))
            }))
        chat.responses("return await tools.ci({});")
        let opened = try await openChat(setup: chat.setup)
        let submission = try await opened.root.submit(.input(content: .text("go")), context: .background)
        try await eventually(timeout: .seconds(15)) {
            try await diNested(opened).contains { $0.input["call"]?["name"] == "ci" && $0.state.status == "sleeping" }
        }
        let nested = try #require(try await diNested(opened).first { $0.state.status == "sleeping" })
        #expect(try await opened.harness.signal(taskId: nested.id, token: done, key: "done",
            value: ["text": "passed"], context: .background) == .delivered)
        try await diWait(opened, submission.id)
        let result = try await diMessage(opened)
        #expect(result["isError"] == false)
        #expect(diOutput(result) == "passed")
        #expect(runs.withLock { $0 } == 2)
        try await opened.harness.close(context: .background)
        await chat.sandbox.close()
    }
    // Upstream v1.3.0 codemode.test.ts:193. Check the journal at the delivery boundary.
    @Test(arguments: [false, true]) func journalCommitsBeforeRealJavaScriptReceivesResults(_ watchdog: Bool) async throws {
        let current = Mutex<OpenChatResult?>(nil)
        let delivered = Mutex<[Int]>([])
        let chat = try DIChat(forceWatchdog: watchdog, observe: { seq, id in
            let opened = try #require(current.withLock { $0 })
            let task = try await diTask(opened)
            let journal = try #require(try await opened.harness.snapshot(CodemodeJournalDoc, taskId: task, context: .background))
            #expect(journal["entries"]?[seq - 1]?["id"] == .number(Double(id)))
            delivered.withLock { $0.append(id) }
        })
        chat.responses("const a = await tools.echo({text: 'a'}); const b = await tools.echo({text: 'b'}); return [a, b];")
        let opened = try await openChat(setup: chat.setup)
        current.withLock { $0 = opened }
        let id = try await opened.root.submit(.input(content: .text("go")), context: .background).id
        try await diWait(opened, id)
        let message = try await diMessage(opened)
        #expect(message["isError"] == false)
        #expect(diOutput(message) == "[\"echo a\",\"echo b\"]")
        #expect(delivered.withLock { $0 } == [1, 2])
        #expect(try await diNested(opened).count == 2)
        try await opened.harness.close(context: .background)
        await chat.sandbox.close()
    }

    // :207 and254. Use the same clock and seed for an uninterrupted comparison.
    @Test(arguments: [false, true]) func restartReplaysDeliveredResultsWithTheSameClockAndSeed(_ watchdog: Bool) async throws {
        let source = """
        const before = [Date.now(), Math.random()];
        const a = await tools.echo({text: "a"});
        const held = await tools.hold({});
        const b = await tools.echo({text: "b"});
        return [before, a, held, b, Math.random()];
        """
        let chat = try DIChat(forceWatchdog: watchdog)
        let result = try await diRestart(chat, source: source)
        #expect(result.message["isError"] == false)
        #expect(result.starts.count == 2)
        let first = try #require(result.starts.first)
        let second = try #require(result.starts.last)
        #expect(first.options.startedAt == second.options.startedAt)
        #expect(first.options.seed == second.options.seed)
        #expect(first.source == second.source)
        #expect(first.name == second.name)
        #expect(result.nested.count == 3)
        #expect(Set(result.nested.compactMap { $0.input["key"]?.stringValue }) == ["c1", "c2", "c3"])
        #expect(chat.state.runs.withLock { $0 } == ["a", "hold", "hold", "b"])
        let uninterrupted = try DIChat(forceWatchdog: watchdog, fixed: (first.options.startedAt, first.options.seed))
        uninterrupted.state.blocked.withLock { $0 = false }
        let expected = try await diRun(uninterrupted, source: source)
        #expect(diOutput(result.message) == diOutput(expected))
    }

    // :269-390. Change VM input, while the saved nested calls stay unchanged.
    @Test(arguments: [false, true]) func changedSourceAndSeedRefuseReplay(_ watchdog: Bool) async throws {
        for change in [DIObservedSandbox.Change.source, .seed] {
            let chat = try DIChat(forceWatchdog: watchdog, change: change)
            let result = try await diRestart(chat, source: """
            const a = await tools.echo({text: "a"});
            await tools.echo({text: String(Math.random())});
            await tools.hold({});
            await tools.echo({text: "late"});
            return a;
            """)
            #expect(result.message["isError"] == true)
            #expect(diText(result.message).contains("different path"))
            #expect(!chat.state.runs.withLock { $0.contains("changed") || $0.contains("late") })
            #expect(result.nested.count == 3)
        }
    }

    @Test func oldPreludeFingerprintRefusesResumeBeforeToolDispatch() async throws {
        // v1.9.0 prelude-source.ts:167–178, 201–206, 242–325 changes the source hash.
        let old = "JavaScriptCore, prelude f8e88f55, bindings 1c93b263, scheduler 1, seed mulberry32-v1, interrupt watchdog"
        let new = "JavaScriptCore, prelude 42633ea0, bindings 1c93b263, scheduler 1, seed mulberry32-v1, interrupt watchdog"
        let chat = try DIChat(forceWatchdog: true, change: .interruptedAfterRecording(old))
        let replacement = DIObservedSandbox(forceWatchdog: true, observeCall: { call in
            Issue.record("The resumed sandbox dispatched \(call.name).")
        })
        let result = try await diRestart(chat, source: "await tools.echo({text: 'called'});",
            checkpoint: { chat, opened in
                try await eventually { chat.sandbox.interrupted.isSignalled }
                return try await diTask(opened)
            }, mutate: { opened, task in
                let saved = try await opened.harness.snapshot(CodemodeRunDoc, taskId: task, context: .background)
                #expect(saved?["start"]?["fingerprint"] == .string(old))
                #expect(saved?["result"] == nil)
                #expect(try await diNested(opened).isEmpty)
                #expect(chat.state.runs.withLock { $0.isEmpty })
            }, replacement: replacement)
        #expect(await replacement.starts.count == 1)
        #expect(result.message["isError"] == true)
        #expect(diText(result.message) == "The script cannot resume: the sandbox changed since it started (\(old) -> \(new)).")
        #expect(result.nested.isEmpty)
        #expect(chat.state.runs.withLock { $0.isEmpty })
    }

    // v1.8.0 codemode.test.ts:845–860. Check the saved deadline before the next call.
    @Test(arguments: [false, true]) func changedFingerprintAndExpiredDeadlineRefuseResume(_ watchdog: Bool) async throws {
        for expired in [false, true] {
            let clock = TestClock(now: 1_700_123_000_000)
            let chat = try DIChat(forceWatchdog: watchdog, change: expired ? .none : .fingerprint,
                setup: HarnessChatSetup(clock: clock))
            let result = try await diRestart(chat, source: """
                // @options: {"timeout_ms":60000}
                await tools.hold({}); await tools.echo({text: 'late'});
                """, mutate: { _, _ in
                if expired { clock.advance(by: 120_000) }
            })
            #expect(result.message["isError"] == true)
            #expect(diText(result.message).contains(expired
                ? "Script timed out: its deadline passed while it was interrupted."
                : "The script cannot resume: the sandbox changed since it started ("))
            #expect(result.starts.count == (expired ? 1 : 2))
            #expect(result.nested.count == 1)
            #expect(!chat.state.runs.withLock { $0.contains("late") })
        }
    }

    // :467. Close the VM before the Harness. A new VM must replay the call.
    @Test(arguments: [false, true]) func sandboxCloseLeavesNoStoredOutcomeAndCanResume(_ watchdog: Bool) async throws {
        let chat = try DIChat(forceWatchdog: watchdog)
        let replacement = DIObservedSandbox(forceWatchdog: watchdog)
        let result = try await diRestart(chat, source: """
        const a = await tools.echo({text: "a"});
        await tools.hold({});
        return a;
        """, beforeClose: { opened, task in
            await chat.sandbox.close()
            let snapshot = try await opened.harness.snapshot(CodemodeRunDoc, taskId: task, context: .background)
            #expect(snapshot?["result"] == nil)
        }, replacement: replacement)
        #expect(result.message["isError"] == false)
        #expect(diOutput(result.message) == "echo a")
        #expect(chat.state.runs.withLock { $0.filter { $0 == "a" }.count } == 1)
        #expect(await replacement.starts.count == 1)
    }

    // v1.9.0 codemode.ts:898–919. Each new discovery call resolves the current agent.
    @Test(arguments: [false, true]) func replayKeepsTheApiAnswerAndUndefinedAfterTheAgentChanges(_ watchdog: Bool) async throws {
        let chat = try DIChat(forceWatchdog: watchdog)
        let oldAnswer = "// echo\ntools.echo(args: object): Promise<string>;"
        let result = try await diRestart(chat, source: """
            const recorded = await api("echo");
            const missing = await describeTool("later");
            await tools.hold({});
            return [recorded, missing === undefined, await api("echo"),
                    (await describeTool("later")).includes("later(args:"),
                    ALL_TOOLS.some(t => t.name === "later")];
            """, beforeClose: { opened, task in
                let run = try await opened.harness.snapshot(CodemodeRunDoc, taskId: task, context: .background)
                let start = try #require(run?["start"])
                #expect(try !start.jsonText().contains("\"namespaces\":"))
                let journal = try await opened.harness.snapshot(CodemodeJournalDoc, taskId: task, context: .background)
                let globals = try #require(journal?["entries"]?.arrayValue).compactMap { $0["global"] }
                #expect(globals == [
                    ["name": "api", "args": ["echo"], "outcome": ["ok": true, "value": .string(oldAnswer)]],
                    ["name": "describeTool", "args": ["later"], "outcome": ["ok": true]],
                ])
            }, mutate: { _, _ in
                for (name, description) in [("echo", "Updated echo"), ("later", "Added after the start")] {
                    try chat.add(ToolRegistration(name: name, description: description, parameters: ["type": "object"]) {
                        _, _, _ -> ToolExecutionOutcome in .result(.init(output: []))
                    })
                }
            })
        #expect(result.starts.count == 2)
        #expect(result.message["isError"] == false)
        let output = try JSONValue(jsonText: diOutput(result.message))
        #expect(output == [.string(oldAnswer), true, "// Updated echo\ntools.echo(args: object): Promise<string>;", true, false])
    }

    // v1.9.0 codemode.test.ts:1156–1209. Exercise every discovery global and ALL_TOOLS in JavaScript.
    @Test(arguments: [false, true]) func storeOutputAndDiscoveryUseRealJavaScriptBindings(_ watchdog: Bool) async throws {
        let chat = try DIChat(forceWatchdog: watchdog)
        chat.responses("""
            if (await describeTool("mcp__github__list_issues") !== undefined) throw Error("Tool already registered");
            store('answer', 42); text('one'); console.log('log', 1); return load('answer');
            """)
        let opened = try await openChat(setup: chat.setup)
        try await diWait(opened, opened.root.submit(.input(content: .text("save")), context: .background).id)
        let first = try await diMessage(opened)
        #expect(first["isError"] == false)
        #expect(diText(first).contains("==> text 1/2 <==\none"))
        #expect(diText(first).contains("<console_output>\nlog 1\n</console_output>"))
        #expect(diText(first).contains("==> text 2/2 <==\n42"))
        #expect(try await opened.harness.snapshot(CodemodeStoreDoc, conversationId: opened.root.id, context: .background)?["values"]?["answer"] == 42)
        try chat.add(ToolRegistration(name: "mcp__github__list_issues", description: "List issues", parameters: ["type": "object"], deferred: true) { _, _, _ in
            .init(output: [.text(.init(text: "issues"))])
        })
        chat.responses("""
        const found = await searchTools("issues");
        const described = await describeTool("echo");
        const namespace = await describeNamespace("github");
        return [load("answer"), found.map(x => x.name), described.includes("echo(args:"),
            namespace.tools, ALL_TOOLS.some(x => x.name === "mcp__github__list_issues"),
            await tools.mcp__github__list_issues({}), await api("GitHub", { query: "issues" })];
        """)
        try await diWait(opened, opened.root.submit(.input(content: .text("read")), context: .background).id)
        let second = try await diMessage(opened)
        #expect(second["isError"] == false)
        let signature = "// List issues\ntools.mcp__github__list_issues(args: object): Promise<string>;"
        let expected: JSONValue = [42, ["mcp__github__list_issues"], true, ["mcp__github__list_issues"], true, "issues",
            .string("// github\n\(signature)\n\n// best matches for \"issues\"\n\(signature)")]
        #expect(try JSONValue(jsonText: diOutput(second)) == expected)
        try await opened.harness.close(context: .background)
        await chat.sandbox.close()
    }
}
