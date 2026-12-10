import Foundation
import Testing
@testable import PiSwiftAI

let interactionsModel = Model(
    id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen", api: .googleInteractions,
    provider: "google-ai-ultra", baseUrl: "https://generativelanguage.googleapis.com/v1beta///",
    reasoning: true, input: [.text, .image], cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
    contextWindow: 1_048_576, maxTokens: 65_536, samplingParams: ["top_k": AnyCodable(13)],
    thinkingLevelMap: [.off: nil, .minimal: nil, .low: "low", .medium: "medium", .high: "high", .xhigh: "xhigh", .max: nil])
private let interactionsContext = normalizeContext(Context(messages: [.user(UserMessage(content: .text("Hi")))]))
private let interactionsHeaders: ProviderHeaders = ["aUtHoRiZaTiOn": "Bearer token"]

private struct InteractionsClient: ProviderHTTPClient {
    let response: ProviderHTTPResponse
    let lastRequest = LockedState<URLRequest?>(nil)

    init(body: AsyncThrowingStream<Data, Error>) {
        response = ProviderHTTPResponse(statusCode: 200, body: body)
    }

    init(_ events: [String] = [#"{"event_type":"interaction.completed","interaction":{"status":"completed"}}"#]) {
        // Leave the last frame unterminated to exercise the decoder's EOF flush.
        let frames = events.map { "event: interaction\ndata: " + $0 }.joined(separator: "\n\n")
        response = ProviderHTTPResponse(statusCode: 200, body: Data(frames.utf8))
    }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        lastRequest.withLock { $0 = request }
        return response
    }

    func requestBody() throws -> [String: Any] {
        let data = try #require(lastRequest.withLock { $0?.httpBody })
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

@Suite("Google Interactions provider")
struct GoogleInteractionsTests {
    @Test("turns thought, text and function_call steps into one message")
    func mixedSteps() async throws {
        let events = [
            #"{"event_type":"step.start","index":0,"step":{"type":"thought"}}"#,
            #"{"event_type":"step.delta","index":0,"delta":{"type":"thought_summary","content":{"type":"text","text":"Need the file."}}}"#,
            #"{"event_type":"step.delta","index":0,"delta":{"type":"thought_signature","signature":"c2ln"}}"#,
            #"{"event_type":"step.stop","index":0}"#,
            #"{"event_type":"step.start","index":8,"step":{"type":"model_output"}}"#,
            #"{"event_type":"step.delta","index":8,"delta":{"type":"text","text":"Reading it."}}"#,
            #"{"event_type":"step.stop","index":8}"#,
            #"{"event_type":"step.start","index":12,"step":{"type":"function_call","id":"call_1","name":"read_file","arguments":{}}}"#,
            #"{"event_type":"step.delta","index":12,"delta":{"type":"arguments_delta","arguments":"{\"path\":"}}"#,
            #"{"event_type":"step.delta","index":12,"delta":{"type":"arguments_delta","arguments":"\"a.py\"}"}}"#,
            #"{"event_type":"step.stop","index":12}"#,
            #"{"event_type":"interaction.other","extra":17}"#,
            #"{"event_type":"interaction.completed","interaction":{"status":"requires_action","id":"i_1","usage":{"total_tokens":184,"total_input_tokens":114,"total_cached_tokens":10,"total_output_tokens":26,"total_thought_tokens":44}}}"#,
            "[DONE]",
        ]
        let observed = LockedState<[String]>([])
        let response = streamGoogleInteractions(model: interactionsModel, context: interactionsContext,
            options: GoogleInteractionsOptions(httpClient: InteractionsClient(events), headers: interactionsHeaders,
                onProviderStreamEvent: { raw, _ in
                    let event = raw.value as? [String: Any]
                    if let type = event?["event_type"] as? String { observed.withLock { $0.append(type) } }
                }))
        var sequence: [String] = []
        for await event in response {
            switch event {
            case .start(let message):
                #expect(message.content.isEmpty && message.stopReason == .pending)
                sequence.append("start")
            case .thinkingStart(let i, _): sequence.append("thought \(i)")
            case .thinkingDelta(_, let delta, _): sequence.append(delta)
            case .thinkingEnd(_, let text, _): sequence.append(text)
            case .textStart(let i, _): sequence.append("text \(i)")
            case .textDelta(_, let delta, _): sequence.append(delta)
            case .textEnd(_, let text, _): sequence.append(text)
            case .toolCallStart(let i, _): sequence.append("call \(i)")
            case .toolCallDelta(_, let delta, _): sequence.append(delta)
            case .toolCallEnd(_, let call, _): sequence.append(call.id)
            case .done: sequence.append("done")
            case .error: sequence.append("error")
            }
        }
        #expect(sequence == ["start", "thought 0", "Need the file.", "Need the file.", "text 1",
            "Reading it.", "Reading it.", "call 2", #"{"path":"#, #""a.py"}"#, "call_1", "done"])
        let message = await response.result()
        #expect(message.stopReason == .toolUse && message.rawStopReason == "requires_action")
        #expect(message.responseId == "i_1")
        #expect(message.usage.input == 104 && message.usage.cacheRead == 10 && message.usage.cacheWrite == 0)
        #expect(message.usage.output == 70 && message.usage.reasoning == 44 && message.usage.totalTokens == 184)
        #expect(message.usage.cost.total == 0)
        #expect(observed.withLock { $0.count } == events.count - 1)
        #expect(observed.withLock { $0.contains("interaction.other") })
        try #require(message.content.count == 3)
        guard case .thinking(let thought) = message.content[0], case .text(let text) = message.content[1],
              case .toolCall(let call) = message.content[2] else { Issue.record("Unexpected blocks"); return }
        #expect(thought.thinking == "Need the file." && thought.thinkingSignature == "c2ln")
        #expect(text.text == "Reading it.")
        #expect(call.id == "call_1" && call.name == "read_file")
        #expect(call.arguments == ["path": AnyCodable("a.py")])
    }

    @Test("fails a stream that closes before interaction.completed")
    func prematureEOF() async throws {
        let client = InteractionsClient([
            #"{"event_type":"step.start","index":0,"step":{"type":"model_output"}}"#,
            #"{"event_type":"step.delta","index":0,"delta":{"type":"text","text":"Partial"}}"#,
            "[DONE]",
        ])
        let message = await streamGoogleInteractions(model: interactionsModel, context: interactionsContext,
            options: GoogleInteractionsOptions(httpClient: client, headers: interactionsHeaders, maxRetries: 0)).result()
        #expect(message.stopReason == .error)
        #expect(message.errorMessage == "Google stream ended before interaction.completed")
        #expect(!isRetryableAssistantError(message))
        guard case .text(let partial)? = message.content.first else { Issue.record("Missing partial text"); return }
        #expect(partial.text == "Partial")
    }

    @Test("sends a stateless request with a supported thinking level and no sampling settings")
    func statelessRequest() async throws {
        let client = InteractionsClient()
        let tool = AITool(name: "read_file", description: "Read a file", parameters: [
            "type": AnyCodable("object"), "properties": AnyCodable(["path": ["type": "string"]]),
            "required": AnyCodable(["path"]),
        ])
        let context = Context(systemPrompt: "Be brief.", messages: interactionsContext.messages, tools: [tool])
        let options = SimpleStreamOptions(temperature: 0.5, samplingParams: ["top_p": AnyCodable(0.8)],
            maxTokens: 512, httpClient: client, reasoning: .minimal, sessionId: "session_1",
            headers: interactionsHeaders, maxRetries: 0, toolChoice: .auto)
        let message = await streamSimpleGoogleInteractions(model: interactionsModel, context: normalizeContext(context), options: options).result()
        #expect(message.stopReason == .stop)
        let sent = try #require(client.lastRequest.withLock { $0 })
        #expect(sent.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions:createPerUserQuota")
        #expect(sent.httpMethod == "POST")
        let body = try client.requestBody()
        #expect(Set(body.keys) == ["model", "store", "stream", "system_instruction", "tools", "generation_config", "input"])
        #expect(body["previous_interaction_id"] == nil)
        #expect(body["model"] as? String == interactionsModel.id)
        #expect(body["system_instruction"] as? String == "Be brief.")
        #expect(body["store"] as? Bool == false && body["stream"] as? Bool == true)
        let config = try #require(body["generation_config"] as? [String: Any])
        let expected: [String: Any] = ["thinking_level": "low", "thinking_summaries": "auto",
                                       "max_output_tokens": 512, "tool_choice": "auto"]
        #expect(AnyCodable(config) == AnyCodable(expected))
        let tools = try #require(body["tools"] as? [[String: Any]])
        let function: [String: Any] = ["type": "function", "name": tool.name, "description": tool.description,
                                       "parameters": tool.parameters.mapValues(\.value)]
        #expect(AnyCodable(tools) == AnyCodable([function]))
    }

    @Test("covers only the wait for the response headers, not a long stream", .timeLimit(.minutes(1)))
    func headerDeadlineEndsBeforeBody() async throws {
        let (body, writer) = AsyncThrowingStream<Data, Error>.makeStream()
        let response = streamGoogleInteractions(model: interactionsModel, context: interactionsContext,
            options: GoogleInteractionsOptions(httpClient: InteractionsClient(body: body), headers: interactionsHeaders,
                timeoutMs: 20))
        for await event in response {
            if case .start = event {
                try await Task.sleep(for: .milliseconds(60))
                let events = [
                    #"{"event_type":"step.start","index":0,"step":{"type":"model_output"}}"#,
                    #"{"event_type":"step.delta","index":0,"delta":{"type":"text","text":"Hello"}}"#,
                    #"{"event_type":"step.stop","index":0}"#,
                    #"{"event_type":"interaction.completed","interaction":{"status":"completed"}}"#,
                ]
                writer.yield(Data(events.map { "data: " + $0 + "\n\n" }.joined().utf8))
                writer.finish()
            }
        }
        let message = await response.result()
        #expect(message.stopReason == .stop)
        guard case .text(let text)? = message.content.first else { Issue.record("Missing final text"); return }
        #expect(text.text == "Hello")
    }

    @Test("fails when the response headers do not arrive in time", .timeLimit(.minutes(1)))
    func headerDeadlineExpires() async throws {
        struct WaitingClient: ProviderHTTPClient {
            let gate: AsyncStream<Void>
            func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
                for await _ in gate {}
                try Task.checkCancellation()
                return ProviderHTTPResponse(statusCode: 200, body: Data())
            }
        }
        let (gate, writer) = AsyncStream<Void>.makeStream()
        defer { writer.finish() }
        let message = await streamGoogleInteractions(model: interactionsModel, context: interactionsContext,
            options: GoogleInteractionsOptions(httpClient: WaitingClient(gate: gate), headers: interactionsHeaders,
                timeoutMs: 20, maxRetries: 0)).result()
        #expect(message.stopReason == .error)
        #expect(message.errorMessage == "Google response headers timed out after 20ms")
    }

    @Test(.timeLimit(.minutes(1))) func abortDuringIdleBody() async throws {
        let signal = CancellationToken()
        let (body, writer) = AsyncThrowingStream<Data, Error>.makeStream()
        defer { writer.finish() }
        let response = streamGoogleInteractions(model: interactionsModel, context: interactionsContext,
            options: GoogleInteractionsOptions(signal: signal, httpClient: InteractionsClient(body: body), headers: interactionsHeaders))
        for await event in response {
            if case .start = event { signal.cancel() }
        }
        let result = await response.result()
        #expect(result.stopReason == .aborted)
        #expect(result.errorMessage == "Request was aborted")
    }

    private func replay(_ source: (Api, String, String)) async throws -> [[String: Any]] {
        let previous = AssistantMessage(content: [
            .thinking(ThinkingContent(thinking: "Read the file first.", thinkingSignature: "c2lnbmF0dXJl")),
            .toolCall(ToolCall(id: "call_1", name: "read_file", arguments: ["path": AnyCodable("a.py")])),
        ], api: source.0, provider: source.1, model: source.2, responseId: "prior",
            usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
            stopReason: .toolUse, rawStopReason: "requires_action")
        let json = try JSONSerialization.data(withJSONObject: assistantMessageToJSONObject(previous))
        let stored = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        let messages: [Message] = [
            .user(UserMessage(content: .text("Read a.py"))),
            .assistant(assistantMessageFromJSONObject(stored)),
            .toolResult(ToolResultMessage(toolCallId: "call_1", toolName: "read_file",
                content: [.text(TextContent(text: "x = 1"))], isError: false)),
        ]
        let client = InteractionsClient()
        _ = await streamGoogleInteractions(model: interactionsModel, context: normalizeContext(Context(messages: messages)),
            options: GoogleInteractionsOptions(httpClient: client, headers: interactionsHeaders)).result()
        let body = try client.requestBody()
        #expect(body["previous_interaction_id"] == nil)
        return try #require(body["input"] as? [[String: Any]])
    }

    @Test("replays the model's own signed thought before its function call")
    func sameModelReplay() async throws {
        let steps = try await replay((.googleInteractions, interactionsModel.provider, interactionsModel.id))
        let thought: [String: Any] = ["type": "thought", "signature": "c2lnbmF0dXJl",
                                     "summary": [["type": "text", "text": "Read the file first."]]]
        checkReplay(steps, thought: thought)
    }

    @Test("marks function calls from another model with Google's skip sentinel")
    func foreignModelReplay() async throws {
        for source: (Api, String, String) in [
            (.anthropicMessages, "anthropic", "claude-opus-5-5"),
            (.anthropicMessages, interactionsModel.provider, interactionsModel.id),
            (.googleInteractions, "other-provider", interactionsModel.id),
            (.googleInteractions, interactionsModel.provider, "other-id"),
        ] {
            let steps = try await replay(source)
            checkReplay(steps, thought: ["type": "thought", "signature": "skip_thought_signature_validator"])
        }
    }

    private func checkReplay(_ steps: [[String: Any]], thought: [String: Any]) {
        let expected: [[String: Any]] = [
            ["type": "user_input", "content": [["type": "text", "text": "Read a.py"]]],
            thought,
            ["type": "function_call", "id": "call_1", "name": "read_file", "arguments": ["path": "a.py"]],
            ["type": "function_result", "call_id": "call_1", "name": "read_file", "result": "x = 1"],
        ]
        #expect(AnyCodable(steps) == AnyCodable(expected))
    }

    @Test func interleavedCallsAndUnknownSteps() async throws {
        let events = [
            #"{"event_type":"step.start","index":2,"step":{"type":"function_call","id":"a","name":"first"}}"#,
            #"{"event_type":"step.start","index":7,"step":{"type":"function_call","id":"b","name":"second"}}"#,
            #"{"event_type":"step.start","index":1,"step":{"type":"google_search_call"}}"#,
            #"{"event_type":"step.delta","index":2,"delta":{"type":"arguments_delta","arguments":"{\"arg\":"}}"#,
            #"{"event_type":"step.delta","index":7,"delta":{"type":"arguments_delta","arguments":"[]"}}"#,
            #"{"event_type":"step.delta","index":7,"delta":{"type":"text","text":"ignore"}}"#,
            #"{"event_type":"step.stop","index":7}"#,
            #"{"event_type":"step.delta","index":2,"delta":{"type":"arguments_delta","arguments":"7}"}}"#,
            #"{"event_type":"step.stop","index":2}"#,
            #"{"event_type":"step.delta","index":2,"delta":{"type":"arguments_delta","arguments":"discard"}}"#,
            #"{"event_type":"interaction.completed","interaction":{"id":"first-id","usage":{"total_cached_tokens":7}}}"#,
            "[DONE]",
            #"{"event_type":"interaction.completed","interaction":{"id":"later-id","status":"incomplete"}}"#,
            #"{"event_type":"error","error":{"message":"arrived too late"}}"#,
        ]
        let message = await streamGoogleInteractions(model: interactionsModel, context: interactionsContext,
            options: GoogleInteractionsOptions(httpClient: InteractionsClient(events), headers: interactionsHeaders)).result()
        #expect(message.responseId == "first-id")
        #expect(message.stopReason == .length && message.rawStopReason == "incomplete")
        #expect(message.usage.input == -7 && message.usage.totalTokens == 0)
        try #require(message.content.count == 2)
        guard case .toolCall(let a) = message.content[0], case .toolCall(let b) = message.content[1] else {
            Issue.record("Expected two function calls"); return
        }
        #expect(a.arguments == ["arg": AnyCodable(7)] && a.argumentsError == nil)
        #expect(b.arguments.isEmpty)
        #expect(b.argumentsError == "Tool arguments must be a JSON object\n\nReceived arguments:\n[]")
    }

    @Test func rejectsUsageOutsideTheSwiftIntegerRange() async throws {
        let event = #"{"event_type":"interaction.completed","interaction":{"status":"completed","usage":{"total_output_tokens":\#(Int.max),"total_thought_tokens":1}}}"#
        let result = await streamGoogleInteractions(model: interactionsModel, context: interactionsContext,
            options: GoogleInteractionsOptions(httpClient: InteractionsClient([event]), headers: interactionsHeaders)).result()
        #expect(result.stopReason == .error)
        #expect(result.errorMessage == StreamError.invalidHTTPResponse.errorDescription)
    }

    @Test func terminalErrors() async throws {
        let cases = [
            (#"{"event_type":"error","error":{"message":"provider detail"}}"#, "provider detail", nil as String?),
            (#"{"event_type":"error"}"#, "Google stream error", nil),
            (#"{"event_type":"interaction.completed","interaction":{"status":"cancelled"}}"#,
                "Interaction ended with status cancelled", "cancelled"),
        ]
        for (event, text, status) in cases {
            let result = await streamGoogleInteractions(model: interactionsModel, context: interactionsContext,
                options: GoogleInteractionsOptions(httpClient: InteractionsClient([event]), headers: interactionsHeaders)).result()
            #expect(result.stopReason == .error)
            #expect(result.errorMessage == text)
            #expect(result.rawStopReason == status)
        }
    }
}
