import Foundation
import Testing
@testable import PiSwiftAI

private actor Reasoning170Client: ProviderHTTPClient {
    let frames: Data
    let failAfterBody: Bool
    private var captured: URLRequest?

    init(frames: Data, failAfterBody: Bool = false) {
        self.frames = frames
        self.failAfterBody = failAfterBody
    }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        captured = request
        if failAfterBody {
            return ProviderHTTPResponse(statusCode: 200, body: AsyncThrowingStream { continuation in
                continuation.yield(frames)
                continuation.finish(throwing: Reasoning170Error.interrupted)
            })
        }
        return ProviderHTTPResponse(statusCode: 200, body: frames)
    }

    func request() -> URLRequest? { captured }
}

private enum Reasoning170Error: Error { case interrupted }

private func reasoning170Model(id: String = "model-1", provider: String = "openrouter") -> Model {
    Model(id: id, name: id, api: .openAICompletions, provider: provider,
          baseUrl: "https://example.invalid/v1", reasoning: true, input: [.text],
          cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
          contextWindow: 100_000, maxTokens: 8_000)
}

private func reasoning170Frame(_ delta: [String: Any], finish: String? = nil) throws -> Data {
    let chunk: [String: Any] = [
        "id": "chatcmpl-test", "created": 0, "model": "model-1", "object": "chat.completion.chunk",
        "choices": [["index": 0, "delta": delta, "finish_reason": finish as Any? ?? NSNull()]],
    ]
    return Data("data: ".utf8) + (try JSONSerialization.data(withJSONObject: chunk)) + Data("\n\n".utf8)
}

private func reasoning170Message(
    model: Model = reasoning170Model(), content: [ContentBlock]
) -> AssistantMessage {
    AssistantMessage(content: content, api: model.api, provider: model.provider, model: model.id,
        usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0), stopReason: .stop)
}

private func reasoning170Thinking(_ message: AssistantMessage) throws -> ThinkingContent {
    try #require(message.content.compactMap { block -> ThinkingContent? in
        if case .thinking(let thinking) = block { return thinking }
        return nil
    }.first)
}

private func reasoning170Replay(_ message: AssistantMessage, model: Model = reasoning170Model()) async throws -> [String: Any] {
    let client = Reasoning170Client(frames: try reasoning170Frame([:], finish: "stop"))
    _ = await streamOpenAICompletions(model: model,
        context: normalizeContext(Context(messages: [.assistant(message), .user(UserMessage(content: .text("continue")))])),
        options: OpenAICompletionsOptions(apiKey: "test", httpClient: client)).result()
    let request = try #require(await client.request())
    let data = try #require(request.httpBody)
    let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let messages = try #require(body["messages"] as? [[String: Any]])
    return try #require(messages.first { $0["role"] as? String == "assistant" })
}

@Test func reasoning170CodecAcceptsOldAndNewFormats() throws {
    for field in openAICompletionsReasoningFields {
        #expect(decodeThinkingSignature(field) == .field(field))
        #expect(encodeThinkingSignature(.field(field)) == field)
    }
    let detail = ["type": AnyCodable("reasoning.text"), "text": AnyCodable("hello"), "signature": AnyCodable("sig")]
    let details = CompletionsThinkingSignature.details([detail])
    #expect(decodeThinkingSignature(encodeThinkingSignature(details)) == details)
    #expect(encodeThinkingSignature(.opaque(field: "reasoning_content", value: "a\"b")) ==
        #"{"field":"reasoning_content","reasoning_opaque":"a\"b"}"#)
    #expect(encodeThinkingSignature(.opaque(field: nil, value: "blob")) == #"{"reasoning_opaque":"blob"}"#)
    #expect(decodeThinkingSignature(#"{"reasoning_opaque":"blob"}"#) == .opaque(field: nil, value: "blob"))
    // An older encrypted tool signature is distinct from a thinking signature.
    #expect(decodeThinkingSignature(#"{"type":"reasoning.encrypted","id":"x","data":"blob"}"#) == nil)
}

@Test func reasoning170CodecRejectsMalformedData() {
    for signature in ["", "other", " null", "[]", "[{}]", "[", "{}", #"{"reasoning_opaque":""}"#,
                      #"{"field":null,"reasoning_opaque":"blob"}"#,
                      #"{"field":"other","reasoning_opaque":"blob"}"#,
                      #"{"reasoning_opaque":42}"#] {
        #expect(decodeThinkingSignature(signature) == nil)
    }
    #expect(decodeThinkingSignature(#"[{"type":"reasoning.text","text":"x","index":true}]"#) == nil)
    #expect(decodeThinkingSignature(#"[{"type":"reasoning.text","text":"x","signature":42}]"#) == nil)
    #expect(decodeThinkingSignature(#"[{"type":"reasoning.encrypted","data":"x","format":null}]"#) == nil)
    #expect(decodeLegacyToolCallReasoningDetail(#"{"type":"reasoning.encrypted","data":"x"}"#) == nil)
    #expect(decodeLegacyToolCallReasoningDetail(#"{"type":"reasoning.encrypted","id":"x","data":""}"#) == nil)
}

@Test func reasoning170MergesDeltasAndPreservesMetadata() {
    var details: [[String: AnyCodable]] = []
    appendOpenAIReasoningDetail(["type": AnyCodable("reasoning.text"), "text": AnyCodable("one"), "index": AnyCodable(0)], to: &details)
    appendOpenAIReasoningDetail(["type": AnyCodable("reasoning.text"), "text": AnyCodable(" two"), "signature": AnyCodable("sig"), "id": AnyCodable("id")], to: &details)
    appendOpenAIReasoningDetail(["type": AnyCodable("reasoning.summary"), "summary": AnyCodable("a")], to: &details)
    appendOpenAIReasoningDetail(["type": AnyCodable("reasoning.summary"), "summary": AnyCodable("b"), "format": AnyCodable("format")], to: &details)
    appendOpenAIReasoningDetail(["type": AnyCodable("reasoning.encrypted"), "data": AnyCodable("x")], to: &details)
    appendOpenAIReasoningDetail(["type": AnyCodable("reasoning.encrypted"), "data": AnyCodable("y")], to: &details)
    #expect(details.count == 4)
    #expect(details[0]["text"] == AnyCodable("one two"))
    #expect(details[0]["signature"] == AnyCodable("sig"))
    #expect(details[0]["id"] == AnyCodable("id"))
    #expect(details[1]["summary"] == AnyCodable("ab"))
    #expect(details[1]["format"] == AnyCodable("format"))
}

@Test(.timeLimit(.minutes(1))) func reasoning170StreamStoresLatestOpaqueWithField() async throws {
    let frames = try reasoning170Frame(["reasoning": "first", "reasoning_opaque": "state-1"])
        + reasoning170Frame(["reasoning": " second", "reasoning_opaque": "state-2"])
        + reasoning170Frame(["content": "answer"], finish: "stop")
    let client = Reasoning170Client(frames: frames)
    let result = await streamOpenAICompletions(model: reasoning170Model(), context: normalizeContext(Context(messages: [])),
        options: OpenAICompletionsOptions(apiKey: "test", httpClient: client)).result()
    #expect(result.stopReason == .stop)
    let thinking = try reasoning170Thinking(result)
    #expect(thinking.thinking == "first second")
    #expect(decodeThinkingSignature(thinking.thinkingSignature) == .opaque(field: "reasoning", value: "state-2"))
    let replay = try await reasoning170Replay(result)
    #expect(replay["reasoning"] as? String == "first second")
    #expect(replay["reasoning_opaque"] as? String == "state-2")
}

// openai-completions-reasoning-opaque.test.ts: reads reasoning_text and reasoning_opaque from the same chunk.
@Test(.timeLimit(.minutes(1))) func reasoning170ReplaysTextAndOpaqueFromSameChunk() async throws {
    let frames = try reasoning170Frame(["reasoning_text": "Plan.", "reasoning_opaque": "opaque-1"])
        + reasoning170Frame(["content": "Done."], finish: "stop")
    let result = await streamOpenAICompletions(model: reasoning170Model(),
        context: normalizeContext(Context(messages: [])),
        options: OpenAICompletionsOptions(apiKey: "test", httpClient: Reasoning170Client(frames: frames))).result()
    #expect(try reasoning170Thinking(result).thinkingSignature ==
        #"{"field":"reasoning_text","reasoning_opaque":"opaque-1"}"#)
    let replay = try await reasoning170Replay(result)
    #expect(replay["reasoning_text"] as? String == "Plan.")
    #expect(replay["reasoning_opaque"] as? String == "opaque-1")
}

// openai-completions-reasoning-opaque.test.ts: replays reasoning_opaque with reasoning_text it streamed after.
@Test(.timeLimit(.minutes(1))) func reasoning170ReplaysOpaqueAfterTextChunk() async throws {
    let frames = try reasoning170Frame(["reasoning_text": "Plan."])
        + reasoning170Frame(["reasoning_opaque": "opaque-1"])
        + reasoning170Frame(["content": "Done."], finish: "stop")
    let result = await streamOpenAICompletions(model: reasoning170Model(),
        context: normalizeContext(Context(messages: [])),
        options: OpenAICompletionsOptions(apiKey: "test", httpClient: Reasoning170Client(frames: frames))).result()
    let replay = try await reasoning170Replay(result)
    #expect(replay["reasoning_text"] as? String == "Plan.")
    #expect(replay["reasoning_opaque"] as? String == "opaque-1")
}

// openai-completions-reasoning-opaque.test.ts: replays reasoning_details instead of reasoning_opaque.
@Test(.timeLimit(.minutes(1))) func reasoning170StreamPrefersSignedDetailsOverOpaque() async throws {
    let detail: [String: Any] = ["type": "reasoning.encrypted", "id": "call", "data": "signed"]
    let frames = try reasoning170Frame(["reasoning_text": "Plan.", "reasoning_opaque": "opaque-1",
                                        "reasoning_details": [detail]])
        + reasoning170Frame(["content": "Done."], finish: "stop")
    let result = await streamOpenAICompletions(model: reasoning170Model(),
        context: normalizeContext(Context(messages: [])),
        options: OpenAICompletionsOptions(apiKey: "test", httpClient: Reasoning170Client(frames: frames))).result()
    let replay = try await reasoning170Replay(result)
    #expect((replay["reasoning_details"] as? [[String: Any]])?.first?["data"] as? String == "signed")
    #expect(replay["reasoning_opaque"] == nil)
    #expect(replay["reasoning_text"] == nil)
}

@Test(.timeLimit(.minutes(1))) func reasoning170OpaqueOnlyAndErrorKeepSignature() async throws {
    let client = Reasoning170Client(frames: try reasoning170Frame(["reasoning_opaque": "state-only"]), failAfterBody: true)
    let result = await streamOpenAICompletions(model: reasoning170Model(), context: normalizeContext(Context(messages: [])),
        options: OpenAICompletionsOptions(apiKey: "test", httpClient: client)).result()
    #expect(result.stopReason == .error)
    #expect(decodeThinkingSignature(try reasoning170Thinking(result).thinkingSignature) == .opaque(field: nil, value: "state-only"))
    // An assistant with no answer or tool call is omitted from the next request.
    let message = reasoning170Message(content: result.content + [.text(TextContent(text: "answer"))])
    let replay = try await reasoning170Replay(message)
    #expect(replay["reasoning_opaque"] as? String == "state-only")
    #expect(replay["reasoning"] == nil)
}

@Test(.timeLimit(.minutes(1))) func reasoning170ReplayPrecedenceAndSameModel() async throws {
    let details = #"[{"type":"reasoning.encrypted","id":"d","data":"details"}]"#
    let legacy = #"{"type":"reasoning.encrypted","id":"l","data":"legacy"}"#
    let content: [ContentBlock] = [
        .thinking(ThinkingContent(thinking: "first", thinkingSignature: "reasoning_text")),
        .thinking(ThinkingContent(thinking: "second", thinkingSignature: #"{"field":"reasoning","reasoning_opaque":"old"}"#)),
        .thinking(ThinkingContent(thinking: "third", thinkingSignature: #"{"field":"reasoning_content","reasoning_opaque":"new"}"#)),
        .text(TextContent(text: "answer")),
        .toolCall(ToolCall(id: "call", name: "read", arguments: [:], thoughtSignature: legacy)),
    ]
    let message = reasoning170Message(content: content)
    let withLegacy = try await reasoning170Replay(message)
    #expect((withLegacy["reasoning_details"] as? [[String: Any]])?.first?["data"] as? String == "legacy")
    #expect(withLegacy["reasoning_opaque"] == nil)
    let signed = reasoning170Message(content: [.thinking(ThinkingContent(thinking: "signed", thinkingSignature: details))] + content)
    let withDetails = try await reasoning170Replay(signed)
    #expect((withDetails["reasoning_details"] as? [[String: Any]])?.first?["data"] as? String == "details")
    let withoutDetails = reasoning170Message(content: Array(content.dropLast()))
    let withOpaque = try await reasoning170Replay(withoutDetails)
    #expect(withOpaque["reasoning_opaque"] as? String == "new")
    #expect(withOpaque["reasoning_content"] as? String == "first\nsecond\nthird")
    let changedModel = try await reasoning170Replay(withoutDetails, model: reasoning170Model(id: "model-2"))
    #expect(changedModel["reasoning_opaque"] == nil)
    #expect(changedModel["reasoning_content"] == nil)
}
