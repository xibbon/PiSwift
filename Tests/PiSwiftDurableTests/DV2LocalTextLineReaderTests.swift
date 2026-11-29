import Foundation
import Testing
import PiSwiftChord
@testable import PiSwiftDurable

@Suite struct DV2LocalTextLineReaderTests {
    private func measure(_ bytes: Data, decodedChunk: String? = nil, expectedLines: Int) async throws -> (Int, Int) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pi-dv2-reader-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try bytes.write(to: directory.appendingPathComponent("lines.txt"))
        let env = LocalExecutionEnv(cwd: directory.path)
        let opened = try await env.openTextLineReader("lines.txt", context: .background).get()
        let reader = try #require(opened as? LocalTextLineReader)
        if let decodedChunk { await reader.appendDecoded(decodedChunk) }
        var count = 0
        while let line = try await reader.readLine(context: .background).get() {
            if decodedChunk != nil { #expect(line == .init(text: "x", terminated: true)) }
            else { #expect(line.text.utf8.count == bytes.count && !line.terminated) }
            count += 1
        }
        #expect(count == expectedLines)
        let counts = await reader.workCounts()
        await reader.close(context: .background)
        return counts
    }

    @Test("an 8 MiB line has linear scan and copy counts")
    func longLine() async throws {
        let half = try await measure(Data(repeating: 0x61, count: 4 * 1024 * 1024), expectedLines: 1)
        let full = try await measure(Data(repeating: 0x61, count: 8 * 1024 * 1024), expectedLines: 1)
        #expect(half.0 == 4 * 1024 * 1024 && full.0 == 8 * 1024 * 1024)
        #expect(half.1 == 8 * 1024 * 1024 && full.1 == 16 * 1024 * 1024)
        #expect(Double(full.0 + full.1) / Double(half.0 + half.1) < 2.5)
    }

    @Test("200,000 short lines in one decoded chunk have linear copy counts")
    func shortLines() async throws {
        let half = try await measure(Data(), decodedChunk: String(repeating: "x\n", count: 100_000), expectedLines: 100_000)
        let full = try await measure(Data(), decodedChunk: String(repeating: "x\n", count: 200_000), expectedLines: 200_000)
        #expect(half.0 == 200_000 && full.0 == 400_000)
        #expect(half.1 == 300_000 && full.1 == 600_000)
        #expect(Double(full.0 + full.1) / Double(half.0 + half.1) < 2.5)
    }
}
