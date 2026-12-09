import Foundation
import Testing
@testable import PiSwiftAI

private actor A5GoogleClient: ProviderHTTPClient {
    let statusCode: Int
    let body: Data
    let headers: [String: String]
    var request: URLRequest?

    init(statusCode: Int = 200, body: Data = Data(), headers: [String: String] = [:]) {
        self.statusCode = statusCode
        self.body = body
        self.headers = headers
    }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        self.request = request
        return ProviderHTTPResponse(statusCode: statusCode, headers: headers, body: body)
    }
}

private func a5GoogleModel(_ api: Api, id: String = "test-model", compat: OpenAICompat? = nil,
                           thinkingLevelMap: ThinkingLevelMap? = nil) -> Model {
    Model(id: id, name: id, api: api, provider: api == .googleVertex ? "google-vertex" : "google",
          baseUrl: "https://example.invalid/v1", reasoning: true, input: [.text, .image],
          cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
          contextWindow: 10_000, maxTokens: 1_000, compat: compat,
          thinkingLevelMap: thinkingLevelMap)
}

private func a5GoogleStream(model: Model, client: A5GoogleClient, context: Context? = nil,
                            onResponse: ResponseHandler? = nil) -> AssistantMessageEventStream {
    let context = normalizeContext(context ?? Context(messages: [.user(UserMessage(content: .text("hello")))]))
    if model.api == .googleVertex {
        return streamGoogleVertex(model: model, context: context,
            options: GoogleVertexOptions(apiKey: "test", httpClient: client, project: "test", location: "us-central1",
                                         onResponse: onResponse, maxRetries: 0))
    }
    return streamGoogle(model: model, context: context,
        options: GoogleOptions(apiKey: "test", httpClient: client, onResponse: onResponse, maxRetries: 0))
}

private func a5SSE(_ json: String) -> Data { Data("data: \(json)\n\n".utf8) }

// Port of google-stream-errors.test.ts: prompt feedback takes precedence over an incomplete stream.
@Test(.timeLimit(.minutes(1)), arguments: [Api.googleGenerativeAI, .googleVertex])
func a5GooglePromptBlockAndEmptyStreamErrors(_ api: Api) async {
    let vertex = api == .googleVertex
    let model = a5GoogleModel(api)
    let feedback = vertex
        ? #"{"promptFeedback":{"blockReason":"PROHIBITED_CONTENT","blockReasonMessage":"Blocked by policy","safetyRatings":[{"category":"HARM_CATEGORY_SEXUALLY_EXPLICIT","probability":"HIGH"}]}}"#
        : #"{"promptFeedback":{"blockReason":"PROHIBITED_CONTENT","safetyRatings":[{"category":"HARM_CATEGORY_SEXUALLY_EXPLICIT","probability":"HIGH"}]}}"#
    let blocked = await a5GoogleStream(model: model, client: A5GoogleClient(body: a5SSE(feedback))).result()
    let prefix = vertex ? "Google Vertex" : "Google"
    let policy = vertex ? ". Blocked by policy" : ""
    #expect(blocked.stopReason == .error)
    #expect(blocked.errorMessage == "\(prefix) prompt blocked: PROHIBITED_CONTENT\(policy). Safety rating: HARM_CATEGORY_SEXUALLY_EXPLICIT (HIGH)")
    #expect(!isRetryableAssistantError(blocked))

    let empty = await a5GoogleStream(model: model, client: A5GoogleClient()).result()
    #expect(empty.stopReason == .error)
    #expect(empty.errorMessage == "\(prefix) stream ended without a finish reason after receiving 0 chunks")
    #expect(isRetryableAssistantError(empty))

    let incomplete = await a5GoogleStream(model: model, client: A5GoogleClient(body: a5SSE(#"{"candidates":[]}"#))).result()
    #expect(incomplete.errorMessage == "\(prefix) stream ended without a finish reason after receiving 1 chunk")
}

// Port of google-shared-convert-tools.test.ts: prefixed IDs and explicit compatibility control validated mode.
@Test func a5GoogleStrictModeDetection() {
    #expect(supportsGoogleStrictToolSampling(a5GoogleModel(.googleGenerativeAI, id: "randomprefix-gemini-4-argon")))
    #expect(!supportsGoogleStrictToolSampling(a5GoogleModel(.googleGenerativeAI, id: "vendor-gemini-2.5-pro")))
    #expect(!supportsGoogleStrictToolSampling(a5GoogleModel(.googleGenerativeAI, id: "argon-latest")))
    #expect(supportsGoogleStrictToolSampling(a5GoogleModel(.googleGenerativeAI, id: "argon-latest", compat: OpenAICompat(supportsStrictMode: true))))
    #expect(!supportsGoogleStrictToolSampling(a5GoogleModel(.googleGenerativeAI, id: "gemini-3.1-pro-preview", compat: OpenAICompat(supportsStrictMode: false))))
    #expect(requiresToolCallId("randomprefix-gemini-4-argon"))
    #expect(requiresToolCallId("vendor-GEMINI-LIVE-4-hydrogen"))
    #expect(supportsGoogleStrictToolSampling(a5GoogleModel(.googleVertex, id: "vendor-GEMINI-LIVE-4-hydrogen")))
    #expect(!requiresToolCallId("vendor-gemini-2.5-flash"))
}

@Test(.timeLimit(.minutes(1)), arguments: [Api.googleGenerativeAI, .googleVertex])
func a5GoogleStrictModeReachedBothAdapters(_ api: Api) async throws {
    let tool = AITool(name: "test_tool", description: "test", parameters: ["type": AnyCodable("object"),
        "properties": AnyCodable([String: String]())], constrainedSampling: .jsonSchema(strict: .prefer))
    let context = Context(messages: [.user(UserMessage(content: .text("Hi")))], tools: [tool])
    for (id, override, expected) in [
        ("randomprefix-gemini-4-argon", nil as Bool?, "VALIDATED"),
        ("argon-latest", true as Bool?, "VALIDATED"),
        ("argon-latest", nil as Bool?, ""),
    ] {
        let model = a5GoogleModel(api, id: id, compat: override.map { OpenAICompat(supportsStrictMode: $0) })
        let client = A5GoogleClient(body: a5SSE(#"{"candidates":[{"finishReason":"STOP"}]}"#))
        let result = await a5GoogleStream(model: model, client: client, context: context).result()
        #expect(result.stopReason == .stop, "\(result.errorMessage ?? "")")
        let request = try #require(await client.request)
        let body = try #require(request.httpBody)
        let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let mode = ((payload["toolConfig"] as? [String: Any])?["functionCallingConfig"] as? [String: Any])?["mode"] as? String
        #expect((mode ?? "") == expected)
    }
}

// Port of google-shared-retry.test.ts: every failed HTTP attempt reaches onResponse.
@Test(.timeLimit(.minutes(1)), arguments: [Api.googleGenerativeAI, .googleVertex])
func a5GoogleFailedResponseObserver(_ api: Api) async {
    let observations = LockedState<[ResponseSnapshot]>([])
    let response = await a5GoogleStream(model: a5GoogleModel(api),
        client: A5GoogleClient(statusCode: 429, body: Data("rate limited".utf8), headers: ["retry-after": "3"]),
        onResponse: { snapshot in observations.withLock { $0.append(snapshot) } }).result()
    #expect(response.stopReason == .error)
    let snapshots = observations.withLock { $0 }
    #expect(snapshots.count == 1)
    #expect(snapshots.first?.statusCode == 429)
    #expect(snapshots.first?.headers["retry-after"] == "3")
}

// Port of google-thinking-level-map.test.ts: xhigh shares the high budget for budget-based models.
@Test func a5GoogleBudgetDefaultsAndOverrides() {
    let flash = a5GoogleModel(.googleGenerativeAI, id: "gemini-2.5-flash")
    let pro = a5GoogleModel(.googleVertex, id: "gemini-2.5-pro")
    let lite = a5GoogleModel(.googleVertex, id: "gemini-2.5-flash-lite")
    #expect(getGoogleBudget(model: flash, resolvedLevel: .xhigh, customBudgets: [.high: 1234]) == 1234)
    #expect(getGoogleBudget(model: pro, resolvedLevel: .xhigh) == 32768)
    #expect(getGoogleBudget(model: lite, resolvedLevel: .minimal) == 512)
    #expect(usesGoogleThinkingLevel(model: a5GoogleModel(.googleVertex, id: "randomprefix-gemini-4-argon")))
}

// Port of google-thinking-level-map.test.ts: Gemini 4 sends XHIGH on both adapters.
@Test(.timeLimit(.minutes(1)), arguments: [Api.googleGenerativeAI, .googleVertex])
func a5GoogleXhighWireValue(_ api: Api) async throws {
    let model = a5GoogleModel(api, id: "gemini-4-hydrogen", thinkingLevelMap: [.xhigh: "xhigh"])
    let client = A5GoogleClient(body: a5SSE(#"{"candidates":[{"finishReason":"STOP"}]}"#))
    let simple = SimpleStreamOptions(apiKey: "test", httpClient: client, reasoning: .xhigh)
    let context = normalizeContext(Context(messages: [.user(UserMessage(content: .text("Hi")))]))
    let result: AssistantMessage
    if api == .googleVertex {
        var vertexOptions = try mapGoogleVertexSimpleOptionsValidated(model: model, options: simple, apiKey: "test")
        vertexOptions.project = "test"
        vertexOptions.location = "us-central1"
        result = await streamGoogleVertex(model: model, context: context,
            options: vertexOptions
        ).result()
    } else {
        result = await streamGoogle(model: model, context: context,
            options: try mapGoogleSimpleOptionsValidated(model: model, options: simple, apiKey: "test")
        ).result()
    }
    #expect(result.stopReason == .stop)
    let request = try #require(await client.request)
    let body = try #require(request.httpBody)
    let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    let config = (payload["generationConfig"] as? [String: Any])?["thinkingConfig"] as? [String: Any]
    #expect(config?["thinkingLevel"] as? String == "XHIGH")
}

// Port of google-thinking-level-map.test.ts: high budget fallback and Flash-Lite's 512 minimum.
@Test(.timeLimit(.minutes(1)), arguments: [
    (Api.googleGenerativeAI, "gemini-2.5-flash", ThinkingLevel.xhigh, 1234),
    (.googleVertex, "gemini-2.5-pro", .xhigh, 32768),
    (.googleVertex, "gemini-2.5-flash-lite", .minimal, 512),
])
func a5GoogleBudgetWireValue(_ api: Api, id: String, effort: ThinkingLevel, expected: Int) async throws {
    let level = ModelThinkingLevel(effort)
    let model = a5GoogleModel(api, id: id, thinkingLevelMap: [level: effort.rawValue])
    let client = A5GoogleClient(body: a5SSE(#"{"candidates":[{"finishReason":"STOP"}]}"#))
    let simple = SimpleStreamOptions(apiKey: "test", httpClient: client, reasoning: effort,
        thinkingBudgets: api == .googleGenerativeAI ? [.high: 1234] : nil)
    let context = normalizeContext(Context(messages: [.user(UserMessage(content: .text("Hi")))]))
    let result: AssistantMessage
    if api == .googleVertex {
        var vertexOptions = try mapGoogleVertexSimpleOptionsValidated(model: model, options: simple, apiKey: "test")
        vertexOptions.project = "test"
        vertexOptions.location = "us-central1"
        result = await streamGoogleVertex(model: model, context: context,
            options: vertexOptions
        ).result()
    } else {
        result = await streamGoogle(model: model, context: context,
            options: try mapGoogleSimpleOptionsValidated(model: model, options: simple, apiKey: "test")
        ).result()
    }
    #expect(result.stopReason == .stop)
    let request = try #require(await client.request)
    let body = try #require(request.httpBody)
    let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    let config = (payload["generationConfig"] as? [String: Any])?["thinkingConfig"] as? [String: Any]
    #expect(config?["thinkingBudget"] as? Int == expected)
}

// google-shared.ts:597–605 names these finish reasons as errors.
@Test(arguments: ["MISSING_THOUGHT_SIGNATURE", "MALFORMED_RESPONSE", "ESCALATION",
                  "PUP_LIMITED_DISABLED", "MODEL_ARMOR"])
func a5GoogleNamedErrorStopReasons(_ reason: String) {
    let mapped = mapGoogleStopReason(reason)
    #expect(mapped.stopReason == .error)
    #expect(mapped.errorMessage == "Provider stopped with: \(reason)")
}

// The shared version rule also handles unsigned Gemini 3 tool-call history.
@Test func a5GoogleLiveGemini3UnsignedToolCall() {
    let model = a5GoogleModel(.googleGenerativeAI, id: "vendor-GEMINI-LIVE-3-flash")
    let assistant = AssistantMessage(content: [.toolCall(ToolCall(id: "call-1", name: "read", arguments: [:]))],
        api: model.api, provider: model.provider, model: model.id,
        usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0), stopReason: .toolUse)
    let context = Context(messages: [.user(UserMessage(content: .text("Hi"))), .assistant(assistant)])
    let contents = convertGoogleMessages(model: model, context: context)
    let parts = contents.first(where: { $0["role"] as? String == "model" })?["parts"] as? [[String: Any]]
    #expect((parts?.first?["functionCall"] as? [String: Any])?["id"] as? String == "call-1")
    #expect(parts?.first?["thoughtSignature"] as? String == "skip_thought_signature_validator")
}

// google-shared-gemini3-unsigned-tool-call.test.ts:143, "preserves URL-safe base64 thoughtSignature for the same provider and model".
@Test(arguments: [Api.googleGenerativeAI, .googleVertex])
func googleReplaysURLSafeSignature(_ api: Api) async throws {
    let model = a5GoogleModel(api, id: "gemini-3-pro")
    let signature = "AY89a18tFAnVDb0ig_7rIyoV"
    let assistant = AssistantMessage(content: [
        .thinking(ThinkingContent(thinking: "", thinkingSignature: "-_8=")),
        .toolCall(ToolCall(id: "call-1", name: "read", arguments: [:], thoughtSignature: signature)),
    ], api: api, provider: model.provider, model: model.id,
       usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0), stopReason: .toolUse)
    let context = Context(messages: [.user(UserMessage(content: .text("Read"))), .assistant(assistant),
        .toolResult(ToolResultMessage(toolCallId: "call-1", toolName: "read",
            content: [.text(TextContent(text: "OK"))], isError: false))])
    let client = A5GoogleClient(body: a5SSE(#"{"candidates":[{"content":{"parts":[{"text":"OK"}]},"finishReason":"STOP"}]}"#))
    let reply = await a5GoogleStream(model: model, client: client, context: context).result()
    #expect(reply.stopReason == .stop)
    let data = try #require(await client.request?.httpBody)
    let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let contents = try #require(body["contents"] as? [[String: Any]])
    let turn = try #require(contents.first { $0["role"] as? String == "model" })
    let parts = try #require(turn["parts"] as? [[String: Any]])
    #expect(parts.first { $0["thought"] as? Bool == true }?["thoughtSignature"] as? String == "-_8=")
    #expect(parts.first { $0["functionCall"] != nil }?["thoughtSignature"] as? String == signature)
}

// Port of google-shared-image-tool-result-routing.test.ts for a prefixed Gemini 4 ID.
@Test(arguments: ["randomprefix-gemini-4-argon", "argon-latest"])
func a5GooglePrefixedGemini4NestsToolImages(id: String) {
    let model = a5GoogleModel(.googleGenerativeAI, id: id)
    let assistant = AssistantMessage(content: [.toolCall(ToolCall(id: "call-1", name: "read", arguments: [:]))],
        api: model.api, provider: model.provider, model: model.id,
        usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0), stopReason: .toolUse)
    let context = Context(messages: [.user(UserMessage(content: .text("Show image"))), .assistant(assistant),
        .toolResult(ToolResultMessage(toolCallId: "call-1", toolName: "read",
            content: [.image(ImageContent(data: "AAAA", mimeType: "image/png"))], isError: false))])
    let contents = convertGoogleMessages(model: model, context: context)
    #expect(contents.count == 3)
    let parts = contents[2]["parts"] as? [[String: Any]]
    let response = parts?.first?["functionResponse"] as? [String: Any]
    let images = response?["parts"] as? [[String: Any]]
    #expect(images?.first?["inlineData"] != nil)
}
