import Foundation
import PiSwiftChord
import PiSwiftDurableTesting
import Testing
@testable import PiSwiftDurable

@Suite(.timeLimit(.minutes(1)))
struct CodemodeNamespaceFileTests {
    private enum Stage: String, Decodable { case empty, pending, installed, resolved, missing }

    private struct Plan: Decodable {
        enum Backend: String, Decodable { case sqlite, prefix, jsonl }
        let backend: Backend
        let path: String
        let stage: Stage
        let now: Int64
        let expected: JSONValue

        func open() async throws -> any DurableStorage {
            switch backend {
            case .sqlite, .prefix:
                return try await SqliteStorage.open(path: path, prefix: backend == .prefix ? "pi_" : nil)
            case .jsonl:
                return try await JsonlStorage.open(directory: path, fileSystem: LocalExecutionEnv(cwd: path))
            }
        }
    }

    // Execute the same four host calls as the tagged script. Use the delivered values for its return.
    private func sandbox(_ stage: Stage) -> DeterministicCodemodeSandbox {
        DeterministicCodemodeSandbox(fingerprint: "du1b-logical-v1") { state in
            if stage == .empty {
                if state.seq == 0 { return .init(calls: [.init(name: "docs__search", args: [:])]) }
                #expect(state.deliveries[0].outcome == .success(["id": 7]))
                return .init(result: .init(value: ["id": 7]))
            }
            switch state.seq {
            case 0, 2: return .init(calls: [.init(target: .global, name: "api", args: ["docs"])])
            case 1: return .init(calls: [.init(name: "docs__Search", args: [:])])
            case 3: return .init(calls: [.init(name: "docs__missing", args: [:])])
            default:
                let values = state.deliveries.map(\.outcome)
                guard case .success(let before?) = values[0], case .success(let hit?) = values[1],
                      case .success(let after?) = values[2], case .failure(let message, _) = values[3] else {
                    Issue.record("Unexpected host results \(values)")
                    return .init(result: .init())
                }
                return .init(result: .init(value: [before, hit["id"] ?? .null, after, .string(message)]))
            }
        }
    }

    private func registry(_ stage: Stage, sandbox: DeterministicCodemodeSandbox,
                          final: SessionTestLog<JSONValue>) throws -> Registry {
        let registry = createRegistry()
        var tool = try createCodemodeTool(options: .init(sandbox: sandbox, models: false))
        let execute = tool.executeOutcome
        tool.executeOutcome = { args, api, context in
            let outcome = try await execute(args, api, context)
            let run = try await api.snapshot(CodemodeRunDoc, taskId: api.taskId, context: context)
            let journal = try await api.snapshot(CodemodeJournalDoc, taskId: api.taskId, context: context)
            final.append(["run": .object(run ?? [:]), "journal": .object(journal ?? [:])])
            return outcome
        }
        try registry.install(Extension(name: "codemode", tools: [tool]))
        let search = try ToolRegistration(name: "docs__search", description: "Search.",
            parameters: ["type": "object"], replay: .safe,
            structuredOutputSchema: ["type": "object", "properties": ["id": ["type": "number"]]]) { _, api, _ in
                if stage == .installed { return .park(.sleep(until: 3000, checkpoint: "resume")) }
                if stage == .resolved { #expect(api.checkpoint == "resume") }
                #expect(stage != .missing, "A journaled result must not execute again.")
                return .result(.init(output: [.text(.init(text: "preview"))], structuredOutput: ["id": 7]))
            }
        try registry.install(Extension(name: "docs", namespace: .init(name: "docs", description: "Docs",
            pending: stage != .empty && stage != .missing), tools: stage == .pending ? [] : [search]))
        return registry
    }

    private func seed(_ harness: Harness, _ expected: JSONValue) async throws {
        let root = try await harness.root(options: .init(agent: .init(model: .set(.init(provider: "faux", modelId: "faux-1")))),
                                          context: .background)
        let model = try #require(expected["entries"]?[0]?["model"]?.arrayValue)
        try await root.commit({ tx in
            let entry = try await tx.appendEntry(root.id, value: EntryDraft(kind: assistantEntry.kind, model: model))
            let id = try await tx.createTask(toolTask, input: .model(assistant: entry.id, callId: "script"),
                                             options: .init(ownership: .conversation()))
            let live = try await tx.doc(LiveDoc, conversationId: root.id)
            try live.set("tools", JSONValue(encoding: [ToolSlot(callId: "script", name: "codemode", taskId: id, status: .pending)]))
        }, context: .background)
    }

    @discardableResult
    private func run(_ item: Plan, priorSeed: UInt32? = nil) async throws -> UInt32 {
        let sandbox = sandbox(item.stage), final = SessionTestLog<JSONValue>()
        let registry = try registry(item.stage, sandbox: sandbox, final: final)
        let harness = try await Harness.open(storage: item.open(), options: .init(models: FakeDurableModels(),
            registry: registry, clock: TestClock(now: item.now), onWake: { _ in }), context: .background)
        let records = try #require(item.expected["tasks"]).decode([TaskRecord].self)
        let parent = records[0]
        let terminal = parent.state.status == "terminal"
        do {
            if item.stage == .empty || item.stage == .pending { try await seed(harness, item.expected) }
            try harness.resume()
            let target = terminal ? parent : try #require(records.last)
            try await eventually {
                let record = try await harness.getTask(id: target.id, context: .background)
                return record?.state.status == target.state.status &&
                    record?.state.checkpoint?["phase"] == target.state.checkpoint?["phase"]
            }
            if terminal { try await harness.waitForIdle(context: .background) }
            try await harness.close(context: .background)
        } catch {
            try? await harness.close(context: .background)
            throw error
        }
        await sandbox.close()
        let start = try #require(await sandbox.starts.first)
        #expect(start.options.pendingNamespaces == (item.stage == .empty ? [] : ["docs"]))
        let store = try await item.open()
        do {
            let tasks = try await store.scanTasks(.init(order: .ascending), limit: 10, cursor: nil, context: .background)
            #expect(try JSONValue(encoding: tasks.items) == item.expected["tasks"])
            let entries = try await store.scanEntries(.init(conversationId: parent.conversationId, order: .ascending),
                                                       limit: 10, cursor: nil, context: .background)
            #expect(try JSONValue(encoding: entries.items) == item.expected["entries"])
            func value(_ kind: String, scope: DocumentScope, key: String? = nil) async throws -> JSONValue {
                let address = DocumentAddress(kind: kind, scope: scope, key: key)
                let doc = try #require(try await store.findDocument(address, at: .current, context: .background))
                return .object(try #require(try await store.document(doc.id, at: .current, context: .background)).value)
            }
            let scope = DocumentScope.task(taskId: parent.id)
            let live = try await value("pi.live", scope: .conversation(conversationId: parent.conversationId))
            #expect(live == item.expected["live"])
            let run: JSONValue, journal: JSONValue
            if terminal {
                run = try #require(final.values.first?["run"])
                journal = try #require(final.values.first?["journal"])
            } else {
                run = try await value("pi.codemode.run", scope: scope)
                journal = try await value("pi.codemode.journal", scope: scope)
                for (key, expected) in try #require(item.expected["nested"]?.objectValue) {
                    #expect(try await value("pi.tool.nested-call", scope: scope, key: key) == expected)
                }
            }
            var expected = try #require(item.expected["run"]?.objectValue)
            var saved = try #require(expected["start"]?.objectValue)
            // The Swift writer chooses its own seed. Reopens must keep the exact saved value.
            if priorSeed != nil || item.stage == .pending || item.stage == .empty {
                saved["seed"] = .number(Double(priorSeed ?? start.options.seed))
                expected["start"] = .object(saved)
            }
            #expect(run == .object(expected))
            #expect(journal == item.expected["journal"])
        } catch {
            try? await store.close(context: .background)
            throw error
        }
        try await store.close(context: .background)
        return start.options.seed
    }

    @Test func sharedFiles() async throws {
        if let path = ProcessInfo.processInfo.environment["PI_DU1B_PLAN"] {
            let plan = try JSONValue(jsonData: Data(contentsOf: URL(fileURLWithPath: path))).decode([Plan].self)
            #expect(plan.count == 15)
            for item in plan { try await run(item) }
            return
        }

        let directory = try sqliteTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try #require(Bundle.module.url(forResource: "codemode-v1100", withExtension: "json", subdirectory: "Fixtures"))
        let cases = try #require(try JSONValue(jsonData: Data(contentsOf: url)).arrayValue)
        var seed: UInt32?
        for (stage, now) in [(Stage.empty, 1000), (.pending, 1000), (.installed, 2000), (.resolved, 3000), (.missing, 4000)] {
            let path = directory.appendingPathComponent(stage == .empty ? "empty" : "restart").path
            let expected = try #require(cases.first { $0["stage"] == .string(stage.rawValue) })
            let item = Plan(backend: .sqlite, path: path, stage: stage, now: Int64(now), expected: expected)
            seed = try await run(item, priorSeed: stage == .pending ? nil : seed)
        }
    }
}
