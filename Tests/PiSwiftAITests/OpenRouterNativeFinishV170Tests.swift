import Foundation
import Testing
@testable import PiSwiftAI

private struct NativeFinishClient: ProviderHTTPClient {
    let frames: [Data]

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        let body = frames.reduce(Data()) { partial, frame in
            partial + Data("data: ".utf8) + frame + Data("\n\n".utf8)
        } + Data("data: [DONE]\n\n".utf8)
        return ProviderHTTPResponse(statusCode: 200, body: body)
    }
}

private func nativeFinishFrame(
    delta: [String: Any] = [:],
    finishReason: String? = nil,
    nativeReason: Any? = nil
) throws -> Data {
    var choice: [String: Any] = [
        "index": 0,
        "delta": delta,
        "finish_reason": finishReason as Any? ?? NSNull(),
    ]
    if let nativeReason { choice["native_finish_reason"] = nativeReason }
    return try JSONSerialization.data(withJSONObject: [
        "id": "native-finish-test", "object": "chat.completion.chunk", "created": 0,
        "model": "test", "choices": [choice],
    ])
}

private func nativeFinishModel(openRouter: Bool = true) -> Model {
    Model(
        id: "test", name: "test", api: .openAICompletions,
        provider: openRouter ? "openrouter" : "openai",
        baseUrl: openRouter ? "https://openrouter.ai/api/v1" : "https://api.openai.com/v1",
        reasoning: true, input: [.text],
        cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
        contextWindow: 128_000, maxTokens: 4_096
    )
}

private func nativeFinishResult(
    _ frames: [Data], openRouter: Bool = true
) async -> AssistantMessage {
    await streamOpenAICompletions(
        model: nativeFinishModel(openRouter: openRouter),
        context: normalizeContext(Context(messages: [])),
        options: OpenAICompletionsOptions(apiKey: "test", httpClient: NativeFinishClient(frames: frames))
    ).result()
}

@Test func openRouterReadsOnlyNonemptyStringNativeReasons() {
    #expect(readOpenRouterNativeFinishReason(["native_finish_reason": "STOP"]) == "STOP")
    #expect(readOpenRouterNativeFinishReason(["native_finish_reason": ""]) == nil)
    #expect(readOpenRouterNativeFinishReason(["native_finish_reason": 3]) == nil)
    #expect(readOpenRouterNativeFinishReason([:]) == nil)
}

// openai-completions-raw-stop-reason.test.ts: preserves raw finish reasons for provider error stops.
@Test func completions170PreservesProviderErrorStop() async throws {
    let message = await nativeFinishResult([
        try nativeFinishFrame(finishReason: "content_filter"),
    ], openRouter: false)
    #expect(message.stopReason == .error)
    #expect(message.rawStopReason == "content_filter")
    #expect(message.errorMessage == "Provider finish_reason: content_filter")
    #expect(!isRetryableAssistantError(message))
}

// openai-completions-raw-stop-reason.test.ts: retries a stream that ends with finish_reason error.
@Test func completions170RetriesErrorFinish() async throws {
    let message = await nativeFinishResult([
        try nativeFinishFrame(finishReason: "error"),
    ], openRouter: false)
    #expect(message.stopReason == .error)
    #expect(message.rawStopReason == "error")
    #expect(message.errorMessage == "Provider finish_reason: error")
    #expect(isRetryableAssistantError(message))
}

@Test func openRouterKeepsNativeFailureWhenTextIsVisible() async throws {
    let message = await nativeFinishResult([
        try nativeFinishFrame(delta: ["content": "Done."]),
        try nativeFinishFrame(finishReason: "stop", nativeReason: "MALFORMED_RESPONSE"),
    ])
    #expect(message.stopReason == .stop)
    #expect(message.rawStopReason == "stop.MALFORMED_RESPONSE")
    #expect(message.errorMessage == nil)
}

@Test(arguments: ["\u{FEFF}", "\u{0085}"]) func openRouterUsesWireWhitespaceForMalformedResponse(_ text: String) async throws {
    let message = await nativeFinishResult([
        try nativeFinishFrame(delta: ["content": text]),
        try nativeFinishFrame(finishReason: "stop", nativeReason: "MALFORMED_RESPONSE"),
    ])
    #expect(message.stopReason == (text == "\u{FEFF}" ? .error : .stop))
}

@Test func openRouterKeepsMalformedStopWithToolCall() async throws {
    let message = await nativeFinishResult([
        try nativeFinishFrame(delta: ["tool_calls": [[
            "index": 0, "id": "call", "type": "function", "function": ["name": "read", "arguments": "{}"],
        ]]]),
        try nativeFinishFrame(finishReason: "stop", nativeReason: "MALFORMED_RESPONSE"),
    ])
    #expect(message.stopReason == .stop)
    #expect(message.rawStopReason == "stop.MALFORMED_RESPONSE")
    #expect(message.errorMessage == nil)
}

// v1.8.0 openai-completions-raw-stop-reason.test.ts:125, retries a stop after reasoning only when the native reason is MALFORMED_RESPONSE.
@Test func openRouterRetriesReasoningOnlyMalformedResponse() async throws {
    let message = await nativeFinishResult([
        try nativeFinishFrame(delta: ["reasoning": "Let me think."]),
        try nativeFinishFrame(finishReason: "stop", nativeReason: "MALFORMED_RESPONSE"),
    ])
    #expect(message.stopReason == .error)
    #expect(message.rawStopReason == "stop.MALFORMED_RESPONSE")
    #expect(message.errorMessage == "OpenRouter returned an empty response (native_finish_reason: MALFORMED_RESPONSE)")
    #expect(isRetryableAssistantError(message))
}

// v1.8.0 openai-completions-raw-stop-reason.test.ts:144, matches MALFORMED_RESPONSE case-insensitively on whitespace-only stops.
@Test func openRouterRetriesWhitespaceOnlyMalformedResponse() async throws {
    let message = await nativeFinishResult([
        try nativeFinishFrame(delta: ["content": "  "]),
        try nativeFinishFrame(finishReason: "stop", nativeReason: "malformed_response"),
    ])
    #expect(message.stopReason == .error)
    #expect(message.rawStopReason == "stop.malformed_response")
    #expect(message.errorMessage == "OpenRouter returned an empty response (native_finish_reason: malformed_response)")
    #expect(isRetryableAssistantError(message))
}

// v1.8.0 openai-completions-raw-stop-reason.test.ts:159, keeps an empty stop with native_finish_reason %s as stop.
@Test(arguments: [
    "end_turn", "OTHER", "SAFETY", "insufficient_system_resource", "stop",
    "END_TURN", "stop_sequence", "eos", "complete", "completed",
    "pause_turn", "compaction", "end_of_stream",
])
func openRouterKeepsOtherEmptyStops(_ nativeReason: String) async throws {
    let message = await nativeFinishResult([
        try nativeFinishFrame(finishReason: "stop", nativeReason: nativeReason),
    ])
    #expect(message.stopReason == .stop)
    #expect(message.errorMessage == nil)
    #expect(message.rawStopReason == (nativeReason == "stop" ? "stop" : "stop.\(nativeReason)"))
}

@Test func openRouterRecordsToolUseNativeReason() async throws {
    let message = await nativeFinishResult([
        try nativeFinishFrame(delta: ["tool_calls": [[
            "index": 0, "id": "call_1", "type": "function",
            "function": ["name": "read", "arguments": "{}"],
        ]]]),
        try nativeFinishFrame(finishReason: "tool_calls", nativeReason: "STOP"),
    ])
    #expect(message.stopReason == .toolUse)
    #expect(message.rawStopReason == "tool_calls.STOP")
}

@Test func openRouterKeepsNativeReasonAcrossTrailingChunk() async throws {
    let message = await nativeFinishResult([
        try nativeFinishFrame(finishReason: "content_filter", nativeReason: "MALFORMED_FUNCTION_CALL"),
        try nativeFinishFrame(finishReason: "content_filter"),
    ])
    #expect(message.stopReason == .error)
    #expect(message.rawStopReason == "content_filter.MALFORMED_FUNCTION_CALL")
    #expect(message.errorMessage == "Provider finish_reason: content_filter (native_finish_reason: MALFORMED_FUNCTION_CALL)")
}

@Test func openRouterAppendsNativeReasonToRetryableError() async throws {
    let message = await nativeFinishResult([
        try nativeFinishFrame(finishReason: "error", nativeReason: "MALFORMED_FUNCTION_CALL"),
    ])
    #expect(message.stopReason == .error)
    #expect(message.rawStopReason == "error.MALFORMED_FUNCTION_CALL")
    #expect(message.errorMessage == "Provider finish_reason: error (native_finish_reason: MALFORMED_FUNCTION_CALL)")
    #expect(isRetryableAssistantError(message))
}

@Test func nonOpenRouterIgnoresNativeReason() async throws {
    let message = await nativeFinishResult([
        try nativeFinishFrame(finishReason: "stop", nativeReason: "MALFORMED_RESPONSE"),
    ], openRouter: false)
    #expect(message.stopReason == .stop)
    #expect(message.rawStopReason == "stop")
    #expect(message.errorMessage == nil)
}

@Test func openRouterDoesNotRepeatMatchingNativeReason() async throws {
    let message = await nativeFinishResult([
        try nativeFinishFrame(finishReason: "stop", nativeReason: "stop"),
    ])
    #expect(message.stopReason == .stop)
    #expect(message.rawStopReason == "stop")
}

@Test func openRouterIgnoresNonStringNativeReason() async throws {
    let message = await nativeFinishResult([
        try nativeFinishFrame(finishReason: "stop", nativeReason: 7),
    ])
    #expect(message.stopReason == .stop)
    #expect(message.rawStopReason == "stop")
}
