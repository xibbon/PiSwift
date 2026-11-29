import Foundation
import Testing
@testable import PiSwiftAI

@Test(arguments: [(false, true), (true, true), (false, false)])
func r1OAuthSystemBlocks(cacheEnabled: Bool, hasSystem: Bool) throws {
    var request: [String: Any] = ["messages": []]
    if hasSystem { request["system"] = "Summarize this branch" }
    let body = try JSONSerialization.data(withJSONObject: request)
    let result = try #require(injectAnthropicRequestBody(body: body, ttl: nil, metadataUserId: nil,
        cacheEnabled: cacheEnabled, isOAuthToken: true))
    let payload = try #require(JSONSerialization.jsonObject(with: result) as? [String: Any])
    let blocks = try #require(payload["system"] as? [[String: Any]])
    #expect(blocks.count == (hasSystem ? 2 : 1))
    #expect(blocks[0]["text"] as? String == "You are Claude Code, Anthropic's official CLI for Claude.")
    if hasSystem, blocks.count > 1 {
        #expect(blocks[1]["text"] as? String == "Summarize this branch")
    }
    for block in blocks { #expect((block["cache_control"] != nil) == cacheEnabled) }
}

@Test(.timeLimit(.minutes(1)))
func r1SseStopsReadingAfterConsumerEnds() async throws {
    let terminated = LockedState(false)
    let extraBytes = LockedState(0)
    func makeEvents() -> AsyncThrowingStream<ServerSentEvent, Error> {
        let source = AsyncThrowingStream<UInt8, Error> { continuation in
            let producer = Task {
                for byte in Data("data: first\n\n".utf8) { continuation.yield(byte) }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                extraBytes.withLock { $0 += 1 }
                continuation.yield(UInt8(ascii: "x"))
            }
            continuation.onTermination = { _ in
                terminated.withLock { $0 = true }
                producer.cancel()
            }
        }
        return iterateSseEvents(bytes: source)
    }
    for try await event in makeEvents() {
        #expect(event.data == "first")
        break
    }
    try await Task.sleep(for: .milliseconds(250))
    #expect(terminated.withLock { $0 })
    #expect(extraBytes.withLock { $0 } == 0)
}
