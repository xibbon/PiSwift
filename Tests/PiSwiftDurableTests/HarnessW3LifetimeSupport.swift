import Synchronization
import Testing
import PiSwiftChord
import PiSwiftDurableTesting
@testable import PiSwiftDurable

private struct W3GateOpened: Error {}

/// Each input has one completion signal and one optional abort signal.
final class W3LifetimeControl: Sendable {
    let clock = TestClock()
    let runs = SessionTestLog<Int>()
    let aborts = SessionTestLog<TaskAbortReason?>()
    let abortInputs = SessionTestLog<Int>()
    private let signals = Mutex<[Int: AbortController]>([:])
    private let slowAborts = Mutex<Set<Int>>([])

    private func signal(_ key: Int) -> AbortController {
        signals.withLock { values in
            if let value = values[key] { return value }
            let value = AbortController(); values[key] = value; return value
        }
    }
    func open(_ input: Int) { signal(input).abort(W3GateOpened()) }
    func holdAbort(_ input: Int) { slowAborts.withLock { _ = $0.insert(input) } }
    func openAbort(_ input: Int) { open(-input - 1) }
    func wait(_ key: Int, runtime: TaskRuntime, context: ChordContext) async throws {
        let gate = signal(key)
        if !gate.signal.aborted {
            // Upstream harness-scheduler-indexes.test.ts:29-31 races the gate and abort.
            // scheduler.ts:2168: hold this invocation without a durable sleep.
            let signals = [gate.signal, runtime.signal] + (context.abortSignal.map { [$0] } ?? [])
            do { try await harnessToolAwaitAbort(context.withAbortSignal(.any(signals))) }
            catch { if !gate.signal.aborted { throw error } }
        }
        try runtime.signal.throwIfAborted()
    }
    func definition(_ name: String = "test.w3.hold") throws -> HarnessTestTask {
        try harnessOneStep(name, run: { [self] task, runtime, context in
            runs.append(task.input)
            try await wait(task.input, runtime: runtime, context: context)
            try await runtime.commit({ _, _ in .terminal(outcome: .completed(result: .number(Double(task.input)))) }, context: context)
        }, abort: { [self] task, runtime, context in
            aborts.append(task.record.abortReason)
            abortInputs.append(task.input)
            if slowAborts.withLock({ $0.contains(task.input) }) {
                try await wait(-task.input - 1, runtime: runtime, context: context)
            }
            try await runtime.commit({ _, _ in .terminal(outcome: .aborted(reason: "test")) }, context: context)
        })
    }
}

func w3Terminal(_ harness: Harness, _ id: TaskID) async throws -> SettledTask {
    return try await harness.waitForTask(id: id, context: .background)
}

func w3State(_ harness: Harness, _ id: TaskID, _ status: String) async throws {
    let watch = try await harness.watchTaskGraph(context: .background)
    let (updates, continuation) = AsyncStream<TaskGraph>.makeStream(bufferingPolicy: .bufferingNewest(1))
    try watch.start { call, _ in
        switch call {
        case .value(let graph, _, _): continuation.yield(graph)
        case .failed: continuation.finish()
        }
    }
    defer { watch.end(.stopped); continuation.finish() }
    let key = String(id.rawValue)
    if watch.value.tasks[key]?.state.status == status { return }
    for await graph in updates {
        if graph.tasks[key]?.state.status == status { return }
    }
    throw TaskDefinitionError("Task \(id.rawValue) did not reach \(status) before its graph watch ended")
}

func w3Eventually(_ harness: Harness, _ label: String,
                  _ condition: @escaping @Sendable () async throws -> Bool) async throws {
    do { try await harnessEventually(condition) }
    catch {
        let scheduler = harness.tasks.state.withLock { state in
            "pumping=\(state.pumping) wakeScheduled=\(state.wakeScheduled) reconcileScheduled=\(state.reconcileScheduled) " +
            "reconcilingWork=\(state.reconcilingWork) invocations=\(state.invocations.count) nodes=\(state.nodes.count)"
        }
        let inspection = try? await harness.inspect(context: .background)
        print("W3 wait expired: \(label); scheduler: \(scheduler); inspection: \(String(describing: inspection))")
        throw error
    }
}
