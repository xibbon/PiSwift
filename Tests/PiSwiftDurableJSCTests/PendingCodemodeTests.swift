import Foundation
import PiSwiftAI
import PiSwiftChord
import PiSwiftDurable
import PiSwiftDurableJSC
import PiSwiftDurableTesting
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1)))
struct PendingCodemodeTests {
    private func docs(_ tools: [ToolRegistration] = [], pending: Bool = true) -> Extension {
        Extension(name: "docs", namespace: .init(name: "docs", description: "Docs", pending: pending), tools: tools)
    }

    private func run(_ code: String, setup: HarnessChatSetup,
                     drive: (OpenChatResult) async throws -> Void) async throws -> JSONValue {
        let sandbox = JSCCodemodeSandbox(forceWatchdog: true)
        try setup.registry.install(createCodemodeExtension(options: .init(sandbox: sandbox, models: false)))
        var call = chatAssistant("", reason: .toolUse)
        call.content = [.toolCall(ToolCall(id: "script", name: "codemode", arguments: ["code": AnyCodable(code)]))]
        setup.models.setResponses([.message(call), .message(chatAssistant("done"))])
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let opened = try await openChat(storage: SqliteStorage.open(path: folder.appendingPathComponent("chat").path), setup: setup)
        do {
            let submission = try await opened.root.submit(.input(content: .text("go")), context: .background)
            try await drive(opened)
            let receipt = settled { try await submission.wait(context: .background) }
            try await eventually { receipt.isSettled }
            let resultReceipt = try #require(receipt.result).get()
            try await opened.harness.waitForIdle(context: .background)
            let message = try await allEntries(opened.root).last { $0.kind == "pi.tool-result" }?.model?.first
            try await opened.harness.close(context: .background)
            await sandbox.close()
            if resultReceipt.reason == "aborted" { return .null }
            #expect(resultReceipt.status == "done")
            let result = try #require(message)
            #expect(result["isError"] == false)
            let text = try #require(result["content"]?.arrayValue).compactMap { $0["text"]?.stringValue }.joined()
            return .string(text.components(separatedBy: "\nOutput:\n").last ?? text)
        } catch {
            try? await opened.harness.close(context: .background)
            await sandbox.close()
            throw error
        }
    }

    private func parked(_ opened: OpenChatResult, _ name: String) async throws -> TaskRecord {
        try await eventually {
            try await opened.harness.inspect(context: .background).tasks.contains {
                if case .sleeping = $0.state { return $0.record.input["call"]?["name"] == .string(name) }
                return false
            }
        }
        return try #require(try await opened.harness.inspect(context: .background).tasks.first {
            $0.record.input["call"]?["name"] == .string(name)
        }).record
    }

    // durable/test/codemode.test.ts:1148
    @Test func installThenClearPending() async throws {
        let setup = HarnessChatSetup(clock: TestClock(now: 1000))
        try setup.registry.install(docs())
        let hooks = Mutex<[String]>([])
        try setup.registry.install(Extension(name: "hooks", hooks: [hook(ToolHooks(beforeTool: { call, _, _ in
            if call.parent != nil { hooks.withLock { $0.append(call.name) } }
            return nil
        }))]))
        let result = try await run("""
            return [await tools.Docs.Search({ text: "a" }), await tools.docs__missing({}).catch((error) => error.message)];
            """, setup: setup) { opened in
            let first = try await parked(opened, "docs__Search")
            #expect(first.input["namespace"] == "docs")
            #expect(first.input["key"] == "c1")
            let search = try ToolRegistration(name: "docs__search", description: "Search.",
                parameters: ["type": "object", "properties": ["text": ["type": "string"]]]) { args, _, _ in
                .result(.init(output: [.text(.init(text: "found " + (args["text"]?.stringValue ?? "")))]))
            }
            try setup.registry.install(docs([search]))
            let second = try await parked(opened, "docs__missing")
            #expect(second.input["key"] == "c2")
            try setup.registry.install(docs([search], pending: false))
        }
        #expect(result == #"["found a","Tool docs__missing is not available: docs has no such tool. Its tools: docs__search"]"#)
        #expect(hooks.withLock { $0.map { Array($0.utf16) } } == [Array("docs__search".utf16)])
    }

    // durable/test/codemode.test.ts:1194
    @Test func stillConnecting() async throws {
        let clock = TestClock(now: 1000)
        let setup = HarnessChatSetup(clock: clock)
        try setup.registry.install(Extension(name: "blender", namespace: .init(name: "blender", description: "Blender", pending: true)))
        let result = try await run("return await tools.blender.render({}).catch((error) => error.message);",
                                   setup: setup) { opened in
            let child = try await parked(opened, "blender__render")
            #expect(child.memos?["pi.tool.pendingUntil"] == 61000)
            clock.advance(by: 61_000)
            try setup.registry.install(Extension(name: "other"))
        }
        #expect(result == "Tool blender__render is not available: blender is still connecting after a minute")
    }

    @Test func cancelWhileWaiting() async throws {
        let setup = HarnessChatSetup(clock: TestClock(now: 1000))
        try setup.registry.install(docs())
        let result = try await run("return await tools.docs.Search({})", setup: setup) { opened in
            let waiting = try await parked(opened, "docs__Search")
            try await opened.root.abort(context: .background)
            try await eventually {
                let child = try await opened.harness.getTask(id: waiting.id, context: .background)
                if case .terminal(let outcome, _) = child?.state { return outcome.status == "aborted" }
                return false
            }
        }
        #expect(result == .null)
    }

    @Test func liveDiscoveryAndLateSchema() async throws {
        let setup = HarnessChatSetup(clock: TestClock(now: 1000))
        let note = "connecting: its tools are not listed yet; a call to one by name waits for it"
        let section = try #require(try codemodeSection(tools: [], extensions: [docs()], inlineBudget: 0, offered: []))
        #expect(section.contains("- docs (\(note)): Docs"))
        try setup.registry.install(docs())
        let result = try await run("""
            const before = await api("docs");
            const value = await tools.Docs.Lookup({});
            const after = await api("docs");
            return [before, value.id, after.includes("tools.docs__lookup"), after.includes("connecting:")];
            """, setup: setup) { opened in
            _ = try await parked(opened, "docs__Lookup")
            let tool = try ToolRegistration(name: "docs__lookup", description: "Lookup.", parameters: ["type": "object"],
                structuredOutputSchema: ["type": "object", "properties": ["id": ["type": "number"]]]) { _, _, _ in
                    .result(.init(output: [.text(.init(text: "preview"))], structuredOutput: ["id": 7]))
                }
            try setup.registry.install(docs([tool]))
        }
        // scheduler.ts:2790 resolves the parent agent once in this execution phase.
        #expect(result == .string("[\"// docs (\(note))\",7,false,true]"))
    }
}

extension PendingCodemodeTests {
    @Test func previousPreludeOnVersionThree() async throws {
        let old = "JavaScriptCore, prelude 42633ea0, bindings 1c93b263, scheduler 1, seed mulberry32-v1, interrupt watchdog"
        let current = "JavaScriptCore, prelude 20fc96c8, bindings 1c93b263, scheduler 1, seed mulberry32-v1, interrupt watchdog"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("resume").path
        let setup = HarnessChatSetup(clock: TestClock(now: 1000))
        let sandbox = JSCCodemodeSandbox(forceWatchdog: true)
        try setup.registry.install(createCodemodeExtension(options: .init(sandbox: sandbox, models: false)))
        try setup.registry.install(docs())
        var call = chatAssistant("", reason: .toolUse)
        call.content = [.toolCall(ToolCall(id: "script", name: "codemode",
            arguments: ["code": AnyCodable("return await tools.docs.Search({})")]))]
        setup.models.setResponses([.message(call), .message(chatAssistant("done"))])
        let first = try await openChat(storage: SqliteStorage.open(path: path), setup: setup)
        let submission = try await first.root.submit(.input(content: .text("go")), context: .background).id
        let child = try await parked(first, "docs__Search")
        let parent = try #require(child.owner)
        try await first.harness.close(context: .background)

        let second = try await openChat(storage: SqliteStorage.open(path: path), setup: setup)
        try await second.harness.commit({ tx in
            let doc = try await tx.doc(CodemodeRunDoc, taskId: parent)
            let start = try #require(try doc.child("start"))
            #expect(try start.get("version") == 3)
            #expect(try start.get("fingerprint") == .string(current))
            try start.set("fingerprint", .string(old))
        }, context: .background)
        try second.harness.resume()
        let handle = try #require(try await second.harness.submission(id: submission, context: .background))
        let receipt = settled { try await handle.wait(context: .background) }
        try await eventually { receipt.isSettled }
        #expect(try #require(receipt.result).get().status == "done")
        let message = try #require(try await allEntries(second.root).last { $0.kind == "pi.tool-result" }?.model?.first)
        #expect(message["isError"] == true)
        #expect(message["content"]?[0]?["text"] ==
            .string("The script cannot resume: the sandbox changed since it started (\(old) -> \(current))."))
        try await second.harness.close(context: .background)
        await sandbox.close()
    }
}

extension PendingCodemodeTests {
    @Test func declaredToolKeepsItsExactRoute() async throws {
        let setup = HarnessChatSetup(clock: TestClock(now: 1000))
        let known = try ToolRegistration(name: "docs__known", description: "Known.", parameters: ["type": "object"]) { _, _, _ in
            .result(.init(output: [.text(.init(text: "known"))]))
        }
        try setup.registry.install(docs([known]))
        let result = try await run("const hit = await tools.docs.known({}); await tools.docs.next({}); return hit;",
                                   setup: setup) { opened in
            _ = try await parked(opened, "docs__next")
            let records = try await opened.harness.commit({ tx in
                try await tx.scanTasks(.init(kind: "pi.tool"), limit: 10).items
            }, context: .background)
            let first = try #require(records.first { $0.input["key"] == "c1" })
            #expect(first.input["call"]?["name"] == "docs__known")
            #expect(first.input["namespace"] == nil)
            let next = try ToolRegistration(name: "docs__next", description: "Next.", parameters: ["type": "object"]) { _, _, _ in
                .result(.init(output: []))
            }
            try setup.registry.install(docs([known, next], pending: false))
        }
        #expect(result == "known")
    }
}
