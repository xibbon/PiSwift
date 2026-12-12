import Foundation
import PiSwiftChord
import PiSwiftDurableTesting
import Testing
@testable import PiSwiftDurable

@Suite(.serialized, .timeLimit(.minutes(2)))
struct PendingNamespaceFileTests {
    private enum Stage: String, Codable { case pending, installed, finished, missing, expired, legacy, migrated }
    private struct Plan: Decodable {
        enum Backend: String, Decodable { case sqlite, prefix, jsonl }
        let backend: Backend
        let path: String
        let stage: Stage
        let action: Stage
        let now: Int64
        let expected: JSONValue
    }

    @Test func decodeTagRecords() throws {
        let url = try #require(Bundle.module.url(forResource: "nested-tools-v1100", withExtension: "json", subdirectory: "Fixtures"))
        let cases = try #require(try JSONValue(jsonData: Data(contentsOf: url)).arrayValue)
        #expect(cases.count == 7)
        for item in cases {
            for raw in try #require(item["tasks"]?.arrayValue) {
                let record = try raw.decode(TaskRecord.self)
                #expect(try JSONValue(encoding: record) == raw)
                #expect(try JSONValue(encoding: record.input.decode(ToolTaskInput.self)) == record.input)
                if let checkpoint = record.state.checkpoint {
                    #expect(try JSONValue(encoding: checkpoint.decode(ToolTaskCheckpoint.self)) == checkpoint)
                }
            }
            let nested = try #require(item["nested"])
            #expect(try JSONValue(encoding: nested.decode(NestedCallState.self)) == nested)
            let live = try #require(item["live"])
            #expect(try JSONValue(encoding: live.decode(LiveState.self)) == live)
        }
    }

    private func registry(_ action: Stage) throws -> Registry {
        let registry = createRegistry()
        let legacy = action == .legacy
        let parent = try ToolRegistration(name: "parent", description: "parent", parameters: ["type": "object"],
            replay: .safe) { _, api, context in
                if api.wake != nil { return .park(.sleep(until: 100000)) }
                let child = try await api.executeTool(legacy ? "docs__search" : "docs__Search", arguments: [:],
                    context: context, options: .init(wait: false, key: "q", namespace: legacy ? nil : "docs"))
                return .park(.wait(on: [child.taskId], policy: .allSettled))
            }
        let tool = try ToolRegistration(name: "docs__search", description: "search", parameters: ["type": "object"],
            replay: .safe, structuredOutputSchema: ["type": "string"]) { _, api, _ in
                if api.wake == nil { return .park(.sleep(until: 3000, checkpoint: "resume")) }
                #expect(api.checkpoint == "resume")
                return .result(.init(structuredOutput: "found"))
            }
        let installed = [.legacy, .installed, .finished].contains(action)
        try registry.install(Extension(name: "tools",
            namespaces: [.init(name: "docs", description: "Docs", pending: action != .missing)],
            tools: installed ? [parent, tool] : [parent]))
        return registry
    }

    private func seed(_ harness: Harness, _ expected: JSONValue) async throws {
        let root = try await harness.root(options: .init(agent: .init(model: .set(.init(provider: "faux", modelId: "faux-1")))),
                                          context: .background)
        let model = try #require(expected["entries"]?[0]?["model"]?.arrayValue)
        try await root.commit({ tx in
            let entry = try await tx.appendEntry(root.id, value: EntryDraft(kind: assistantEntry.kind, model: model))
            let id = try await tx.createTask(toolTask, input: .model(assistant: entry.id, callId: "c1"),
                                             options: .init(ownership: .conversation()))
            let live = try await tx.doc(LiveDoc, conversationId: root.id)
            try live.set("tools", JSONValue(encoding: [ToolSlot(callId: "c1", name: "parent", taskId: id, status: .pending)]))
        }, context: .background)
    }

    private func storage(_ item: Plan) async throws -> any DurableStorage {
        switch item.backend {
        case .sqlite, .prefix:
            return try await SqliteStorage.open(path: item.path, prefix: item.backend == .prefix ? "pi_" : nil)
        case .jsonl:
            return try await JsonlStorage.open(directory: item.path, fileSystem: LocalExecutionEnv(cwd: item.path))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PI_DU1A_PLAN"] != nil))
    func sharedFiles() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["PI_DU1A_PLAN"])
        let plan = try JSONValue(jsonData: Data(contentsOf: URL(fileURLWithPath: path))).decode([Plan].self)
        #expect(plan.count == 27)
        for item in plan { try await run(item) }
    }

    private func run(_ item: Plan) async throws {
        let store = try await storage(item)
        let harness = try await Harness.open(storage: store, options: .init(models: FakeDurableModels(),
            registry: registry(item.action), clock: TestClock(now: item.now), onWake: { _ in }), context: .background)
        do {
            let expected = try #require(item.expected["tasks"]).decode([TaskRecord].self)
            let parent = expected[0], child = expected[1]
            if item.action == .legacy || item.action == .pending { try await seed(harness, item.expected) }
            try harness.resume()
            try await eventually {
                let record = try await harness.getTask(id: child.id, context: .background)
                let caller = try await harness.getTask(id: parent.id, context: .background)
                return record?.state.status == child.state.status && caller?.state.status == parent.state.status &&
                    record?.state.checkpoint?["phase"] == child.state.checkpoint?["phase"] && !harness.wake().active
            }
            let live = try await harness.snapshot(LiveDoc, conversationId: parent.conversationId, context: .background)
            let nested = try await harness.snapshot(NestedCallDoc, taskId: parent.id, key: "q", context: .background)
            #expect(try JSONValue(encoding: live) == item.expected["live"])
            #expect(try JSONValue(encoding: nested) == item.expected["nested"])
            let records = try await store.scanTasks(.init(order: .ascending), limit: 10, cursor: nil, context: .background).items
            if item.stage == .legacy {
                // Exact-name calls use the v4 shape. Backdate only their version for the old writer boundary.
                let old = records.map { $0.replacing(version: 4) }
                #expect(old == expected)
                try await harness.close(context: .background)
                let file = try await storage(item)
                _ = try await file.commitOne(old.map { .task(value: $0) }, context: .background)
                try await file.close(context: .background)
                return
            }
            #expect(records == expected)
        } catch {
            try? await harness.close(context: .background)
            throw error
        }
        try await harness.close(context: .background)
    }
}
