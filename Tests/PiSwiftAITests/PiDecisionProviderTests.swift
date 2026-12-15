import Foundation
import Testing
@testable import PiSwiftAI

private final class PiDecisionMockHTTPClient: ProviderHTTPClient, Sendable {
    let calls = LockedState<[(url: String, method: String, body: Data)]>([])
    let handler: @Sendable (URLRequest) async throws -> ProviderHTTPResponse

    init(handler: @escaping @Sendable (URLRequest) async throws -> ProviderHTTPResponse) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        calls.withLock {
            $0.append((request.url?.absoluteString ?? "", request.httpMethod ?? "", request.httpBody ?? Data()))
        }
        return try await handler(request)
    }
}

private let sampleDecisionModel = ClassifierModel(
    id: "jev-latest",
    name: "Jev Latest",
    api: .piDecision,
    provider: "radius",
    baseUrl: "https://radius.example/v1",
    input: [.text],
    cost: ModelCost(input: 0.5, output: 1.5, cacheRead: 0, cacheWrite: 0),
    contextWindow: 262_144
)

private let sampleDecisionContext = ClassifierContext(
    state: ["message": AnyCodable("Looks good, ship it.")],
    questions: [
        "approved": .bool(instructions: "Does the user approve?", trueCriterion: "Approved", falseCriterion: "Not approved"),
        "sentiment": .choice(instructions: "What is the sentiment?", criteria: ["positive": "Positive", "negative": "Negative"]),
        "urgency": .score(instructions: "How urgent?", criteria: ["low", "medium", "high"]),
    ]
)

@Suite("Pi Decision")
struct PiDecisionProviderTests {
    @Test func postsCanonicalContextAndReturnsTypedAnswersWithAuthoritativeCost() async throws {
        let responseBody = """
        {
          "answers": {
            "approved": { "type": "bool", "probability": 0.96 },
            "sentiment": {
              "type": "choice",
              "choice": "positive",
              "probabilities": { "positive": 0.95, "negative": 0.05 },
              "confidence": 0.9
            },
            "urgency": { "type": "score", "score": 0.4, "confidence": 0.8 }
          },
          "usage": {
            "input": 120,
            "output": 3,
            "cacheRead": 0,
            "cacheWrite": 0,
            "totalTokens": 123,
            "cost": { "input": 0.0001, "output": 0.00001, "cacheRead": 0, "cacheWrite": 0, "total": 0.00011 }
          },
          "responseId": "gen-dec-1"
        }
        """
        let client = PiDecisionMockHTTPClient { _ in
            ProviderHTTPResponse(statusCode: 200, headers: ["content-type": "application/json"], body: Data(responseBody.utf8))
        }

        let result = await classify(
            model: sampleDecisionModel,
            context: sampleDecisionContext,
            options: ClassifierOptions(apiKey: "radius-key", httpClient: client, sessionId: "sess-1")
        )

        let calls = client.calls.withLock { $0 }
        #expect(calls.count == 1)
        #expect(calls[0].url == "https://radius.example/v1/decision")
        #expect(calls[0].method == "POST")
        let body = try #require(try JSONSerialization.jsonObject(with: calls[0].body) as? [String: Any])
        #expect(body["model"] as? String == "jev-latest")
        #expect((body["options"] as? [String: Any])?["sessionId"] as? String == "sess-1")

        #expect(result.stopReason == .stop)
        #expect(result.responseId == "gen-dec-1")
        #expect(result.usage?.input == 120)
        #expect(result.usage?.output == 3)
        #expect(result.usage?.totalTokens == 123)
        #expect(result.usage?.cost.total == 0.00011)
        if case .bool(let p) = result.answers["approved"] {
            #expect(p == 0.96)
        } else {
            Issue.record("Expected bool answer")
        }
        if case .choice(let choice, let probs, let confidence) = result.answers["sentiment"] {
            #expect(choice == "positive")
            #expect(probs == ["positive": 0.95, "negative": 0.05])
            #expect(confidence == 0.9)
        } else {
            Issue.record("Expected choice answer")
        }
        if case .score(let score, let confidence) = result.answers["urgency"] {
            #expect(score == 0.4)
            #expect(confidence == 0.8)
        } else {
            Issue.record("Expected score answer")
        }
    }

    @Test func returnsErrorOnBackendEnvelopeAndReportsOnResponseOnBodyFailure() async {
        let errClient = PiDecisionMockHTTPClient { _ in
            ProviderHTTPResponse(
                statusCode: 402,
                headers: ["content-type": "application/json"],
                body: Data(#"{"error":{"message":"Insufficient credits","code":"insufficient_credits"}}"#.utf8)
            )
        }
        let errResult = await classifyPiDecision(
            model: sampleDecisionModel,
            context: sampleDecisionContext,
            options: ClassifierOptions(apiKey: "radius-key", httpClient: errClient, maxRetries: 0)
        )
        #expect(errResult.stopReason == .error)
        #expect(errResult.answers.isEmpty)
        #expect(errResult.errorMessage?.contains("Insufficient credits") == true)

        struct BodyError: Error {}
        let failingBodyClient = PiDecisionMockHTTPClient { _ in
            ProviderHTTPResponse(
                statusCode: 503,
                headers: ["retry-after": "7"],
                body: AsyncThrowingStream { $0.finish(throwing: BodyError()) }
            )
        }
        let observed = LockedState<ResponseSnapshot?>(nil)
        let bodyResult = await classifyPiDecision(
            model: sampleDecisionModel,
            context: sampleDecisionContext,
            options: ClassifierOptions(
                apiKey: "radius-key",
                httpClient: failingBodyClient,
                onResponse: { snapshot, _ in observed.withLock { $0 = snapshot } },
                maxRetries: 0
            )
        )
        #expect(bodyResult.stopReason == .error)
        #expect(observed.withLock { $0?.statusCode } == 503)
        #expect(observed.withLock { $0?.headers["retry-after"] } == "7")
    }

    @Test func rejectsOutOfRangeProbabilitiesAndUnknownChoices() async {
        let cases: [(json: String, expected: String)] = [
            (
                #"{"answers":{"approved":{"type":"bool","probability":0.9},"sentiment":{"type":"choice","choice":"invented","probabilities":{"positive":0.9,"negative":0.1},"confidence":0.8},"urgency":{"type":"score","score":1,"confidence":0.5}}}"#,
                #"unknown choice "invented""#
            ),
            (
                #"{"answers":{"approved":{"type":"bool","probability":1.5},"sentiment":{"type":"choice","choice":"positive","probabilities":{"positive":0.9,"negative":0.1},"confidence":0.8},"urgency":{"type":"score","score":1,"confidence":0.5}}}"#,
                "out-of-range probability"
            ),
            (
                #"{"answers":{"approved":{"type":"bool","probability":0.9},"sentiment":{"type":"choice","choice":"positive","probabilities":{"positive":0.9,"bogus":0.1},"confidence":0.8},"urgency":{"type":"score","score":1,"confidence":0.5}}}"#,
                #"unknown choice "bogus""#
            ),
            (
                #"{"answers":{"approved":{"type":"bool","probability":0.9},"sentiment":{"type":"choice","choice":"positive","probabilities":{"positive":0.9,"negative":0.1},"confidence":0.8},"urgency":{"type":"score","score":5,"confidence":0.5}}}"#,
                "out-of-range score"
            ),
        ]

        for item in cases {
            let client = PiDecisionMockHTTPClient { _ in
                ProviderHTTPResponse(statusCode: 200, headers: ["content-type": "application/json"], body: Data(item.json.utf8))
            }
            let result = await classifyPiDecision(
                model: sampleDecisionModel,
                context: sampleDecisionContext,
                options: ClassifierOptions(apiKey: "radius-key", httpClient: client)
            )
            #expect(result.stopReason == .error)
            #expect(result.errorMessage?.contains(item.expected) == true)
        }
    }

    @Test func forwardsImagesWhenSupportedAndRejectsOnTextOnlyModel() async {
        let imageModel = ClassifierModel(
            id: "jev-latest", name: "Jev Latest", api: .piDecision, provider: "radius",
            baseUrl: "https://radius.example/v1", input: [.text, .image],
            cost: sampleDecisionModel.cost, contextWindow: 262_144
        )
        let validBody = #"{"answers":{"approved":{"type":"bool","probability":0.9},"sentiment":{"type":"choice","choice":"positive","probabilities":{"positive":0.9,"negative":0.1},"confidence":0.8},"urgency":{"type":"score","score":1,"confidence":0.5}}}"#
        let client = PiDecisionMockHTTPClient { _ in
            ProviderHTTPResponse(statusCode: 200, headers: ["content-type": "application/json"], body: Data(validBody.utf8))
        }
        let ctxWithImages = ClassifierContext(
            state: sampleDecisionContext.state,
            questions: sampleDecisionContext.questions,
            images: [ImageContent(data: "AAAA", mimeType: "image/png")]
        )

        let ok = await classifyPiDecision(
            model: imageModel,
            context: ctxWithImages,
            options: ClassifierOptions(apiKey: "radius-key", httpClient: client)
        )
        #expect(ok.stopReason == .stop)
        #expect(client.calls.withLock { $0.count } == 1)

        let rejected = await classifyPiDecision(
            model: sampleDecisionModel,
            context: ctxWithImages,
            options: ClassifierOptions(apiKey: "radius-key", httpClient: client)
        )
        #expect(rejected.stopReason == .error)
        #expect(rejected.errorMessage?.contains("does not support image input") == true)
        #expect(client.calls.withLock { $0.count } == 1)
    }
}
