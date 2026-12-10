import Foundation
import Testing
import PiSwiftAI
@testable import PiSwiftCodingAgent

private actor ReplayClient: ProviderHTTPClient {
    var body: Data?

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        body = request.httpBody
        let event = #"data: {"event_type":"interaction.completed","interaction":{"status":"completed"}}"#
        return ProviderHTTPResponse(statusCode: 200, body: Data(event.utf8))
    }
}

@Test func storedGoogleInteractionsAssistantReplaysWithItsOriginalIdentity() async throws {
    let json = """
    {"type":"session","version":3,"id":"test","timestamp":"2026-12-09T00:00:00Z","cwd":"/tmp"}
    {"type":"message","id":"a","parentId":null,"message":{"role":"assistant","api":"google-interactions","provider":"google-ai-ultra","model":"gemini-4-hydrogen","content":[{"type":"thinking","thinking":"","thinkingSignature":"signed"},{"type":"toolCall","id":"c","name":"read","arguments":{}}],"rawStopReason":"requires_action","stopReason":"toolUse","responseId":"i_1","timestamp":0}}
    """
    guard case .entry(.message(let entry)) = try #require(parseSessionEntries(json).last),
          case .assistant(let assistant) = entry.message else {
        Issue.record("Expected a stored assistant message")
        return
    }
    #expect(assistant.api == .googleInteractions)
    #expect(assistant.responseId == "i_1")
    #expect(assistant.rawStopReason == "requires_action")
    let encoded = try #require(codingAgentSessionEntryJSONObject(.message(entry))["message"] as? [String: Any])
    #expect(encoded["api"] as? String == "google-interactions")
    for id in [assistant.model, "different-model"] {
        let model = Model(id: id, name: id, api: .googleInteractions, provider: "google-ai-ultra",
            baseUrl: "https://example.invalid", reasoning: true, input: [.text],
            cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0), contextWindow: 8192, maxTokens: 512)
        let client = ReplayClient()
        let response = try await stream(model: model, context: Context(messages: [.assistant(assistant)]),
            options: StreamOptions(httpClient: client, headers: ["Authorization": "Bearer fixture"])).result()
        #expect(response.stopReason == .stop)
        let data = try #require(await client.body)
        let request = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let steps = try #require(request["input"] as? [[String: Any]])
        #expect(steps.map { $0["type"] as? String } == ["thought", "function_call", "function_result"])
        #expect(steps.first?["signature"] as? String == (id == assistant.model ? "signed" : "skip_thought_signature_validator"))
        #expect(steps.first?["summary"] == nil)
        #expect(steps.last?["result"] as? String == "No result provided")
        #expect(steps.last?["is_error"] as? Bool == true)
        #expect(request["previous_interaction_id"] == nil)
    }
}
