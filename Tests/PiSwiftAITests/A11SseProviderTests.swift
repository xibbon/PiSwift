import Foundation
import Testing
@testable import PiSwiftAI

private func a11Body(_ bytes: Data, chunkSize: Int) -> AsyncThrowingStream<Data, Error> {
    AsyncThrowingStream { continuation in
        for offset in stride(from: 0, to: bytes.count, by: chunkSize) {
            continuation.yield(bytes.subdata(in: offset..<min(offset + chunkSize, bytes.count)))
        }
        continuation.finish()
    }
}

@Suite("A11 shared SSE providers", .timeLimit(.minutes(1)))
struct A11SseProviderTests {
    @Test func mistralParsesSplitTerminatorsAndStopsAtDone() async throws {
        let wire = Data("\u{FEFF}: keepalive\r\nevent: message\r\ndata: {\"choices\":\r\ndata: []}\r\n\r\ndata: [DONE]\r\n\r\ndata: invalid\r\n\r\n".utf8)
        // A BOM is data in the first comment line only; the JSON frame must still parse.
        var parsed: [[String: AnyCodable]] = []
        for try await event in parseMistralSseStream(body: a11Body(wire, chunkSize: 1)) {
            parsed.append(event)
        }
        #expect(parsed.count == 1)
        #expect(parsed[0]["choices"]?.value is [Any])
    }

    @Test func mistralInvalidEventKeepsExactErrorText() async {
        do {
            for try await _ in parseMistralSseStream(body: a11Body(Data("data: {\"bad\":true}\n\n".utf8), chunkSize: 2)) {}
            Issue.record("Expected a Mistral event error")
        } catch {
            #expect(error.localizedDescription == "Invalid Mistral streaming event")
        }
    }

    @Test func mistralParsesOneMiBFrameInFourKiBChunks() async throws {
        let padding = String(repeating: "a", count: 1 * 1024 * 1024)
        let wire = Data("data: {\"choices\":[],\"pad\":\"\(padding)\"}\n\ndata: [DONE]\n\n".utf8)
        var count = 0
        for try await event in parseMistralSseStream(body: a11Body(wire, chunkSize: 4096)) {
            #expect(event["pad"]?.value as? String == padding)
            count += 1
        }
        #expect(count == 1)
    }

    @Test func codexParsesSplitTerminatorsAndStopsAtTerminal() async throws {
        let wire = Data(": keepalive\r\nevent: message\r\ndata: {\"type\":\r\ndata: \"response.completed\"}\r\n\r\ndata: invalid\r\n\r\n".utf8)
        var parsed: [CodexRawEvent] = []
        for try await event in parseCodexSseStream(body: a11Body(wire, chunkSize: 1)) {
            parsed.append(event)
        }
        #expect(parsed.count == 1)
        #expect(parsed[0]["type"] as? String == "response.completed")
    }

    @Test func codexInvalidJSONKeepsProtocolTag() async {
        do {
            for try await _ in parseCodexSseStream(body: a11Body(Data("data: {bad}\n\n".utf8), chunkSize: 2)) {}
            Issue.record("Expected a Codex JSON error")
        } catch {
            #expect(error.localizedDescription.hasPrefix("Invalid Codex SSE JSON:"))
        }
    }

    @Test func codexParsesOneMiBFrameInFourKiBChunks() async throws {
        let padding = String(repeating: "b", count: 1 * 1024 * 1024)
        let wire = Data("data: {\"type\":\"response.completed\",\"pad\":\"\(padding)\"}\n\n".utf8)
        var count = 0
        for try await event in parseCodexSseStream(body: a11Body(wire, chunkSize: 4096)) {
            #expect(event["pad"] as? String == padding)
            count += 1
        }
        #expect(count == 1)
    }

    @Test func stopReasonTextMatchesUpstream() {
        #expect(mapMistralStopReason("error").errorMessage == "Provider stopped with: error")
        #expect(mapAnthropicStopReason("new_reason").errorMessage == "Unhandled stop reason: new_reason")
        #expect(mapCodexStopReason("new_status").errorMessage == "Unhandled stop reason: new_status")
    }
}
