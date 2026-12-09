import Foundation
import Testing
@testable import PiSwiftAI

let openRouterChatImageFixture = ImageModel(
    id: "google/gemini-3-pro-image-preview", name: "Gemini 3 Pro Image Preview",
    api: .openrouterChatImages, provider: "openrouter", baseUrl: "https://openrouter.ai/api/v1",
    input: [.image, .text], output: [.image, .text],
    cost: ModelCost(input: 2, output: 12, cacheRead: 0.2, cacheWrite: 0.375, imageOutput: 120)
)

private let fluxImage = ImageModel(
    id: "black-forest-labs/flux-3-image", name: "Black Forest Labs: FLUX 3 Image",
    api: .openrouterImages, provider: "openrouter", baseUrl: "https://openrouter.ai/api/v1///",
    input: [.text, .image], output: [.image],
    cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, imageOutput: 9.82)
)
private let dogPrompt = ImagesContext(input: [.text(TextContent(text: "Generate a dog"))])

struct ImageFixtureSessionClient: ProviderHTTPClient {
    let session: URLSession

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        let (data, response) = try await session.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        return ProviderHTTPResponse(statusCode: http.statusCode, headers: responseHeaders(http), body: data)
    }
}

// Each mock session carries its own response, so parallel requests use independent fixtures.
private final class ImageFixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url,
              let status = request.value(forHTTPHeaderField: "X-Fixture-Status").flatMap(Int.init),
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                             headerFields: ["retry-after-ms": "0"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let encoded = request.value(forHTTPHeaderField: "X-Fixture-Body") ?? ""
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(base64Encoded: encoded) ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
}

private actor ImageFixtureHTTP: ProviderHTTPClient {
    private(set) var requests: [URLRequest] = []
    let session: URLSession
    let status: Int
    let encodedBody: String

    init(_ body: String, status: Int = 200) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImageFixtureProtocol.self]
        self.status = status
        encodedBody = Data(body.utf8).base64EncodedString()
        session = URLSession(configuration: configuration)
    }

    deinit { session.invalidateAndCancel() }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        requests.append(request)
        var mockRequest = request
        mockRequest.setValue(String(status), forHTTPHeaderField: "X-Fixture-Status")
        mockRequest.setValue(encodedBody, forHTTPHeaderField: "X-Fixture-Body")
        return try await ImageFixtureSessionClient(session: session).send(mockRequest)
    }
}

// openrouter-images.test.ts:18, "posts prompt, options, and input_references to POST /api/v1/images and parses inline images and usage".
@Test func dedicatedImageRequestAndReportedUsage() async throws {
    let client = ImageFixtureHTTP(#"""
        {"created":1790885807,"data":[{"b64_json":"ZmFrZS1wbmc=","media_type":"image/png"}],
         "usage":{"prompt_tokens":12,"completion_tokens":4175,"total_tokens":4187,"cost":0.041}}
        """#)
    let context = ImagesContext(input: [
        .text(TextContent(text: "Generate a dog")),
        .image(ImageContent(data: "/9j/4AAQ", mimeType: "image/jpeg")),
    ])
    let options = ImagesOptions(aspectRatio: "16:9", size: "2K", apiKey: "test", httpClient: client, onPayload: { snapshot in
        var payload = try #require(JSONSerialization.jsonObject(with: Data(snapshot.json.utf8)) as? [String: Any])
        payload["provider"] = ["data_collection": "deny"]
        return PayloadSnapshot(json: String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self))
    })
    let result = await generateImagesOpenRouter(model: fluxImage, context: context, options: options)
    #expect(result.stopReason == .stop)
    #expect(result.responseId == nil)
    #expect(result.usage?.input == 12)
    #expect(result.usage?.output == 4175)
    #expect(result.usage?.totalTokens == 4187)
    #expect(result.usage?.imageOutput == nil)
    #expect(result.usage?.cost.total == 0.041)
    #expect(result.usage?.cost.totalFromProvider == true)
    #expect(result.output.count == 1)
    guard case .image(let image) = result.output.first else {
        Issue.record("Expected one image")
        return
    }
    #expect(image.mimeType == "image/png")
    #expect(image.data == "ZmFrZS1wbmc=")

    let requests = await client.requests
    #expect(requests.count == 1)
    let request = try #require(requests.first)
    #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/images")
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test")
    let data = try #require(request.httpBody)
    let payload = try #require(JSONSerialization.jsonObject(with: data) as? NSDictionary)
    let expected: NSDictionary = [
        "model": fluxImage.id, "prompt": "Generate a dog", "response_format": "b64_json",
        "aspect_ratio": "16:9", "resolution": "2K",
        "input_references": [["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,/9j/4AAQ"]]],
        "provider": ["data_collection": "deny"],
    ]
    #expect(payload == expected)
}

// openrouter-chat-images.test.ts:88 and openrouter-images.test.ts:78, "passes through abort signal and returns aborted result".
@Test(arguments: [openRouterChatImageFixture, fluxImage])
private func cancelledImageRequestReturnsAborted(_ model: ImageModel) async {
    let signal = CancellationToken()
    signal.cancel()
    let hooks = LockedState<[String]>([])
    let options = ImagesOptions(signal: signal, apiKey: "test", httpClient: ImageFixtureHTTP("{}"),
        onPayload: { _ in hooks.withLock { $0.append("payload") }; return nil },
        onResponse: { _ in hooks.withLock { $0.append("response") } })
    let adapter: ImageApiFunction = model.api == .openrouterImages ? generateImagesOpenRouter : generateChatImagesOpenRouter
    let result = await adapter(model, dogPrompt, options)
    #expect(result.stopReason == .aborted)
    #expect(result.errorMessage == "Request aborted")
    #expect(hooks.withLock { $0 } == ["payload"])
}

// openrouter-chat-images.test.ts:371, "does not retry failed requests when maxRetries is omitted".
// openrouter-images.test.ts:97, "returns stopReason error on HTTP failure without retrying by default, on empty data, and on a missing media type".
@Test(arguments: [openRouterChatImageFixture, fluxImage])
private func failedImageRequestHasNoDefaultRetry(_ model: ImageModel) async {
    let body = #"{"error":{"message":"Resolution not supported"}}"#
    let client = ImageFixtureHTTP(body, status: 500)
    let adapter: ImageApiFunction = model.api == .openrouterImages ? generateImagesOpenRouter : generateChatImagesOpenRouter
    let result = await adapter(model, dogPrompt, ImagesOptions(apiKey: "test", httpClient: client))
    #expect(result.stopReason == .error)
    #expect(result.errorMessage == "500: " + body)
    #expect(await client.requests.count == 1)
}

// provider-error-body-passthrough.test.ts:12, "surfaces the HTTP body reason instead of an opaque status message (openrouter chat images)".
@Test func chatImageGatewayErrorPreservesHTTPBody() async {
    let body = #"{"error":"blocked by gateway WAF"}"#
    let result = await generateChatImagesOpenRouter(model: openRouterChatImageFixture, context: dogPrompt,
        options: ImagesOptions(apiKey: "test", httpClient: ImageFixtureHTTP(body, status: 403), maxRetries: 0))
    #expect(result.stopReason == .error)
    #expect(result.errorMessage == "403: " + body)
}

// openrouter-images.test.ts:97, empty data and a missing media type after a valid entry.
@Test func dedicatedImageParserDiscardsPartialOutput() async {
    let cases: [(String, String)] = [
        ("[]", "Provider returned an unexpected response"),
        ("{}", "Provider returned no images"),
        (#"{"data":[]}"#, "Provider returned no images"),
        (#"{"data":[null,{},{"b64_json":""}]}"#, "Provider returned no inline image data"),
        (#"{"data":[{"b64_json":"ZmFrZS1wbmc=","media_type":"image/png"},{"b64_json":"ZmFrZS1wbmc="}]}"#,
         "Provider returned an image without a media type"),
    ]
    for (body, error) in cases {
        let result = await generateImagesOpenRouter(model: fluxImage, context: dogPrompt,
            options: ImagesOptions(apiKey: "test", httpClient: ImageFixtureHTTP(body)))
        #expect(result.stopReason == .error)
        #expect(result.errorMessage == error)
        #expect(result.output.isEmpty)
        #expect(result.usage == nil)
    }
}

@Test func dedicatedImageParserKeepsUsageOnProviderError() async {
    let body = #"{"usage":{"cost":0,"is_byok":"unknown","total_tokens":17},"error":{"message":"  ","code":0}}"#
    let result = await generateImagesOpenRouter(model: fluxImage, context: dogPrompt,
        options: ImagesOptions(apiKey: "test", httpClient: ImageFixtureHTTP(body)))
    #expect(result.stopReason == .error)
    #expect(result.errorMessage == "Provider error (0)")
    #expect(result.usage?.cost.total == 0)
    #expect(result.usage?.cost.totalFromProvider == true)
    #expect(result.usage?.totalTokens == 17)
}

@Test func dedicatedImagePromptAndInlineData() async throws {
    let client = ImageFixtureHTTP(#"{"data":[{"b64_json":"data:image/jpeg;base64,first"},{"b64_json":"second","media_type":" image/png "}]}"#)
    let context = ImagesContext(input: [.text(TextContent(text: "  first")), .text(TextContent(text: "second  "))])
    let options = ImagesOptions(aspectRatio: "", size: "", apiKey: "test", httpClient: client)
    let result = await generateImagesOpenRouter(model: fluxImage, context: context, options: options)
    #expect(result.stopReason == .stop)
    #expect(result.output.count == 2)
    let images = result.output.compactMap { item -> ImageContent? in
        if case .image(let image) = item { return image }
        return nil
    }
    #expect(images.map(\.data) == ["first", "second"])
    #expect(images.map(\.mimeType) == ["image/jpeg", "image/png"])
    let request = try #require(await client.requests.first)
    let data = try #require(request.httpBody)
    let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: String])
    #expect(payload == ["model": fluxImage.id, "prompt": "first\n\nsecond", "response_format": "b64_json"])

    let blank = ImagesContext(input: [.text(TextContent(text: " \n")), .image(ImageContent(data: "abc", mimeType: "image/png"))])
    let failed = await generateImagesOpenRouter(model: fluxImage, context: blank, options: options)
    #expect(failed.stopReason == .error)
    #expect(failed.errorMessage == "Image generation request requires a text prompt")
    #expect(await client.requests.count == 1)
}

// fetch-option.test.ts:168, "uses fetch for image generation".
@Test func bothImageAdaptersUseInjectedHTTPClient() async {
    let client = ImageFixtureHTTP("{}")
    let options = ImagesOptions(apiKey: "test-key", httpClient: client, maxRetries: 0)
    _ = await generateChatImagesOpenRouter(model: openRouterChatImageFixture, context: dogPrompt, options: options)
    _ = await generateImagesOpenRouter(model: fluxImage, context: dogPrompt, options: options)
    #expect(await client.requests.map { $0.url?.path } == ["/api/v1/chat/completions", "/api/v1/images"])
}

// openrouter-chat-images.test.ts:117, "generateImages resolves the final assistant images result".
@Test func imageOnlyChatModelReturnsInlineImage() async throws {
    let model = ImageModel(id: "black-forest-labs/flux.2-pro", name: "FLUX.2 Pro", api: .openrouterChatImages,
        provider: "openrouter", baseUrl: "https://openrouter.ai/api/v1", input: [.text, .image], output: [.image],
        cost: ModelCost(input: 0.015, output: 0.03, cacheRead: 0, cacheWrite: 0))
    let client = ImageFixtureHTTP(#"{"id":"img-1","choices":[{"message":{"images":[null,{"image_url":"data:image/png;base64,ZmFrZS1wbmc="}]}}]}"#)
    let result = await generateImages(model: model, context: dogPrompt, options: ImagesOptions(apiKey: "test", httpClient: client))
    #expect(result.responseId == "img-1")
    #expect(result.stopReason == .stop)
    guard case .image(let image) = result.output.first else {
        Issue.record("Expected an inline image")
        return
    }
    #expect(image.mimeType == "image/png")
    #expect(image.data == "ZmFrZS1wbmc=")
    let data = try #require(await client.requests.first?.httpBody)
    let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(body["modalities"] as? [String] == ["image"])
    #expect(body["image_config"] == nil)
}

@Test func chatImageParserHandlesOptionalChoiceFields() async {
    for body in [#"{"id":"","choices":[{"finish_reason":"stop"}]}"#, #"{"choices":[{"message":null}]}"#] {
        let result = await generateChatImagesOpenRouter(model: openRouterChatImageFixture, context: dogPrompt,
            options: ImagesOptions(apiKey: "test", httpClient: ImageFixtureHTTP(body)))
        #expect(result.stopReason == .stop)
        #expect(result.output.isEmpty)
        #expect(result.responseId == nil)
        #expect(result.errorMessage == nil)
    }
    let cases = [
        ("[]", "Provider returned an unexpected response"),
        (#"{"error":{"message":"root"},"choices":[{"error":{"message":" choice "}}]}"#, "choice"),
        (#"{"error":{"code":true},"choices":[]}"#, "Provider returned no choices"),
    ]
    for (body, error) in cases {
        let result = await generateChatImagesOpenRouter(model: openRouterChatImageFixture, context: dogPrompt,
            options: ImagesOptions(apiKey: "test", httpClient: ImageFixtureHTTP(body)))
        #expect(result.stopReason == .error)
        #expect(result.errorMessage == error)
    }
}

@Test func imageHTTPErrorShowsEmptyAndTruncatedBody() async {
    let long = String(repeating: "x", count: 4003)
    for (body, message) in [(" \n", "OpenRouter Images returned 500"),
                            (long, "500: " + String(long.prefix(4000)) + "... [truncated 3 chars]")] {
        let result = await generateImagesOpenRouter(model: fluxImage, context: dogPrompt,
            options: ImagesOptions(apiKey: "test", httpClient: ImageFixtureHTTP(body, status: 500)))
        #expect(result.stopReason == .error)
        #expect(result.errorMessage == message)
    }
}

@Test func imageBillingRequiresCompleteBYOKAccounting() async {
    let charges: [(String, Double?)] = [
        (#""is_byok":true,"cost_details":{"upstream_inference_cost":0.5}"#, 0.625),
        (#""is_byok":true,"cost_details":{"upstream_inference_cost":null,"upstream_inference_prompt_cost":0.25,"upstream_inference_completions_cost":0.5}"#, 0.875),
        (#""is_byok":true,"cost_details":{"upstream_inference_prompt_cost":0.25,"upstream_inference_completions_cost":0.5}"#, nil),
        (#""is_byok":true,"cost_details":{"upstream_inference_cost":null,"upstream_inference_prompt_cost":-1,"upstream_inference_completions_cost":0.5}"#, nil),
    ]
    for (accounting, bill) in charges {
        let body = #"{"data":[{"b64_json":"data:image/png;base64,abc"}],"usage":{"completion_tokens":4,"cost":0.125,\#(accounting)}}"#
        let result = await generateImagesOpenRouter(model: fluxImage, context: dogPrompt,
            options: ImagesOptions(apiKey: "test", httpClient: ImageFixtureHTTP(body)))
        let estimate = 4 * 9.82 / 1_000_000
        #expect(result.usage?.cost.output == estimate)
        #expect(result.usage?.cost.total == (bill ?? estimate))
        #expect(result.usage?.cost.totalFromProvider == (bill != nil))
    }

    let body = #"{"choices":[{"message":{}}],"usage":{"cost":0.125,"prompt_tokens":-1,"completion_tokens":true,"total_tokens":23,"completion_tokens_details":{"reasoning_tokens":"7","image_tokens":-3}}}"#
    let result = await generateChatImagesOpenRouter(model: openRouterChatImageFixture, context: dogPrompt,
        options: ImagesOptions(apiKey: "test", httpClient: ImageFixtureHTTP(body)))
    #expect(result.usage?.input == 0)
    #expect(result.usage?.output == 0)
    #expect(result.usage?.reasoning == 0)
    #expect(result.usage?.imageOutput == nil)
    #expect(result.usage?.totalTokens == 23)
    #expect(result.usage?.cost.total == 0)
    #expect(result.usage?.cost.totalFromProvider == false)
}

private struct SlowImageHTTP: ProviderHTTPClient {
    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        try await Task.sleep(for: .seconds(10))
        return ProviderHTTPResponse(statusCode: 200, body: Data())
    }
}

@Test func imageHTTPTimeoutReportsAttemptDeadline() async {
    let result = await generateImagesOpenRouter(model: fluxImage, context: dogPrompt,
        options: ImagesOptions(apiKey: "test", httpClient: SlowImageHTTP(), timeoutMs: 5))
    #expect(result.stopReason == .error)
    #expect(result.errorMessage == "Request timed out after 5ms")
}

private struct FailedImageBodyHTTP: ProviderHTTPClient {
    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        ProviderHTTPResponse(statusCode: 502, headers: ["retry-after-ms": "0"],
            body: AsyncThrowingStream { $0.finish(throwing: URLError(.networkConnectionLost)) })
    }
}

@Test func imageReportsHeadersEvenWhenResponseBodyFails() async {
    let statuses = LockedState<[Int]>([])
    let client = FailedImageBodyHTTP()
    let result = await generateImagesOpenRouter(model: fluxImage, context: dogPrompt, options: ImagesOptions(
        apiKey: "test", httpClient: client, onResponse: { response in statuses.withLock { $0.append(response.statusCode) } }))
    #expect(result.stopReason == .error)
    #expect(statuses.withLock { $0 } == [502])
}

@Test func dedicatedImageHonorsExplicitRetries() async {
    let hooks = LockedState<[String]>([])
    let client = ImageFixtureHTTP("", status: 500)
    let options = ImagesOptions(apiKey: "test", httpClient: client,
        onPayload: { _ in hooks.withLock { $0.append("payload") }; return nil },
        onResponse: { response in hooks.withLock { $0.append(String(response.statusCode)) } },
        timeoutMs: 1000, maxRetries: 1)
    let result = await generateImagesOpenRouter(model: fluxImage, context: dogPrompt, options: options)
    #expect(result.errorMessage == "OpenRouter Images returned 500")
    #expect(await client.requests.count == 2)
    #expect(hooks.withLock { $0 } == ["payload", "500", "500"])
}
