import Foundation
import Synchronization
import Testing
import PiSwiftAI
import PiSwiftChord
import PiSwiftDurableTesting
@testable import PiSwiftDurable

@Suite("PiSwiftDurableTests.DU6CodemodeTruncation", .timeLimit(.minutes(2)))
struct DU6CodemodeTruncationTests {
    private func makeSetup(_ sandbox: DeterministicCodemodeSandbox) throws -> HarnessChatSetup {
        let setup = HarnessChatSetup()
        try setup.registry.install(createCodemodeExtension(options: .init(sandbox: sandbox, models: false)))
        return setup
    }

    private var script: [(String, JSONObject, String)] { [("codemode", ["code": "script"], "cm")] }

    private func warning(_ message: String) -> ToolDiagnostic {
        .init(severity: .warn, message: message, code: "nested_output_truncated")
    }

    private func checkResult(_ entries: [EntryRecord], warnings: [ToolDiagnostic], isError: Bool = false) throws -> String {
        let entry = try #require(entries.last { $0.kind == toolResultEntry.kind })
        let message = try #require(harnessToolResults([entry]).first)
        #expect(message.isError == isError)
        #expect(try toolResultEntry.data(from: entry)?.diagnostics == warnings)
        var parts = message.content.compactMap { block -> String? in
            if case .text(let value) = block { return value.text }
            return nil
        }
        if !warnings.isEmpty {
            let rendered = warnings.map { "[warn] " + $0.message }.joined(separator: "\n")
            #expect(parts.popLast() == "<harness>\n" + rendered + "\n</harness>")
        }
        let text = parts.joined()
        let marker = try #require(text.range(of: "\nOutput:\n"))
        return String(text[marker.upperBound...])
    }
}

extension DU6CodemodeTruncationTests {
    enum RestartPoint: CaseIterable, Sendable { case live, interrupted, decided }

    // v1.8.0 codemode.test.ts:978. The nested result holds four UTF-16 units ("one\n").
    @Test(arguments: RestartPoint.allCases)
    func truncationAndSpillStayOutsideTheScriptValue(at point: RestartPoint) async throws {
        let sandbox = DeterministicCodemodeSandbox { state in
            switch state.seq {
            case 0: return .init(calls: [.init(name: "big", args: [:])])
            case 1: return .init(calls: [.init(name: "hold", args: [:])])
            default:
                guard case .success(let value) = state.deliveries[0].outcome,
                      let text = value?.stringValue else {
                    return .init(result: .init(error: .init(kind: .script, message: "Expected text")))
                }
                return .init(result: .init(value: .number(Double(text.utf16.count))))
            }
        }
        let setup = try makeSetup(sandbox)
        let invocations = Mutex(0)
        let tool = try harnessTestTool("big", limits: .init(maxLines: 1), execute: { _, _, _ in
            invocations.withLock { $0 += 1 }
            return .init(output: [.text(.init(text: "one\ntwo"))],
                         diagnostics: [.init(severity: .info, message: "Full output: /tmp/big.txt", code: "full_output")])
        })
        try installHarnessTool(tool, setup: setup)
        let reached = HarnessChatSignal(), reopened = HarnessChatSignal()
        var hold = try harnessTestTool("hold", execute: { _, _, context in
            if point == .interrupted && !reopened.isSignalled {
                reached.signal()
                try await harnessToolAwaitAbort(context)
            }
            return .init(output: [])
        })
        hold.replay = .safe
        try installHarnessTool(hold, setup: setup)
        try setup.registry.install(Extension(name: "observe-decision", hooks: [hook(ToolHooks(afterTool: { call, _, _, context in
            if call.name == "codemode" && point == .decided && !reopened.isSignalled {
                reached.signal()
                try await harnessToolAwaitAbort(context)
            }
            return nil
        }))]))
        let expected = warning("tools.big: Output truncated to its beginning: 1 lines, 3 bytes dropped\nFull output: /tmp/big.txt")
        setup.models.setResponses([.message(try toolCalls(script)), .message(chatAssistant("done"))])
        let directory = try sqliteTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("chat.sqlite").path
        var opened = try await openChat(storage: SqliteStorage.open(path: path), setup: setup)
        let id = try await generationSubmit(opened).id
        if point != .live {
            try await eventually { reached.isSignalled }
            let first = opened
            let tasks = try await first.harness.commit({ tx in
                try await tx.scanTasks(.init(kind: "pi.tool"), limit: 10).items
            }, context: .background)
            let task = try #require(tasks.first { $0.input["kind"] == "model" }).id
            if point == .interrupted {
                try await eventually {
                    let journal = try await first.harness.snapshot(CodemodeJournalDoc, taskId: task, context: .background)
                    return journal?["entries"]?[0]?["id"] == 1 && journal?["entries"]?[0]?["issuedAfter"] == 2
                }
            }
            let run = try await first.harness.snapshot(CodemodeRunDoc, taskId: task, context: .background)
            if point == .decided {
                #expect(try run?["result"]?["diagnostics"] == JSONValue(encoding: [expected]))
            } else {
                #expect(run?["result"] == nil)
            }
            try await first.harness.close(context: .background)
            if point == .interrupted {
                // Replay must use the declaration that the original script saw.
                var replacement = tool
                replacement.structuredOutputSchema = ["type": "string"]
                try installHarnessTool(replacement, setup: setup)
            }
            reopened.signal()
            opened = try await openChat(storage: SqliteStorage.open(path: path), setup: setup)
            try opened.harness.resume()
        }
        let submission = try #require(try await opened.harness.submission(id: id, context: .background))
        #expect(try await submission.wait(context: .background).status == "done")
        #expect(try await checkResult(allEntries(opened.root), warnings: [expected]) == "4")
        #expect(invocations.withLock { $0 } == 1)
        #expect(await sandbox.starts.count == (point == .interrupted ? 2 : 1))
        try await opened.harness.close(context: .background)
    }

    @Test(arguments: [true, false])
    func boundsTheFirstTruncationAndSpillSeparatelyOnFailure(exceedsLimit: Bool) async throws {
        let prefix = "tools.big_tool: "
        let padding = String(repeating: "x", count: 2044 - prefix.utf16.count)
        let spillPadding = String(repeating: "y", count: 2043)
        let notice = padding + "😀ab" + (exceedsLimit ? "c" : "")
        let spill = spillPadding + "😀abc" + (exceedsLimit ? "d" : "")
        let sandbox = DeterministicCodemodeSandbox { state in
            if state.seq == 0 { return .init(calls: [.init(name: "big-tool", args: [:])]) }
            switch state.deliveries[0].outcome {
            case .failure(let message, _): return .init(result: .init(error: .init(kind: .script, message: message)))
            case .success(let value): return .init(result: .init(value: value))
            }
        }
        let setup = try makeSetup(sandbox)
        try installHarnessTool(harnessTestTool("big-tool", execute: { _, _, _ in
            .init(output: [.text(.init(text: "access denied"))], isError: true, diagnostics: [
                .init(severity: .info, message: spill, code: "full_output"),
                .init(severity: .warn, message: notice, code: "truncated"),
                .init(severity: .warn, message: "second cut", code: "truncated"),
                .init(severity: .info, message: "second spill", code: "full_output"),
            ])
        }), setup: setup)
        let (opened, entries) = try await runHarnessTools(setup, calls: script)
        // Swift repairs the unpaired high surrogate at the end of a UTF-16 slice.
        let line = exceedsLimit ? prefix + padding + "\u{FFFD}..." : prefix + notice
        let path = exceedsLimit ? spillPadding + "😀..." : spill
        let output = try checkResult(entries, warnings: [warning(line + "\n" + path)], isError: true)
        let entry = try #require(entries.last { $0.kind == toolResultEntry.kind })
        let note = try #require(toolResultEntry.data(from: entry)?.diagnostics.first)
        #expect(note.message.components(separatedBy: "\n").map { $0.utf16.count } == [2048, 2048])
        #expect(output.hasPrefix("Script error:\nError: access denied\n"))
        #expect(!output.contains("<harness>"))
        try await opened.harness.close(context: .background)
    }

    // v1.8.0 codemode.test.ts:998. A display cut on structured output and a
    // spill notice without a cut both leave the outer diagnostics empty.
    @Test(arguments: [true, false])
    func completeScriptValuesHaveNoTruncationWarning(structured: Bool) async throws {
        let sandbox = DeterministicCodemodeSandbox { state in
            if state.seq == 0 { return .init(calls: [.init(name: "big", args: [:])]) }
            guard case .success(let value) = state.deliveries[0].outcome else {
                return .init(result: .init(error: .init(kind: .script, message: "Expected a tool value")))
            }
            return .init(result: .init(value: value))
        }
        let setup = try makeSetup(sandbox)
        var tool = try harnessTestTool("big", limits: .init(maxLines: 1), execute: { _, _, _ in
            .init(output: [.text(.init(text: structured ? "one\ntwo" : "whole value"))],
                  structuredOutput: structured ? "whole value" : nil,
                  diagnostics: [.init(severity: .info, message: "Full output: /tmp/big.txt", code: "full_output")])
        })
        if structured { tool.structuredOutputSchema = ["type": "string"] }
        try installHarnessTool(tool, setup: setup)
        let (opened, entries) = try await runHarnessTools(setup, calls: script)
        #expect(try checkResult(entries, warnings: []) == "whole value")
        try await opened.harness.close(context: .background)
    }

    // v1.8.0 codemode.test.ts:1012. Release each call after the VM receives its successor.
    @Test func parallelCallsKeepTheFiveLowestIDsWhenTheScriptEmitsNothing() async throws {
        let count = 12
        let gates = (0..<count).map { _ in HarnessChatSignal() }
        let sandbox = DeterministicCodemodeSandbox { state in
            if state.seq == 0 {
                let calls = (1...count).map { id in
                    DeterministicCodemodeCall(name: "big", args: ["text": .string(String(id))])
                }
                gates[count - 1].signal()
                return .init(calls: calls)
            }
            if state.seq < count {
                gates[count - state.seq - 1].signal()
                return .init()
            }
            #expect(state.deliveries.map(\.id) == Array((1...count).reversed()))
            return .init(result: .init())
        }
        let setup = try makeSetup(sandbox)
        try installHarnessTool(harnessTestTool("big", execute: { args, _, _ in
            let text = try #require(args["text"]?.stringValue)
            let id = try #require(Int(text))
            await gates[id - 1].wait()
            return .init(output: [], diagnostics: [.init(severity: .warn, message: text, code: "truncated")])
        }), setup: setup)
        let (opened, entries) = try await runHarnessTools(setup, calls: script)
        let warnings = (1...5).map { warning("tools.big: \($0)") }
            + [warning("Additional nested calls with truncated output: 7.")]
        #expect(try checkResult(entries, warnings: warnings) == "")
        try await opened.harness.close(context: .background)
    }
}
