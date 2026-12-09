import Foundation
import Testing
import PiSwiftAI
@testable import PiSwiftAgent

private final class SignedThinkingURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = #"""
            data: {"type":"start"}

            data: {"type":"thinking_start","contentIndex":0}

            data: {"type":"thinking_end","contentIndex":0,"contentSignature":"[{\"type\":\"reasoning.text\", \"index\":0,\"text\":\"\",\"signature\":\"S0\"}]"}

            data: {"type":"done","reason":"stop","usage":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"totalTokens":0,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}}}


            """#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Test func proxyPreservesReasoningSignatureThroughReplay() async throws {
    let model = getModel(provider: .openai, modelId: "gpt-4o-mini")
    let signature = #"[{"type":"reasoning.text", "index":0,"text":"","signature":"S0"}]"#
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SignedThinkingURLProtocol.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let options = ProxyStreamOptions(authToken: "test", proxyUrl: "https://proxy.invalid")
    let result = await streamProxy(model: model, context: normalizeContext(Context(messages: [])), options: options,
                                   session: session).result()
    #expect(result.stopReason == .stop)
    guard case .thinking(let thinking) = result.content.first else {
        Issue.record("Missing thinking block")
        return
    }
    #expect(thinking.thinkingSignature == signature)
    let context = normalizeContext(Context(messages: [.assistant(result)]))
    let data = try encodeProxyRequestPayload(model: model, context: context, options: options)
    let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let replay = try #require(payload["context"] as? [String: Any])
    let messages = try #require(replay["messages"] as? [[String: Any]])
    let content = try #require(messages.first?["content"] as? [[String: Any]])
    #expect(content.first?["thinkingSignature"] as? String == signature)
}

@Test func proxyRequestPayloadPreservesStreamOptionSubset() throws {
    let model = Model(
        id: "gpt-test",
        name: "GPT Test",
        api: .openAIResponses,
        provider: KnownProvider.openai.rawValue,
        baseUrl: "https://api.openai.com/v1",
        reasoning: true,
        input: [.text],
        cost: ModelCost(input: 1, output: 2, cacheRead: 0.1, cacheWrite: 0.2),
        contextWindow: 128_000,
        maxTokens: 16_384
    )
    let context = Context(
        systemPrompt: "system",
        messages: [.user(UserMessage(content: .text("hello")))],
        tools: nil
    )
    let options = ProxyStreamOptions(
        temperature: 0.2,
        maxTokens: 100,
        reasoning: .high,
        authToken: "proxy-token",
        proxyUrl: "https://proxy.example",
        sessionId: "session-123",
        transport: .websocketCached,
        cacheRetention: .long,
        thinkingBudgets: [.low: 1024, .high: 8192],
        maxRetryDelayMs: 12_000,
        headers: ["X-Test": "yes"],
        metadata: ["traceId": AnyCodable("trace-1")]
    )

    let data = try encodeProxyRequestPayload(model: model, context: normalizeContext(context), options: options)
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let encodedOptions = try #require(json["options"] as? [String: Any])

    #expect(encodedOptions["temperature"] as? Double == 0.2)
    #expect(encodedOptions["maxTokens"] as? Int == 100)
    #expect(encodedOptions["reasoning"] as? String == "high")
    #expect(encodedOptions["sessionId"] as? String == "session-123")
    #expect(encodedOptions["transport"] as? String == "websocket-cached")
    #expect(encodedOptions["cacheRetention"] as? String == "long")
    #expect(encodedOptions["maxRetryDelayMs"] as? Int == 12_000)
    #expect((encodedOptions["headers"] as? [String: String])?["X-Test"] == "yes")
    #expect((encodedOptions["metadata"] as? [String: String])?["traceId"] == "trace-1")

    let budgets = try #require(encodedOptions["thinkingBudgets"] as? [String: Int])
    #expect(budgets["low"] == 1024)
    #expect(budgets["high"] == 8192)
}

@Test func proxyRequestCarriesSystemTranscript() throws {
    let model = getModel(provider: .openai, modelId: "gpt-4o-mini")
    let context = normalizeContext(Context(systemPrompt: "rules", messages: [.user(UserMessage(content: .text("hello")))]))
    let data = try encodeProxyRequestPayload(model: model, context: context,
                                             options: ProxyStreamOptions(authToken: "token", proxyUrl: "https://example.invalid"))
    let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let encoded = try #require(payload["context"] as? [String: Any])
    let messages = try #require(encoded["messages"] as? [[String: Any]])
    #expect(messages.map { $0["role"] as? String } == ["system", "user"])
    #expect(messages[0]["content"] as? String == "rules")
    #expect(encoded["systemPrompt"] == nil)
    #expect(encoded["tools"] == nil)
}
