import Foundation
import Testing
@testable import PiSwiftAI

private final class PiImageMockHTTPClient: ProviderHTTPClient, Sendable {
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

private let sampleImageModel = ImageModel(
    id: "nano-banana",
    name: "Nano Banana",
    api: .piImage,
    provider: "radius",
    baseUrl: "https://radius.example/v1",
    input: [.text, .image],
    output: [.image, .text],
    cost: ModelCost(input: 0.3, output: 2.5, cacheRead: 0.03, cacheWrite: 0.083333)
)

private let sampleImageContext = ImagesContext(input: [.text(TextContent(text: "A red fox in the snow"))])

@Suite("Pi Image")
struct PiImageProviderTests {
    @Test func postsCanonicalContextAndReturnsOutputWithAuthoritativeCost() async throws {
        let responseBody = """
        {
          "output": [
            { "type": "text", "text": "Here is your fox." },
            { "type": "image", "data": "iVBORw0KGgo=", "mimeType": "image/png" }
          ],
          "usage": {
            "input": 15,
            "output": 1290,
            "cacheRead": 0,
            "cacheWrite": 0,
            "reasoning": 200,
            "imageOutput": 1000,
            "totalTokens": 1305,
            "cost": {
              "input": 0.0000045,
              "output": 0.003225,
              "cacheRead": 0,
              "cacheWrite": 0,
              "total": 0.0032295,
              "totalFromProvider": true
            }
          },
          "responseId": "gen-img-1"
        }
        """
        let client = PiImageMockHTTPClient { _ in
            ProviderHTTPResponse(statusCode: 200, headers: ["content-type": "application/json"], body: Data(responseBody.utf8))
        }

        let result = await generateImages(
            model: sampleImageModel,
            context: sampleImageContext,
            options: ImagesOptions(
                aspectRatio: "16:9",
                size: "2K",
                sessionId: "sess-1",
                apiKey: "radius-key",
                httpClient: client,
                metadata: ["tag": AnyCodable("demo")]
            )
        )

        let calls = client.calls.withLock { $0 }
        #expect(calls.count == 1)
        #expect(calls[0].url == "https://radius.example/v1/image")
        #expect(calls[0].method == "POST")
        let body = try #require(try JSONSerialization.jsonObject(with: calls[0].body) as? [String: Any])
        #expect(body["model"] as? String == "nano-banana")
        let options = try #require(body["options"] as? [String: Any])
        #expect(options["aspectRatio"] as? String == "16:9")
        #expect(options["size"] as? String == "2K")
        #expect(options["sessionId"] as? String == "sess-1")
        #expect((options["metadata"] as? [String: Any])?["tag"] as? String == "demo")

        #expect(result.stopReason == .stop)
        #expect(result.responseId == "gen-img-1")
        #expect(result.output.count == 2)
        #expect(result.usage?.reasoning == 200)
        #expect(result.usage?.imageOutput == 1000)
        #expect(result.usage?.cost.total == 0.0032295)
        #expect(result.usage?.cost.totalFromProvider == true)
    }

    @Test func calculatesCostFromCatalogWhenUsageOmitsCost() async {
        let client = PiImageMockHTTPClient { _ in
            ProviderHTTPResponse(
                statusCode: 200,
                headers: ["content-type": "application/json"],
                body: Data(#"{"output":[{"type":"image","data":"AAAA","mimeType":"image/png"}],"usage":{"input":1000,"output":2000,"cacheRead":0,"cacheWrite":0,"totalTokens":3000}}"#.utf8)
            )
        }
        let result = await generateImagesPiImage(
            model: sampleImageModel,
            context: sampleImageContext,
            options: ImagesOptions(apiKey: "radius-key", httpClient: client)
        )
        #expect(result.stopReason == .stop)
        #expect(abs((result.usage?.cost.input ?? 0) - 0.0003) < 1e-9)
        #expect(abs((result.usage?.cost.output ?? 0) - 0.005) < 1e-9)
        #expect(abs((result.usage?.cost.total ?? 0) - 0.0053) < 1e-9)
        #expect(result.usage?.reasoning == nil)
        #expect(result.usage?.imageOutput == nil)
    }

    @Test func acceptsProviderCostWithoutTokenCounts() async {
        let client = PiImageMockHTTPClient { _ in
            ProviderHTTPResponse(
                statusCode: 200,
                headers: ["content-type": "application/json"],
                body: Data(#"{"output":[{"type":"image","data":"AAAA","mimeType":"image/png"}],"usage":{"cost":{"input":0,"output":0.04,"cacheRead":0,"cacheWrite":0,"total":0.04,"totalFromProvider":true}}}"#.utf8)
            )
        }
        let result = await generateImagesPiImage(
            model: sampleImageModel,
            context: sampleImageContext,
            options: ImagesOptions(apiKey: "radius-key", httpClient: client)
        )
        #expect(result.stopReason == .stop)
        #expect(result.usage?.cost.total == 0.04)
        #expect(result.usage?.cost.totalFromProvider == true)
    }

    @Test func returnsErrorOnBackendErrorEnvelopeAndOnResponseEvenIfBodyFails() async {
        let errClient = PiImageMockHTTPClient { _ in
            ProviderHTTPResponse(
                statusCode: 402,
                headers: ["content-type": "application/json"],
                body: Data(#"{"error":{"message":"Insufficient credits","code":"insufficient_credits"}}"#.utf8)
            )
        }
        let errResult = await generateImagesPiImage(
            model: sampleImageModel,
            context: sampleImageContext,
            options: ImagesOptions(apiKey: "radius-key", httpClient: errClient, maxRetries: 0)
        )
        #expect(errResult.stopReason == .error)
        #expect(errResult.output.isEmpty)
        #expect(errResult.errorMessage?.contains("Insufficient credits") == true)

        struct BodyFailure: Error {}
        let failingBodyClient = PiImageMockHTTPClient { _ in
            ProviderHTTPResponse(
                statusCode: 503,
                headers: ["retry-after": "7"],
                body: AsyncThrowingStream { $0.finish(throwing: BodyFailure()) }
            )
        }
        let observed = LockedState<ResponseSnapshot?>(nil)
        let bodyResult = await generateImagesPiImage(
            model: sampleImageModel,
            context: sampleImageContext,
            options: ImagesOptions(
                apiKey: "radius-key",
                httpClient: failingBodyClient,
                onResponse: { snapshot in observed.withLock { $0 = snapshot } },
                maxRetries: 0
            )
        )
        #expect(bodyResult.stopReason == .error)
        #expect(observed.withLock { $0?.statusCode } == 503)
        #expect(observed.withLock { $0?.headers["retry-after"] } == "7")
    }

    @Test func rejectsMalformedOutputBlocksAndTextOnlyImageInputAndAbort() async {
        let badClient = PiImageMockHTTPClient { _ in
            ProviderHTTPResponse(
                statusCode: 200,
                headers: ["content-type": "application/json"],
                body: Data(#"{"output":[{"type":"image","data":"","mimeType":"image/png"}]}"#.utf8)
            )
        }
        let badResult = await generateImagesPiImage(
            model: sampleImageModel,
            context: sampleImageContext,
            options: ImagesOptions(apiKey: "radius-key", httpClient: badClient)
        )
        #expect(badResult.stopReason == .error)
        #expect(badResult.errorMessage?.contains("invalid image block") == true)

        let textOnly = ImageModel(
            id: "text-only", name: "Text Only", api: .piImage, provider: "radius",
            baseUrl: "https://radius.example/v1", input: [.text], output: [.image],
            cost: sampleImageModel.cost
        )
        let imageInput = ImagesContext(input: [.image(ImageContent(data: "AAAA", mimeType: "image/png"))])
        let rejected = await generateImagesPiImage(
            model: textOnly,
            context: imageInput,
            options: ImagesOptions(apiKey: "radius-key", httpClient: badClient)
        )
        #expect(rejected.stopReason == .error)
        #expect(rejected.errorMessage?.contains("does not support image input") == true)

        let signal = CancellationToken()
        signal.cancel()
        let aborted = await generateImagesPiImage(
            model: sampleImageModel,
            context: sampleImageContext,
            options: ImagesOptions(signal: signal, apiKey: "radius-key", httpClient: badClient)
        )
        #expect(aborted.stopReason == .aborted)
        #expect(aborted.output.isEmpty)
    }
}
