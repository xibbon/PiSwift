#if os(macOS)
import Darwin
import Foundation
import Synchronization
import Testing
import PiSwiftChord
@testable import PiSwiftDurable

struct LocalExecutionShellExitTests {
    @Test("a host that reaps the child does not invalidate saved output",
          arguments: [ExecutionErrorCode.timeout, .aborted, .unknown, .callbackError])
    func hostReapedChildKeepsSpill(_ expectedCode: ExecutionErrorCode) async throws {
        let reaped = Mutex(false)
        let hooks = LocalShellHooks(waitForChild: { pid, status, options in
            // Reap this child as a host would, without changing SIGCHLD for other tests.
            let result = waitpid(pid, &status, options)
            guard result == pid else { return result }
            reaped.withLock { $0 = true }
            errno = ECHILD
            return -1
        })
        let env = LocalExecutionEnv(cwd: FileManager.default.temporaryDirectory.path, shellHooks: hooks)
        let controller = AbortController()
        let expected = String(repeating: "line\n", count: 3000)
        let received = Mutex(0)
        var command = "i=0; while [ $i -lt 3000 ]; do echo line; i=$((i+1)); done"
        if expectedCode != .unknown { command += "; exec sleep 60" }
        let result = await env.exec(.shell(command), options: .init(
            timeout: .seconds(expectedCode == .timeout ? 2 : 15),
            onOutput: { text, _, _ in
                let count = received.withLock { $0 += text.utf8.count; return $0 }
                guard count == expected.utf8.count else { return }
                if expectedCode == .aborted { controller.abort() }
                if expectedCode == .callbackError { throw POSIXError(.EIO) }
            },
            spill: .init(afterBytes: defaultMaxBytes, afterLines: defaultMaxLines)),
            context: ChordContext.background.withAbortSignal(controller.signal))
        await env.cleanup(context: .background)
        #expect(reaped.withLock { $0 })
        switch result {
        case .failure(let error):
            defer { removeTestSpill(error.spillPath) }
            #expect(error.code == expectedCode)
            let path = try #require(error.spillPath)
            #expect(try String(contentsOfFile: path, encoding: .utf8) == expected)
        case .success(let value):
            removeTestSpill(value.spillPath)
            Issue.record("Expected a shell error after the host reaped the child")
        }
    }

    @Test("rechecks waitpid after the exit event is consumed", .timeLimit(.minutes(1)))
    func exitBeforeWaitable() async throws {
        struct State: Sendable {
            var deferredPolls = 0
            var wakes = 0
        }
        let state = Mutex(State())
        let hooks = LocalShellHooks(loopWoke: { state.withLock { $0.wakes += 1 } },
            waitForChild: { pid, status, options in
                // The empty command can wake once for each EOF pipe and once for NOTE_EXIT.
                // Keep waitpid unready through all three. A fourth wake needs a bounded wait.
                if options & WNOHANG != 0 {
                    let deferPoll = state.withLock { value in
                        if value.wakes < 4 {
                            value.deferredPolls += 1
                            return true
                        }
                        return false
                    }
                    if deferPoll { return 0 }
                }
                return waitpid(pid, &status, options)
            })
        let env = LocalExecutionEnv(cwd: FileManager.default.temporaryDirectory.path, shellHooks: hooks)
        let result = await env.exec(.shell("exit 23"), options: nil, context: .background)
        #expect(try result.get().exitCode == 23)
        #expect(state.withLock { $0.deferredPolls } >= 2)
        #expect(state.withLock { $0.wakes } >= 4)
        await env.cleanup(context: .background)
    }

    @Test("500 short commands finish with 32 commands at a time and no timeout", .timeLimit(.minutes(1)))
    func shortCommandStress() async throws {
        let env = LocalExecutionEnv()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<500 {
                if index >= 32 { try await group.next() }
                group.addTask {
                    let result = try await env.exec(.argv(["/usr/bin/true"]), options: nil, context: .background).get()
                    #expect(result.exitCode == 0)
                }
            }
            try await group.waitForAll()
        }
        await env.cleanup(context: .background)
    }
}
#endif
