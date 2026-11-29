import Foundation
import Testing
import PiSwiftAI
import PiSwiftAgent
@testable import PiSwiftCodingAgent

private struct CC2Printing: BashOperations {
    let output: String
    let exitCode: Int
    init(_ output: String, exitCode: Int = 0) { self.output = output; self.exitCode = exitCode }
    func execute(_ command: String, options: BashExecutorOptions?) async throws -> BashResult {
        for part in stride(from: 0, to: output.utf8.count, by: 65_536) {
            let bytes = Array(output.utf8)
            options?.onChunk?(String(decoding: bytes[part..<min(part + 65_536, bytes.count)], as: UTF8.self))
        }
        return BashResult(output: output, exitCode: exitCode, cancelled: false, truncated: false)
    }
}

private struct CC2LatePrinting: BashOperations {
    let output: String
    let callback: LockedState<(@Sendable (String) -> Void)?>
    func execute(_ command: String, options: BashExecutorOptions?) async throws -> BashResult {
        options?.onChunk?(output)
        callback.withLock { $0 = options?.onChunk }
        return BashResult(output: output, exitCode: 7, cancelled: false, truncated: false)
    }
}

private func cc2Numbers(_ count: Int) -> String {
    (1...count).map { "\($0)\n" }.joined()
}

private func cc2FailedWriter(_ code: String) -> OutputFileWriter {
    OutputFileWriter { _, _, _ in .failed("\(code): injected file failure") }
}

private func cc2Tool(_ output: String, code: String) -> PiSwiftAgent.AgentTool {
    var options = BashToolOptions(operations: CC2Printing(output))
    options.outputFileWriter = cc2FailedWriter(code)
    return createBashTool(cwd: "/tmp", options: options)
}

@Test(arguments: ["ENOENT", "ENOSPC"])
func cc2BashToolKeepsOutputTailWhenTempFileFails(code: String) async throws {
    // output-file-failures.test.ts:187: "keeps the output tail when the temp file %s fails".
    let result = try await cc2Tool(cc2Numbers(300_000), code: code)
        .execute("cc2", ["command": AnyCodable("seq 300000")], nil, nil)
    let text = result.content.compactMap { if case .text(let value) = $0 { return value.text }; return nil }.joined()
    #expect(text.contains("299999\n300000"))
    #expect(text.contains("Could not save the full output: \(code)"))
    let details = try #require(result.details?.value as? [String: Any])
    #expect((details["fullOutputError"] as? String)?.contains(code) == true)
    #expect(details["fullOutputPath"] as? String == nil)
    let structured = try #require(result.structuredContent?.value as? [String: Any])
    #expect(structured["truncated"] as? Bool == true)
    #expect((structured["output"] as? String)?.hasPrefix("[... ") == true)
    #expect((structured["full_output_error"] as? String)?.contains(code) == true)
    #expect(structured["full_output_path"] as? String == nil)
}

@Test func cc2ScriptsGetWholeOutputWhenItFitsMemory() async throws {
    // output-file-failures.test.ts:209: "gives scripts the whole output when it all fits in memory".
    let output = cc2Numbers(3_000)
    let result = try await cc2Tool(output, code: "ENOENT").execute("cc2", ["command": AnyCodable("seq 3000")], nil, nil)
    let structured = try #require(result.structuredContent?.value as? [String: Any])
    #expect(structured["output"] as? String == output)
    #expect(structured["truncated"] as? Bool == false)
    #expect(structured["full_output_error"] == nil)
    #expect((result.details?.value as? [String: Any])?["fullOutputError"] as? String != nil)
}

@Test func cc2ScriptsKeepEndOfOverlongLine() async throws {
    // output-file-failures.test.ts:223: "keeps the end of one over-long line for scripts".
    let result = try await cc2Tool(String(repeating: "x", count: 300_000) + "\n", code: "ENOENT")
        .execute("cc2", ["command": AnyCodable("long-line")], nil, nil)
    let structured = try #require(result.structuredContent?.value as? [String: Any])
    let output = try #require(structured["output"] as? String)
    #expect(output.hasPrefix("[... "))
    #expect(output.hasSuffix(String(repeating: "x", count: 1000) + "\n"))
}

@Test(arguments: ["ENOENT", "ENOSPC"])
func cc2UserBashKeepsTailAndReason(code: String) async throws {
    // output-file-failures.test.ts:254: "keeps the output tail when the temp file %s fails" (user bash).
    var options = BashExecutorOptions()
    options.outputFileWriter = cc2FailedWriter(code)
    let result = try await executeBashWithOperations("seq 3000", operations: CC2Printing(cc2Numbers(3_000)), options: options)
    #expect(result.truncated)
    #expect(result.fullOutputPath == nil)
    #expect(result.fullOutputError?.contains(code) == true)
    #expect(result.output.contains("2999\n3000"))
    let message = BashExecutionMessage(command: "seq 3000", output: result.output, exitCode: result.exitCode,
        cancelled: result.cancelled, truncated: result.truncated, fullOutputError: result.fullOutputError, timestamp: 0)
    #expect(bashExecutionToText(message).hasSuffix("[Output truncated. Could not save the full output: \(code): injected file failure]"))
}

@Test func cc2NoFailureWhenCleanOutputIsNotTruncated() async throws {
    // output-file-failures.test.ts:285: "reports no failure for output that is not truncated"; ANSI-free Swift shell output.
    var options = BashExecutorOptions()
    options.outputFileWriter = cc2FailedWriter("ENOENT")
    let colored = String(repeating: "\u{1B}[31m\u{1B}[0m", count: 7000) + "done\n"
    let result = try await executeBashWithOperations("build", operations: CC2Printing(colored), options: options)
    #expect(!result.truncated)
    #expect(result.fullOutputError == nil)
}

@Test func cc2ResultFrozenAtProcessEnd() async throws {
    // output-file-failures.test.ts:296: "decides the result when the command ends, not after the file is closed".
    let output = cc2Numbers(3_000)
    let callback = LockedState<(@Sendable (String) -> Void)?>(nil)
    let result = try await executeBashWithOperations("seq 3000", operations: CC2LatePrinting(output: output, callback: callback))
    callback.withLock { $0 }?("late output\n")
    #expect(result.exitCode == 7)
    #expect(!result.cancelled)
    #expect(result.truncated)
    #expect(!result.output.contains("late output"))
    let path = try #require(result.fullOutputPath)
    defer { try? FileManager.default.removeItem(atPath: path) }
    #expect(try String(contentsOfFile: path, encoding: .utf8) == output)
}

@Test func cc2StoredBashErrorRoundTripAndOldSession() throws {
    // messages.ts:100–108 and output-file-failures.test.ts:326: "still says the output is truncated".
    let old = BashExecutionMessage(command: "x", output: "tail", exitCode: 0, cancelled: false, truncated: true, timestamp: 0)
    #expect(bashExecutionToText(old).hasSuffix("[Output truncated]"))
    let current = BashExecutionMessage(command: "x", output: "tail", exitCode: 0, cancelled: false,
        truncated: true, fullOutputError: "ENOSPC", timestamp: 0)
    let encoded = makeBashExecutionAgentMessage(current)
    guard case .custom(let custom) = encoded, case .bashExecution(let decoded) = custom.decode() else {
        Issue.record("Stored bash message did not decode")
        return
    }
    #expect(decoded.fullOutputError == "ENOSPC")
    #expect(bashExecutionToText(decoded).hasSuffix("[Output truncated. Could not save the full output: ENOSPC]"))
    guard case .custom(let oldCustom) = makeBashExecutionAgentMessage(old), case .bashExecution(let oldDecoded) = oldCustom.decode() else {
        Issue.record("Old bash message did not decode")
        return
    }
    #expect(oldDecoded.fullOutputError == nil)
}

@Test func cc2OutputFileOpenFailureAndExistingTarget() throws {
    // output-file-failures.test.ts:133 "reports an open failure from close() instead of crashing";
    // :160 "leaves a file it did not create in place".
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cc2-\(UUID().uuidString)")
    #expect(throws: Error.self) { try createOutputFileStream(at: directory.appendingPathComponent("missing.log").path) }
    let existing = FileManager.default.temporaryDirectory.appendingPathComponent("cc2-existing-\(UUID().uuidString)")
    try Data("owner".utf8).write(to: existing)
    defer { try? FileManager.default.removeItem(at: existing) }
    #expect(throws: Error.self) { try createOutputFileStream(at: existing.path) }
    #expect(try Data(contentsOf: existing) == Data("owner".utf8))
}

@Test func cc2OutputFileWriteFailureRemovesPartialFile() throws {
    // output-file-failures.test.ts:142: "drops a partially written file and does not hang on close".
    let directory = FileManager.default.temporaryDirectory
    let before = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    #expect(throws: Error.self) {
        try writeOutputFile(prefix: "cc2-partial", extension: ".log", data: Data("data".utf8), write: { file, data in
            try file.write(contentsOf: data)
            throw POSIXError(.ENOSPC)
        })
    }
    let after = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    #expect(after.subtracting(before).filter { $0.hasPrefix("cc2-partial-") }.isEmpty)
}

@Test func cc2OutputFileCloseFailureRemovesPartialFile() throws {
    // output-file-failures.test.ts:152: "reports a failure while closing the file, not saved".
    let directory = FileManager.default.temporaryDirectory
    let before = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    #expect(throws: Error.self) {
        try writeOutputFile(prefix: "cc2-close", extension: ".log", data: Data("data".utf8), close: { _ in
            throw POSIXError(.EDQUOT)
        })
    }
    let after = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    #expect(after.subtracting(before).filter { $0.hasPrefix("cc2-close-") }.isEmpty)
}

@Test func cc2OutputFileSuccessIsCompleteAtReturn() throws {
    // output-file-failures.test.ts:168: "saves the full output when writing succeeds"; close is synchronous.
    let path = try writeOutputFile(prefix: "cc2-success", extension: ".log", data: Data("data".utf8))
    defer { try? FileManager.default.removeItem(atPath: path) }
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("data".utf8))
}

@Test(arguments: [60_000, 219_000])
func cc2OverlongLineWithBlankLines(length: Int) {
    // tools.test.ts:864 and truncate.ts:206–221.
    let result = truncateTail(String(repeating: "x", count: length) + "\n\n")
    #expect(result.truncated)
    #expect(result.lastLinePartial)
    #expect(result.content.contains(String(repeating: "x", count: 1000)))
    #expect(result.content.hasSuffix("\n"))
}

@Test func cc2OverlongLineWithCRLFBlankLines() {
    // tools.test.ts:864: CRLF variant.
    let result = truncateTail(String(repeating: "x", count: 219_000) + "\r\n\r\n")
    #expect(result.truncated)
    #expect(result.lastLinePartial)
    #expect(result.content.contains(String(repeating: "x", count: 1000)))
}
