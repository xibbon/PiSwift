import Foundation
import PiSwiftAI
import PiSwiftChord
import PiSwiftDurableTesting
import Testing
@testable import PiSwiftDurable

#if os(macOS)
@Suite struct DV3CrossLanguageFixtureTests {
    private enum Backend: String, CaseIterable, Decodable { case sqlite, prefix, jsonl }
    private enum Step: String, Decodable { case seed, extend }
    private struct Fixture: Decodable {
        let backend: Backend
        let path: String
        let step: Step
    }

    private struct Input: Codable, Sendable {
        var previous: TaskID?
    }

    private struct Checkpoint: TaskCheckpoint {
        enum Phase: String, Codable, Sendable { case waitValue, waitExpiry, pause, finish }
        let phase: Phase
    }

    private struct Result: Codable, Sendable {
        let states: [SignalState<JSONValue>]
        let previous: [SignalState<JSONValue>]?
    }

    private typealias SignalTask = TaskDefinition<Input, Checkpoint, Result, NoTaskHooks>
    private static let now: Int64 = 1_000
    private static let signalName = "fixture.dv3.answer"
    private static let payload: JSONValue = ["text": "yes"]
    private static let tagged: JSONValue = [["kind": "value", "value": payload], ["kind": "expired"]]
    private static let usageKey = "fixture/model"

    @Test(.enabled(if: ProcessInfo.processInfo.environment["PISWIFT_DV3_PLAN"] != nil), .timeLimit(.minutes(2)))
    func crossLanguageFiles() async throws {
        let planPath = try #require(ProcessInfo.processInfo.environment["PISWIFT_DV3_PLAN"])
        let plan = try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: URL(fileURLWithPath: planPath)))
        for item in plan {
            try await run(item)
        }
    }

    @Test(arguments: Backend.allCases)
    private func legacySignalStatesContinueFromFile(backend: Backend) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent(backend.rawValue).path
        try await run(Fixture(backend: backend, path: path, step: .seed), legacy: true)
        try await run(Fixture(backend: backend, path: path, step: .extend))
    }

    private func run(_ item: Fixture, legacy: Bool = false) async throws {
        let storage: any DurableStorage
        switch item.backend {
        case .sqlite, .prefix:
            storage = try await SqliteStorage.open(path: item.path, prefix: item.backend == .prefix ? "pi_" : nil)
        case .jsonl:
            storage = try await JsonlStorage.open(directory: item.path, fileSystem: LocalExecutionEnv(cwd: item.path))
        }
        let signal: SignalToken<JSONValue> = try defineSignal(name: Self.signalName, version: 1, schema: [
            "type": "object", "properties": ["text": ["type": "string"]], "required": ["text"],
            "additionalProperties": false,
        ])
        let task = Self.makeTask(signal, legacy: legacy)
        let registry = createRegistry()
        try registry.install(Extension(name: "fixture.dv3", tasks: [task.eraseToAnyTaskDefinition()]))
        let reports = SessionTestLog<String>()
        let harness = try await Harness.open(storage: storage, options: .init(models: FakeDurableModels(),
            registry: registry, clock: TestClock(now: Self.now), onWake: { _ in },
            onReport: { (report: Report) in reports.append(String(describing: report.error)) }), context: .background)
        do {
            switch item.step {
            case .seed:
                let root = try await harness.root(context: .background)
                let first = try await root.commit({ tx in
                    try await tx.createTask(task, input: Input(), options: .init(ownership: .conversation()))
                }, context: .background)
                let delivery = try await harness.commit({ tx in
                    try await tx.signal(first, token: signal, key: "value", value: Self.payload)
                }, context: .background)
                try #require(delivery == .delivered)
                let outcome = try await harness.waitForTask(id: first, context: .background).outcome
                guard case .completed(let result, _) = outcome else {
                    throw SessionError.message("First DV3 task did not complete: \(outcome)")
                }
                let states = try #require(result["states"])
                if legacy {
                    #expect(states == [["value": Self.payload], ["expired": true]])
                } else {
                    #expect(states == Self.tagged)
                }
                let second = try await root.commit({ tx in
                    try await tx.createTask(task, input: Input(previous: first), options: .init(ownership: .conversation()))
                }, context: .background)
                try await waitForSleep(harness, task: second, phase: .waitExpiry)
                let secondDelivery = try await harness.signal(taskId: second, token: signal, key: "value",
                    value: Self.payload, context: .background)
                try #require(secondDelivery == .delivered)
                try await waitForSleep(harness, task: second, phase: .finish)
            case .extend:
                let records = try await storage.scanTasks(.init(kind: task.name, order: .ascending), limit: 3,
                    cursor: nil, context: .background).items
                try #require(records.count == 2)
                let pending = records[1]
                try #require(pending.state.status == "sleeping")
                let before = try await harness.usage(context: .background)
                #expect(before.models[Self.usageKey]?.imageOutput == 1)
                #expect(before.models[Self.usageKey]?.cost.totalFromProvider == true)
                let delivery = try await harness.signal(taskId: pending.id, token: signal, key: "continue",
                    value: Self.payload, context: .background)
                try #require(delivery == .delivered)
                let outcome = try await harness.waitForTask(id: pending.id, context: .background).outcome
                #expect(outcome == .completed(result: ["states": Self.tagged, "previous": Self.tagged]))
                let after = try await harness.usage(context: .background)
                #expect(after.models[Self.usageKey]?.imageOutput == 4)
                #expect(after.models[Self.usageKey]?.cost.totalFromProvider == true)
            }
        } catch {
            try? await harness.close(context: .background)
            throw error
        }
        try await harness.close(context: .background)
        #expect(reports.values.isEmpty)
    }

    private func waitForSleep(_ harness: Harness, task: TaskID, phase: Checkpoint.Phase) async throws {
        try await harnessEventually {
            guard case .sleeping(let checkpoint, _, _) = try await harness.getTask(
                id: task, context: .background)?.state else { return false }
            return checkpoint["phase"] == .string(phase.rawValue) && !harness.wake().active
        }
    }

    private static func makeTask(_ signal: SignalToken<JSONValue>, legacy: Bool) -> SignalTask {
        try! SignalTask(name: "fixture.dv3.signal", version: 1, initial: { _ in Checkpoint(phase: .waitValue) },
            phase: { task, runtime, context in
                switch task.checkpoint.phase {
                case .waitValue:
                    try await runtime.sleep(signals: [signal.key("value")],
                        checkpoint: JSONValue(encoding: Checkpoint(phase: .waitExpiry)), context: context)
                case .waitExpiry:
                    let next: Checkpoint.Phase = task.input.previous == nil ? .finish : .pause
                    try await runtime.sleep(signals: [signal.key("expiry")], until: Double(now),
                        checkpoint: JSONValue(encoding: Checkpoint(phase: next)), context: context)
                case .pause:
                    try await runtime.sleep(signals: [signal.key("continue")],
                        checkpoint: JSONValue(encoding: Checkpoint(phase: .finish)), context: context)
                case .finish:
                    let value = try #require(try await runtime.readSignal(signal, key: "value", context: context))
                    let expired = try #require(try await runtime.readSignal(signal, key: "expiry", context: context))
                    var previous: [SignalState<JSONValue>]?
                    if let id = task.input.previous {
                        let record = try #require(try await runtime.getTask(id, context: context))
                        guard case .terminal(.completed(let payload, _), _) = record.state else {
                            throw SessionError.message("DV3 continuation could not read the previous result")
                        }
                        previous = try payload.decode(Result.self).states
                    }
                    let result: JSONValue
                    if legacy && previous == nil {
                        result = ["states": [["value": payload], ["expired": true]]]
                    } else {
                        result = try JSONValue(encoding: Result(states: [value, expired], previous: previous))
                    }
                    try await runtime.commit({ tx, _ in
                        let usage = previous == nil
                            ? Usage(input: 1, output: 2, cacheRead: 0, cacheWrite: 0, imageOutput: 1, totalTokens: 3,
                                cost: UsageCost(output: 1, total: 1, totalFromProvider: true))
                            : Usage(input: 4, output: 5, cacheRead: 0, cacheWrite: 0, imageOutput: 3, totalTokens: 9,
                                cost: UsageCost(output: 2, total: 2, totalFromProvider: false))
                        try await recordUsage(tx: tx, conversationId: runtime.conversationId, bucket: .models,
                            key: usageKey, usage: usage)
                        return .terminal(outcome: .completed(result: result))
                    }, context: context)
                }
            }, abort: { _, runtime, context in
                try await runtime.commit({ _, _ in .terminal(outcome: .aborted(reason: "fixture")) }, context: context)
            })
    }
}
#endif
