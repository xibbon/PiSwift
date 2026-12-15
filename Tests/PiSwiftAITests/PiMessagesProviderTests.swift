import Foundation
import Testing
@testable import PiSwiftAI

private struct RecordedPiMessagesRequest: Sendable {
    let url: String
    let method: String
    let headers: [String: String]
    let body: Data
}

private final class PiMessagesMockHTTPClient: ProviderHTTPClient, Sendable {
    let requests = LockedState<[RecordedPiMessagesRequest]>([])
    let responder: @Sendable (URLRequest) async throws -> ProviderHTTPResponse

    init(responder: @escaping @Sendable (URLRequest) async throws -> ProviderHTTPResponse) {
        self.responder = responder
    }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        let recorded = RecordedPiMessagesRequest(
            url: request.url?.absoluteString ?? "",
            method: request.httpMethod ?? "",
            headers: Dictionary(
                uniqueKeysWithValues: (request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) }
            ),
            body: request.httpBody ?? Data()
        )
        requests.withLock { $0.append(recorded) }
        return try await responder(request)
    }
}

private func sseData(_ events: [String]) -> Data {
    Data(events.map { "data: \($0)\n\n" }.joined().utf8)
}

private func makePiMessagesModel(baseUrl: String = "https://radius.example/v1") -> Model {
    Model(
        id: "auto",
        name: "Radius Auto",
        api: .piMessages,
        provider: "radius",
        baseUrl: baseUrl,
        reasoning: false,
        input: [.text],
        cost: ModelCost(input: 1, output: 2, cacheRead: 0.1, cacheWrite: 0.2),
        contextWindow: 128_000,
        maxTokens: 16_384
    )
}

private func simpleContext() -> TranscriptContext {
    normalizeContext(Context(messages: [.user(UserMessage(content: .text("Hello"), timestamp: 1_700_000_000_000))]))
}

private let sampleUsageJSON = """
{"input":10,"output":5,"cacheRead":0,"cacheWrite":0,"totalTokens":15,"cost":{"input":0.1,"output":0.2,"cacheRead":0,"cacheWrite":0,"total":0.3}}
"""

@Suite("pi-messages")
struct PiMessagesProviderTests {
    @Test func streamsTextAndToolCallsAndResolvesTerminalMessage() async throws {
        let events = [
            #"{"type":"start"}"#,
            #"{"type":"text_start","contentIndex":0}"#,
            #"{"type":"text_delta","contentIndex":0,"delta":"Hel"}"#,
            #"{"type":"text_delta","contentIndex":0,"delta":"lo"}"#,
            #"{"type":"text_end","contentIndex":0,"content":"Hello","contentSignature":"sig-1"}"#,
            #"{"type":"toolcall_start","contentIndex":1,"id":"call_1","toolName":"read"}"#,
            #"{"type":"toolcall_delta","contentIndex":1,"delta":"{\"path\":"}"#,
            #"{"type":"toolcall_delta","contentIndex":1,"delta":"\"a.txt\"}"}"#,
            #"{"type":"toolcall_end","contentIndex":1,"toolCall":{"type":"toolCall","id":"call_1","name":"read","arguments":{"path":"a.txt"}}}"#,
            #"{"type":"done","reason":"toolUse","usage":\#(sampleUsageJSON),"responseId":"resp_1","responseModel":"claude-opus-5-5","providerThinkingLevel":"high"}"#,
        ]
        let client = PiMessagesMockHTTPClient { _ in
            ProviderHTTPResponse(statusCode: 200, headers: ["content-type": "text/event-stream"], body: sseData(events))
        }
        let model = makePiMessagesModel()

        let stream = streamPiMessages(
            model: model,
            context: simpleContext(),
            options: PiMessagesOptions(
                maxTokens: 100,
                apiKey: "test-key",
                httpClient: client,
                sessionId: "session-1",
                headers: ["x-custom": "1"],
                toolChoice: .auto
            )
        )

        var partialStopReasons: [StopReason] = []
        var sawTextDelta = false
        var toolCallEndCount = 0
        for await event in stream {
            switch event {
            case .start(let partial), .textStart(_, let partial), .textDelta(_, _, let partial),
                 .textEnd(_, _, let partial), .thinkingStart(_, let partial), .thinkingDelta(_, _, let partial),
                 .thinkingEnd(_, _, let partial), .toolCallStart(_, let partial), .toolCallDelta(_, _, let partial),
                 .toolCallEnd(_, _, let partial):
                partialStopReasons.append(partial.stopReason)
            default:
                break
            }
            if case .textDelta = event { sawTextDelta = true }
            if case .toolCallEnd = event { toolCallEndCount += 1 }
        }
        let message = await stream.result()

        #expect(partialStopReasons.first == .pending)
        #expect(sawTextDelta)
        #expect(toolCallEndCount == 1)
        #expect(message.stopReason == .toolUse)
        #expect(message.usage.input == 10)
        #expect(message.usage.output == 5)
        #expect(message.usage.totalTokens == 15)
        #expect(message.usage.cost.total == 0.3)
        #expect(message.responseId == "resp_1")
        #expect(message.responseModel == "claude-opus-5-5")
        #expect(message.providerThinkingLevel == "high")
        #expect(message.model == "auto")
        #expect(message.provider == "radius")
        #expect(message.content.count == 2)
        if case .text(let text) = message.content[0] {
            #expect(text.text == "Hello")
            #expect(text.textSignature == "sig-1")
        } else {
            Issue.record("Expected text content block at index 0")
        }
        if case .toolCall(let call) = message.content[1] {
            #expect(call.id == "call_1")
            #expect(call.name == "read")
            #expect(call.arguments["path"]?.value as? String == "a.txt")
        } else {
            Issue.record("Expected toolCall content block at index 1")
        }

        let recorded = client.requests.withLock { $0 }
        #expect(recorded.count == 1)
        #expect(recorded[0].url == "https://radius.example/v1/messages")
        #expect(recorded[0].headers["authorization"] == "Bearer test-key")
        #expect(recorded[0].headers["x-custom"] == "1")
        let body = try #require(try JSONSerialization.jsonObject(with: recorded[0].body) as? [String: Any])
        #expect(body["model"] as? String == "auto")
        let options = try #require(body["options"] as? [String: Any])
        #expect(options["maxTokens"] as? Int == 100)
        #expect(options["sessionId"] as? String == "session-1")
        #expect(options["toolChoice"] as? String == "auto")
    }

    @Test func omitsNilToolResultDetailsWithoutAlteringMessageToJSONObject() throws {
        let toolResult = ToolResultMessage(
            toolCallId: "call_1",
            toolName: "read",
            content: [.text(TextContent(text: "ok"))],
            details: nil,
            isError: false,
            timestamp: 123
        )
        // Shared messageToJSONObject remains unchanged for sessions and durable fixtures.
        let shared = messageToJSONObject(.toolResult(toolResult))
        #expect(shared.keys.contains("details"))

        // pi-messages transcript omits nil details.
        let transcript = transcriptContextToOrderedJSON(normalizeContext(Context(messages: [.toolResult(toolResult)])))
        let serialized = transcript.serialized(escapeSlashes: false)
        let parsed = try #require(try JSONSerialization.jsonObject(with: Data(serialized.utf8)) as? [String: Any])
        let messages = try #require(parsed["messages"] as? [[String: Any]])
        #expect(messages.count == 1)
        #expect(!messages[0].keys.contains("details"))
    }

    @Test func forwardsWireEventsInOrderAndSkipsNullData() async throws {
        let client = PiMessagesMockHTTPClient { _ in
            ProviderHTTPResponse(
                statusCode: 200,
                headers: ["content-type": "text/event-stream"],
                body: sseData([
                    #"{"type":"start"}"#,
                    "null",
                    "[DONE]",
                    #"{"type":"text_start","contentIndex":0}"#,
                    #"{"type":"text_delta","contentIndex":0,"delta":"Hello","gatewayField":"upstream-value"}"#,
                    #"{"type":"text_end","contentIndex":0,"content":"Hello"}"#,
                    #"{"type":"done","reason":"stop","usage":\#(sampleUsageJSON),"responseId":"resp_1"}"#,
                ])
            )
        }
        let received = LockedState<[String]>([])
        let message = await streamSimplePiMessages(
            model: makePiMessagesModel(),
            context: simpleContext(),
            options: SimpleStreamOptions(
                apiKey: "test-key",
                httpClient: client,
                onProviderStreamEvent: { event, _ in
                    if let dict = event.value as? [String: Any], let type = dict["type"] as? String {
                        received.withLock { $0.append(type) }
                    }
                }
            )
        ).result()

        #expect(received.withLock { $0 } == ["start", "text_start", "text_delta", "text_end", "done"])
        #expect(message.stopReason == .stop)
        #expect(message.responseId == "resp_1")
        #expect(message.responseModel == nil)
    }

    @Test func appendsDebugQueryAndReportsHeadersAndRewriteDiagnostic() async throws {
        let client = PiMessagesMockHTTPClient { _ in
            ProviderHTTPResponse(
                statusCode: 200,
                headers: ["x-pi-gateway-upstream-provider": "anthropic"],
                body: sseData([
                    #"{"type":"done","reason":"stop","usage":\#(sampleUsageJSON),"rewrite":{"policyId":"p1","policyVersion":2,"changed":true,"tokenCountChange":-12,"messageCountChange":0,"systemPromptChanged":true}}"#,
                ])
            )
        }
        let observed = LockedState<[String: String]?>(nil)
        let message = await streamSimplePiMessages(
            model: makePiMessagesModel(),
            context: simpleContext(),
            options: SimpleStreamOptions(
                apiKey: "test-key",
                httpClient: client,
                onResponse: { snapshot in
                    observed.withLock { $0 = snapshot.headers }
                },
                debug: true
            )
        ).result()

        #expect(message.stopReason == .stop)
        #expect(client.requests.withLock { $0.first?.url } == "https://radius.example/v1/messages?debug=1")
        #expect(observed.withLock { $0?["x-pi-gateway-upstream-provider"] } == "anthropic")
        #expect(message.diagnostics?.first?.type == "pi_messages_rewrite")
        #expect(message.diagnostics?.first?.details["policyId"]?.value as? String == "p1")
    }

    @Test func surfacesBackendErrorResponsesWithDiagnostics() async throws {
        let client = PiMessagesMockHTTPClient { _ in
            ProviderHTTPResponse(
                statusCode: 401,
                headers: ["content-type": "application/json"],
                body: Data(#"{"error":{"message":"Token expired","code":"unauthorized"}}"#.utf8)
            )
        }

        let message = await streamPiMessages(
            model: makePiMessagesModel(),
            context: simpleContext(),
            options: PiMessagesOptions(apiKey: "stale", httpClient: client)
        ).result()

        #expect(message.stopReason == .error)
        #expect(message.errorMessage?.contains("401") == true)
        #expect(message.errorMessage?.contains("Token expired") == true)
        #expect(message.errorMessage?.contains("unauthorized") == true)
        #expect(message.diagnostics?.first?.type == "pi_messages_response_failure")
        #expect(message.diagnostics?.first?.details["status"]?.value as? Int == 401)
    }

    @Test func propagatesServerSentErrorEventsAndThinkingRedacted() async throws {
        let client = PiMessagesMockHTTPClient { _ in
            ProviderHTTPResponse(
                statusCode: 200,
                headers: ["content-type": "text/event-stream"],
                body: sseData([
                    #"{"type":"start"}"#,
                    #"{"type":"thinking_start","contentIndex":0}"#,
                    #"{"type":"thinking_delta","contentIndex":0,"delta":"hmm"}"#,
                    #"{"type":"thinking_end","contentIndex":0,"content":"","contentSignature":"enc-sig","redacted":true}"#,
                    #"{"type":"error","reason":"error","usage":\#(sampleUsageJSON),"errorMessage":"Upstream failed","responseModel":"claude-opus-5-5"}"#,
                ])
            )
        }

        let message = await streamPiMessages(
            model: makePiMessagesModel(),
            context: simpleContext(),
            options: PiMessagesOptions(apiKey: "test-key", httpClient: client)
        ).result()

        #expect(message.stopReason == .error)
        #expect(message.errorMessage == "Upstream failed")
        #expect(message.responseModel == "claude-opus-5-5")
        if case .thinking(let thought) = message.content.first {
            #expect(thought.thinkingSignature == "enc-sig")
            #expect(thought.redacted == true)
        } else {
            Issue.record("Expected thinking block")
        }
    }

    @Test func errorsWhenNoApiKeyProvided() async {
        let message = await streamPiMessages(model: makePiMessagesModel(), context: simpleContext()).result()
        #expect(message.stopReason == .error)
        #expect(message.errorMessage?.contains("No API key provided") == true)
    }

    @Test func rejectsInvalidContentIndexes() async {
        let cases: [[String]] = [
            [#"{"type":"text_start","contentIndex":4294967000}"#],
            [#"{"type":"text_start","contentIndex":"__proto__"}"#],
            [#"{"type":"text_start","contentIndex":0}"#, #"{"type":"toolcall_end","contentIndex":"__proto__","toolCall":{"polluted":true}}"#],
            [#"{"type":"text_delta","contentIndex":0,"delta":"x"}"#],
        ]
        for badEvents in cases {
            let events = [#"{"type":"start"}"#] + badEvents + [#"{"type":"done","reason":"stop","usage":\#(sampleUsageJSON)}"#]
            let client = PiMessagesMockHTTPClient { _ in
                ProviderHTTPResponse(statusCode: 200, headers: ["content-type": "text/event-stream"], body: sseData(events))
            }
            let message = await streamPiMessages(
                model: makePiMessagesModel(),
                context: simpleContext(),
                options: PiMessagesOptions(apiKey: "test-key", httpClient: client)
            ).result()
            #expect(message.stopReason == .error)
            #expect(message.errorMessage?.contains("Invalid contentIndex") == true)
        }
    }

    @Test func errorsWhenStreamEndsWithoutTerminalEvent() async {
        let client = PiMessagesMockHTTPClient { _ in
            ProviderHTTPResponse(
                statusCode: 200,
                headers: ["content-type": "text/event-stream"],
                body: sseData([
                    #"{"type":"start"}"#,
                    #"{"type":"text_start","contentIndex":0}"#,
                    #"{"type":"text_delta","contentIndex":0,"delta":"partial"}"#,
                ])
            )
        }
        let message = await streamPiMessages(
            model: makePiMessagesModel(),
            context: simpleContext(),
            options: PiMessagesOptions(apiKey: "test-key", httpClient: client)
        ).result()
        #expect(message.stopReason == .error)
        #expect(message.errorMessage?.contains("stream ended without a terminal event") == true)
    }

    @Test func resolvesLegacyLongCacheRetentionEnvAndBuiltinRegistration() async throws {
        let client = PiMessagesMockHTTPClient { _ in
            ProviderHTTPResponse(
                statusCode: 200,
                headers: ["content-type": "text/event-stream"],
                body: sseData([#"{"type":"done","reason":"stop","usage":\#(sampleUsageJSON)}"#])
            )
        }
        ensureBuiltInProviders()
        #expect(getApiProvider(.piMessages) != nil)
        #expect(getEnvApiKey(provider: .radius, env: ["RADIUS_API_KEY": "r-key"]) == "r-key")

        let message = try await streamSimple(
            model: makePiMessagesModel(),
            context: Context(messages: [.user(UserMessage(content: .text("Hi"), timestamp: 1))]),
            options: SimpleStreamOptions(env: ["PI_CACHE_RETENTION": "long", "RADIUS_API_KEY": "r-key"], httpClient: client)
        ).result()
        #expect(message.stopReason == .stop)
        let req = try #require(client.requests.withLock { $0.first })
        #expect(req.headers["authorization"] == "Bearer r-key")
        let body = try #require(try JSONSerialization.jsonObject(with: req.body) as? [String: Any])
        let options = try #require(body["options"] as? [String: Any])
        #expect(options["cacheRetention"] as? String == "long")
    }
}
