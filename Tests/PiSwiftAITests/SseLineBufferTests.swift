import Foundation
import Testing
@testable import PiSwiftAI

private func events(_ chunks: [Data]) async throws -> [ServerSentEvent] {
    let body = AsyncThrowingStream<Data, Error> { continuation in
        for chunk in chunks { continuation.yield(chunk) }
        continuation.finish()
    }
    var result: [ServerSentEvent] = []
    for try await event in iterateSseEvents(body: body) { result.append(event) }
    return result
}

@Suite("SSE line buffer", .timeLimit(.minutes(1)))
struct SseLineBufferTests {
    @Test func everyChunkingAndLineEndingKeepsUTF8AndRawLines() async throws {
        for separator in ["\n", "\r\n", "\r"] {
            let wire = [": keepalive", "event: delta", "data: {\"a\":", "data:  \"é\"}", "", "data: tail"]
                .joined(separator: separator)
            let bytes = Data(wire.utf8)
            for size in 1...bytes.count {
                var chunks: [Data] = []
                for offset in stride(from: 0, to: bytes.count, by: size) {
                    chunks.append(bytes.subdata(in: offset..<min(offset + size, bytes.count)))
                }
                let parsed = try await events(chunks)
                #expect(parsed.count == 2)
                #expect(parsed[0].event == "delta")
                #expect(parsed[0].data == "{\"a\":\n \"é\"}")
                #expect(parsed[0].raw == [": keepalive", "event: delta", "data: {\"a\":", "data:  \"é\"}"])
                #expect(parsed[1].event == nil)
                #expect(parsed[1].data == "tail")
                #expect(parsed[1].raw == ["data: tail"])
            }
        }
    }

    @Test func emptyEventNameAndCommentOnlyFrameDoNotLeak() async throws {
        let parsed = try await events([Data("event:\n\n: ping\n\ndata: x\n\n".utf8)])
        #expect(parsed.count == 1)
        #expect(parsed[0].event == nil)
        #expect(parsed[0].data == "x")
        #expect(parsed[0].raw == ["data: x"])
    }

    @Test func byteOrderMarkIsRemovedFromFirstField() async throws {
        let parsed = try await events([Data("\u{FEFF}data: x\n\n".utf8)])
        #expect(parsed.map(\.data) == ["x"])
    }

    @Test func fourMiBFrameScansEachByteOnce() {
        let payload = Data(repeating: 65, count: 4 * 1024 * 1024)
        var bytes = Data("data: ".utf8)
        bytes.append(payload)
        bytes.append(Data("\n\n".utf8))
        var lines = SseLineBuffer()
        var parsed: [String] = []
        for offset in stride(from: 0, to: bytes.count, by: 4096) {
            lines.append(bytes.subdata(in: offset..<min(offset + 4096, bytes.count)))
            while let line = lines.nextLine(final: false) { parsed.append(line) }
        }
        #expect(lines.scannedByteCount == bytes.count)
        #expect(parsed.count == 2)
        #expect(parsed[0].utf8.count == payload.count + 6)
    }

    @Test func longLineInSmallChunksIsParsedInLinearTime() async throws {
        // 8 MiB in 16 KiB chunks. A rescan from byte 0 for each chunk is
        // quadratic and takes far longer than the time limit.
        let payload = String(repeating: "A", count: 8 * 1024 * 1024)
        let bytes = Data("event: big\ndata: \(payload)\n\n".utf8)
        var chunks: [Data] = []
        var index = 0
        while index < bytes.count {
            chunks.append(bytes.subdata(in: index..<min(index + 16_384, bytes.count)))
            index += 16_384
        }
        let clock = ContinuousClock()
        let start = clock.now
        let parsed = try await events(chunks)
        #expect(clock.now - start < .seconds(20))
        #expect(parsed.count == 1)
        #expect(parsed.first?.event == "big")
        #expect(parsed.first?.data.utf8.count == payload.utf8.count)
    }

    @Test func crlfSplitAcrossChunksIsOneLineEnd() async throws {
        let parsed = try await events([Data("event: x\r".utf8), Data("\ndata: y\r\n\r\n".utf8)])
        #expect(parsed.count == 1)
        #expect(parsed.first?.event == "x")
        #expect(parsed.first?.data == "y")

        var lines = SseLineBuffer()
        let first = Data("data: a\r".utf8)
        let second = Data("\ndata: b\r\n\r\n".utf8)
        lines.append(first)
        #expect(lines.nextLine(final: false) == "data: a")
        lines.append(second)
        while lines.nextLine(final: false) != nil {}
        #expect(lines.scannedByteCount == first.count + second.count)
    }

    @Test func lineEndingsAndTrailingDataAreHandled() async throws {
        let parsed = try await events([Data("data: a\rdata: b\n\ndata: c\r\n\r\n: comment\ndata: tail".utf8)])
        #expect(parsed.map(\.data) == ["a\nb", "c", "tail"])
    }

    @Test func trailingCarriageReturnEndsTheStream() async throws {
        let parsed = try await events([Data("data: a\r\r".utf8)])
        #expect(parsed.map(\.data) == ["a"])
    }
}
