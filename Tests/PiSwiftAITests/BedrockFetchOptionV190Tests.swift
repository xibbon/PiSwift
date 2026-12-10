import Foundation
import Testing
@testable import PiSwiftAI

private actor BedrockCustomClient: ProviderHTTPClient {
    private(set) var calls = 0

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        calls += 1
        return ProviderHTTPResponse(statusCode: 401, body: Data("upstream rejected request".utf8))
    }
}

extension ApiRegistryTests {
    // v1.9.0 fetch-option.test.ts:207, "rejects a custom fetch for Amazon Bedrock" (#12746).
    @Test("rejects a custom fetch for Amazon Bedrock", .timeLimit(.minutes(1)))
    func bedrockRejectsCustomFetch() async throws {
        try await codexRequestLock.withLock {
            let host = "bedrock-fetch-option.invalid"
            let env = ["AWS_BEDROCK_SKIP_AUTH": "1", "NO_PROXY": host]
            let model = Model(id: "anthropic.claude-test", name: "Test Model", api: .bedrockConverseStream,
                provider: "test-provider", baseUrl: "https://\(host)", reasoning: true, input: [.text],
                cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
                contextWindow: 10_000, maxTokens: 1_000)
            let context = Context(messages: [.user(UserMessage(content: .text("hello"), timestamp: 1))])
            let transcript = normalizeContext(context)
            let custom = BedrockCustomClient()
            let fallbackCalls = LockedState(0)
            MockURLProtocol.allowedHosts.withLock { $0 = [host] }
            MockURLProtocol.requestHandler.withLock { handler in
                handler = { _ in
                    fallbackCalls.withLock { $0 += 1 }
                    throw URLError(.cannotConnectToHost)
                }
            }
            #expect(URLProtocol.registerClass(MockURLProtocol.self))
            defer {
                URLProtocol.unregisterClass(MockURLProtocol.self)
                MockURLProtocol.requestHandler.withLock { $0 = nil }
                MockURLProtocol.allowedHosts.withLock { $0 = [] }
            }

            ensureBuiltInProviders()
            let provider = try #require(getApiProvider(model.api))
            let text = "Custom fetch is not supported by the Amazon Bedrock adapter"
            for reason in [StopReason.error, .aborted] {
                let signal = CancellationToken()
                if reason == .aborted { signal.cancel() }
                let full = StreamOptions(env: env, signal: signal, httpClient: custom, maxRetries: 0)
                let simple = SimpleStreamOptions(env: env, signal: signal, httpClient: custom, maxRetries: 0)
                var thinking = simple
                thinking.reasoning = .high
                let streams = [
                    try streamSimple(model: model, context: context, options: simple),
                    try streamSimple(model: model, context: transcript, options: thinking),
                    try stream(model: model, context: context, options: full),
                    provider.streamSimple(model, transcript, simple),
                    provider.stream(model, transcript, full),
                    streamBedrock(model: model, context: transcript,
                        options: BedrockOptions(env: env, signal: signal, httpClient: custom)),
                ]
                let results = [
                    try await completeSimple(model: model, context: context, options: simple),
                    try await complete(model: model, context: context, options: full),
                ]
                signal.cancel()
                for result in results {
                    #expect(result.stopReason == reason)
                    #expect(result.errorMessage == text)
                }
                for events in streams {
                    var iterator = events.makeAsyncIterator()
                    guard case .error(let eventReason, let message) = await iterator.next() else {
                        Issue.record("Expected an error as the first Bedrock event")
                        continue
                    }
                    #expect(eventReason == reason)
                    #expect(message.stopReason == reason)
                    #expect(message.errorMessage == text)
                    #expect(await iterator.next() == nil)
                    let result = await events.result()
                    #expect(result.stopReason == reason)
                    #expect(result.errorMessage == text)
                }
            }
            #expect(await custom.calls == 0)
            #expect(fallbackCalls.withLock { $0 } == 0)
        }
    }
}
