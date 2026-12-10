import Foundation
import Testing
@testable import PiSwiftAI

private actor InteractionsTransport: ProviderHTTPClient {
    let responses: [ProviderHTTPResponse]
    var requests: [URLRequest] = []

    init(_ responses: [ProviderHTTPResponse]) { self.responses = responses }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        requests.append(request)
        return try #require(responses.dropFirst(requests.count - 1).first)
    }
}

@Suite struct GoogleInteractionsTransportTests {
    @Test(arguments: [true, false]) func distinguishesMissingAndEmptyBodies(_ missing: Bool) async throws {
        let response = missing ? ProviderHTTPResponse(statusCode: 200) : ProviderHTTPResponse(statusCode: 200, body: Data())
        let client = InteractionsTransport([response])
        let options = GoogleInteractionsOptions(httpClient: client, headers: ["Authorization": "Bearer fixture"])
        let stream = streamGoogleInteractions(model: interactionsModel, context: normalizeContext(Context(messages: [])), options: options)
        var starts = 0
        for await event in stream {
            if case .start = event { starts += 1 }
        }
        let result = await stream.result()
        #expect(starts == (missing ? 0 : 1))
        #expect(result.stopReason == .error)
        #expect(result.errorMessage == (missing ? "google-ai-ultra response has no body" : "Google stream ended before interaction.completed"))
    }

    @Test func requiresAuthorizationInOptionHeaders() async throws {
        let model = interactionsModel
        let client = InteractionsTransport([])
        let options = GoogleInteractionsOptions(apiKey: "fixture-key", httpClient: client)
        let message = await streamGoogleInteractions(model: model, context: normalizeContext(Context(messages: [])), options: options).result()
        #expect(message.stopReason == .error)
        #expect(message.errorMessage == "No credentials for provider: google-ai-ultra")
        #expect(await client.requests.isEmpty)
        #expect(!getProviders().contains(.googleAIUltra))
        #expect(getBuiltinProviderAuth("google-ai-ultra") == nil)
    }

    @Test(arguments: [false, true]) func convertsUserAndToolImages(_ vision: Bool) async throws {
        let id = "custom-model"
        let model = Model(id: id, name: id, api: .googleInteractions, provider: "google-ai-ultra",
            baseUrl: "https://example.invalid", reasoning: false, input: vision ? [.text, .image] : [.text],
            cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0), contextWindow: 8192, maxTokens: 100)
        let image = ContentBlock.image(ImageContent(data: "AQ==", mimeType: "image/png"))
        let blocks: [ContentBlock] = [.text(TextContent(text: "before")), image, image, .text(TextContent(text: "after"))]
        let result = ToolResultMessage(toolCallId: "c", toolName: "read", content: blocks, isError: true)
        let context = Context(messages: [.user(UserMessage(content: .blocks(blocks))), .toolResult(result)])
        let client = InteractionsTransport([ProviderHTTPResponse(statusCode: 200, body: Data())])
        let options = GoogleInteractionsOptions(httpClient: client, headers: ["Authorization": ""], toolChoice: .any)
        _ = await streamGoogleInteractions(model: model, context: normalizeContext(context), options: options).result()
        let data = try #require(await client.requests.first?.httpBody)
        let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(payload["generation_config"] == nil)
        let steps = try #require(payload["input"] as? [[String: Any]])
        let user = try #require(steps.first?["content"] as? [[String: String]])
        let tool = try #require(steps.last)
        #expect(tool["is_error"] as? Bool == true)
        if vision {
            let part = ["type": "image", "data": "AQ==", "mime_type": "image/png"]
            #expect(user == [["type": "text", "text": "before"], part, part, ["type": "text", "text": "after"]])
            #expect(tool["result"] as? [[String: String]] == [["type": "text", "text": "before\nafter"], part, part])
        } else {
            #expect(user.map { $0["text"] } == ["before", "(image omitted: model does not support images)", "after"])
            #expect(tool["result"] as? String == "before\n(tool image omitted: model does not support images)\nafter")
        }
    }
}

// The registry suite serializes tests that temporarily replace the built-in routes.
extension ApiRegistryTests {
    @Test func googleInteractionsSimpleRouteAcceptsInjectedHTTP() async throws {
        let done = #"data: {"event_type":"interaction.completed","interaction":{"status":"completed"}}"#
        let client = InteractionsTransport([ProviderHTTPResponse(statusCode: 200, body: Data(done.utf8))])
        let message = try await streamSimple(model: interactionsModel, context: Context(messages: []),
            options: SimpleStreamOptions(httpClient: client, headers: ["Authorization": "Bearer fixture"])).result()
        #expect(message.stopReason == .stop)
        #expect(await client.requests.count == 1)
    }

    @Test func inspectsEachResponseAndReusesOnePayloadAcrossAttempts() async throws {
        let done = #"data: {"event_type":"interaction.completed","interaction":{"status":"completed"}}"#
        let client = InteractionsTransport([
            ProviderHTTPResponse(statusCode: 409, headers: ["retry-after": "0"], body: Data("busy".utf8)),
            ProviderHTTPResponse(statusCode: 200, body: Data(done.utf8))
        ])
        let sequence = LockedState<[String]>([])
        let replacement = #"{"model":"replacement"}"#
        let options = StreamOptions(identity: ClientIdentity(userAgent: .custom("default-agent")),
            httpClient: client, headers: ["aUtHoRiZaTiOn": "Bearer fixture", "USER-agent": "host-agent",
                "Accept": "text/event-stream, */*", "CONTENT-TYPE": "application/json;charset=utf-8"],
            onPayload: { _ in
                sequence.withLock { $0.append("payload") }
                return PayloadSnapshot(json: replacement)
            }, onResponse: { response in
                sequence.withLock { $0.append(String(response.statusCode)) }
            }, maxRetries: 1)
        let model = interactionsModel.with(baseUrl: "https://example.invalid/v1beta////")
        let message = try await stream(model: model, context: Context(messages: []), options: options).result()
        #expect(message.stopReason == .stop)
        #expect(sequence.withLock { $0 } == ["payload", "409", "200"])
        let requests = await client.requests
        #expect(requests.count == 2)
        for request in requests {
            #expect(request.url?.absoluteString == "https://example.invalid/v1beta/interactions:createPerUserQuota")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "authorization") == "Bearer fixture")
            #expect(request.value(forHTTPHeaderField: "user-agent") == "host-agent")
            #expect(request.value(forHTTPHeaderField: "accept") == "text/event-stream, */*")
            #expect(request.value(forHTTPHeaderField: "content-type") == "application/json;charset=utf-8")
            #expect(request.httpBody == Data(replacement.utf8))
        }
    }
}
