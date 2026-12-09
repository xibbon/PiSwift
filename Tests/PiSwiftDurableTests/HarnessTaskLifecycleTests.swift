import Synchronization
import Testing
import PiSwiftChord
import PiSwiftDurableTesting
@testable import PiSwiftDurable

@Suite struct HarnessTaskLifecycleTests {
    // upstream harness-tasks.test.ts:1010,1175; harness-lifecycle.test.ts:127,230
    @Test func closeSignalsAndJoinsHandlerWithoutWritingOutcome() async throws {
        let entered = SessionTestGate()
        let release = SessionTestGate()
        let ended = SessionTestLog<Bool>()
        let retained = Mutex<TaskRuntime?>(nil)
        let definition = try harnessOneStep("test.close-join") { _, runtime, _ in
            retained.withLock { $0 = runtime }
            entered.release()
            await release.wait()
            #expect(runtime.signal.aborted)
            ended.append(true)
        }
        let storage = ControlledStorage()
        let harness = try await harnessOpen([AnyTaskDefinition(definition)], storage: storage)
        let root = try await harness.root(context: .background)
        let id = try await harnessStart(root, definition)
        try harness.resume()
        await entered.wait()
        let closed = settled { try await harness.close(context: .background) }
        try await harnessEventually { retained.withLock { $0?.signal.aborted == true } }
        #expect(!closed.isSettled)
        release.release()
        try await harnessEventually { closed.isSettled }
        #expect(ended.values == [true])
        let writes = await storage.commits.flatMap { $0 }
        #expect(!writes.contains { if case .task(let task, _) = $0 { return task.id == id && task.state.status == "terminal" }; return false })
    }

    // upstream harness-tasks.test.ts:929,973,1010,1067
    @Test func abortMarkRejectsRunCommitsAndJoinsBeforeReturning() async throws {
        let entered = SessionTestGate()
        let release = SessionTestGate()
        let retained = Mutex<TaskRuntime?>(nil)
        let log = SessionTestLog<String>()
        let definition = try harnessOneStep("test.abort-join", run: { _, runtime, _ in
            retained.withLock { $0 = runtime }
            entered.release()
            await release.wait()
            log.append("run-end")
        }, abort: { _, runtime, context in
            log.append("abort")
            try await runtime.commit({ _, _ in .terminal(outcome: .aborted(reason: "joined")) }, context: context)
        })
        let harness = try await harnessOpen([AnyTaskDefinition(definition)])
        let root = try await harness.root(context: .background)
        let id = try await harnessStart(root, definition)
        try harness.resume()
        await entered.wait()
        let aborted = settled { try await harness.abortTask(id: id, context: .background) }
        try await harnessEventually { try await harness.getTask(id: id, context: .background)?.abortRequested == true }
        let runtime = try #require(retained.withLock { $0 })
        #expect(runtime.signal.aborted)
        #expect(!aborted.isSettled)
        await #expect(throws: (any Error).self) {
            try await runtime.commit({ _, _ in .terminal(outcome: .completed(result: .number(99))) }, context: .background)
        }
        await #expect(throws: (any Error).self) {
            _ = try await runtime.memo("late", value: .number(99), context: .background)
        }
        release.release()
        try await harnessEventually { aborted.isSettled }
        #expect(try await harness.waitForTask(id: id, context: .background).outcome == .aborted(reason: "joined"))
        #expect(log.values == ["run-end", "abort"])
        try await harness.close(context: .background)
    }

    // upstream harness-tasks.test.ts:1032,1107
    @Test(arguments: ["throw", "nothing", "terminal-then-throw"])
    func abortHandlerMustSettleAndCommittedOutcomeWins(mode: String) async throws {
        let definition = try harnessOneStep("test.abort-contract", run: { _, _, _ in Issue.record("Marked task ran") }, abort: { _, runtime, context in
            if mode == "nothing" { return }
            if mode == "terminal-then-throw" {
                try await runtime.commit({ _, _ in .terminal(outcome: .aborted(reason: "written")) }, context: context)
            }
            throw TaskDefinitionError("abort broke")
        })
        let harness = try await harnessOpen([AnyTaskDefinition(definition)])
        let root = try await harness.root(context: .background)
        let id = try await harnessStart(root, definition)
        _ = try await harness.abortTask(id: id, context: .background)
        let receipt = try await harness.waitForTask(id: id, context: .background)
        #expect(receipt.outcome.status == (mode == "terminal-then-throw" ? "aborted" : "faulted"))
        if mode == "nothing", case .faulted(let error, _) = receipt.outcome {
            #expect(error.message.contains("returned without a terminal outcome"))
        }
        try await harness.close(context: .background)
    }

    // upstream harness-tasks.test.ts:886; harness-ownership.test.ts:462
    @Test func cancelledCallerWaitDoesNotCancelSharedWork() async throws {
        let clock = TestClock()
        let definition = try harnessOneStep("test.wait-cancel") { _, runtime, context in
            // scheduler.ts:2168 removes TaskRuntime.sleep; this gate holds shared work.
            try await holdInvocationUntil(1_000, runtime: runtime, context: context)
            try await runtime.commit({ _, _ in .terminal(outcome: .completed(result: .number(1))) }, context: context)
        }
        let harness = try await harnessOpen([AnyTaskDefinition(definition)], clock: clock)
        let root = try await harness.root(context: .background)
        let id = try await harnessStart(root, definition)
        let caller = ChordContext.background.withCancel()
        let wait = Task { try await harness.waitForTask(id: id, context: caller.context) }
        try await harnessEventually { clock.pendingSleeperCount > 0 }
        caller.cancel()
        await #expect(throws: (any Error).self) { _ = try await wait.value }
        #expect(try await harness.getTask(id: id, context: .background)?.abortRequested == false)
        clock.advance(by: 1_000)
        #expect(try await harness.waitForTask(id: id, context: .background).outcome.status == "completed")
        try await harness.close(context: .background)
    }

    // upstream harness-tasks.test.ts:746,774,797
    @Test func storageFailureDuringReservationRequiresReopen() async throws {
        let storage = FailureProbeStorage(), runs = Mutex(0)
        let definition = try harnessOneStep("test.retry") { _, runtime, context in
            runs.withLock { $0 += 1 }
            try await runtime.commit({ _, _ in .terminal(outcome: .completed(result: .number(1))) }, context: context)
        }
        let opened = try await openTasks(storage: storage, tasks: [AnyTaskDefinition(definition)])
        let root = try await opened.harness.root(context: .background)
        let id = try await harnessStart(root, definition)
        let failure = HarnessStorageFailure("rejected reservation")
        await storage.base.failNextCommit(failure)
        let waiting = Task { try await opened.harness.waitForTask(id: id, context: .background) }
        try opened.harness.resume()
        await expectFailedEnd(opened.harness, failure)
        await expectSessionFailure(failure) { try await waiting.value }
        await expectSessionFailure(failure) { try await opened.harness.getTask(id: id, context: .background) }
        await expectSessionFailure(failure) { try await root.submit(.input(content: .text("wake")), context: .background) }
        #expect(runs.withLock { $0 } == 0)
        #expect(opened.reports.count == 1)
        let reopened = try await openTasks(storage: storage, tasks: [AnyTaskDefinition(definition)])
        #expect(try await reopened.harness.waitForTask(id: id, context: .background).outcome.status == "completed")
        #expect(runs.withLock { $0 } == 1)
        try await reopened.harness.close(context: .background)
    }
}
