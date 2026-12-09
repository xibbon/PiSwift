import Foundation
import Testing
@testable import PiSwiftAI

private actor ImageV170Client: ProviderHTTPClient {
    private var response: Data
    private var requests: [URLRequest] = []
    init(_ json: String) { response = Data(json.utf8) }
    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        requests.append(request)
        return ProviderHTTPResponse(statusCode: 200, body: response)
    }
    func captured() -> [URLRequest] { requests }
}

private func imageV170Model(cost: ModelCost = .init(input: 2, output: 12,
    cacheRead: 0.2, cacheWrite: 0.375, imageOutput: 120)) -> ImageModel {
    ImageModel(id: "google/gemini-3-pro-image", name: "Gemini 3 Pro Image",
        api: .openrouterChatImages, provider: "openrouter", baseUrl: "https://openrouter.ai/api/v1",
        input: [.text, .image], output: [.image, .text], cost: cost)
}

private func imageV170Run(_ json: String, aspectRatio: String? = nil,
                          size: String? = nil, model: ImageModel = imageV170Model()) async -> (AssistantImages, ImageV170Client) {
    let client = ImageV170Client(json)
    let result = await generateChatImagesOpenRouter(model: model,
        context: ImagesContext(input: [.text(TextContent(text: "A compass rose"))]),
        options: ImagesOptions(aspectRatio: aspectRatio, size: size, apiKey: "test", httpClient: client, maxRetries: 0))
    return (result, client)
}

// openrouter-chat-images.test.ts:141, "maps aspectRatio and size options to OpenRouter image_config".
@Test func imageV170OptionsOnlyWhenNonempty() async throws {
    let response = #"{"id":"img-1","choices":[{"finish_reason":"stop","message":{"content":"ok"}}]}"#
    let (selected, client) = await imageV170Run(response, aspectRatio: "16:9", size: "2K")
    #expect(selected.stopReason == .stop)
    let request = try #require(await client.captured().first)
    let requestData = try #require(request.httpBody)
    let payload = try #require(JSONSerialization.jsonObject(with: requestData) as? [String: Any])
    #expect(payload["image_config"] as? [String: String] == ["aspect_ratio": "16:9", "image_size": "2K"])
    let (_, emptyClient) = await imageV170Run(response, aspectRatio: "", size: "")
    let emptyRequest = try #require(await emptyClient.captured().first)
    let emptyData = try #require(emptyRequest.httpBody)
    let emptyPayload = try #require(JSONSerialization.jsonObject(with: emptyData) as? [String: Any])
    #expect(emptyPayload["image_config"] == nil)
    // openrouter-chat-images.test.ts:117, "generateImages resolves the final assistant images result".
    let imageOnly = ImageModel(id: "google/gemini-2.5-flash-image", name: "Flash Image",
        api: .openrouterChatImages, provider: "openrouter", baseUrl: "https://openrouter.ai/api/v1",
        input: [.text], output: [.image], cost: imageV170Model().cost)
    let (_, imageOnlyClient) = await imageV170Run(response, model: imageOnly)
    let imageOnlyRequest = try #require(await imageOnlyClient.captured().first)
    let imageOnlyData = try #require(imageOnlyRequest.httpBody)
    let imageOnlyPayload = try #require(JSONSerialization.jsonObject(with: imageOnlyData) as? [String: Any])
    #expect(imageOnlyPayload["modalities"] as? [String] == ["image"])
    #expect(imageOnlyPayload["image_config"] == nil)
}

// openrouter-chat-images.test.ts:171, "returns stopReason error and preserves reported zero cost on OpenRouter finish_reason error".
@Test func imageV170FailureRetainsIdUsageAndZeroBill() async {
    let (result, _) = await imageV170Run(#"{"id":"gen-err-1","usage":{"prompt_tokens":12,"completion_tokens":556,"cost":0,"is_byok":false},"choices":[{"finish_reason":"error","native_finish_reason":null,"message":{"content":null}}]}"#)
    #expect(result.stopReason == .error)
    #expect(result.errorMessage == "Provider finish_reason: error")
    #expect(result.responseId == "gen-err-1")
    #expect(result.usage?.output == 556)
    #expect(result.usage?.cost.total == 0)
    #expect(result.usage?.cost.totalFromProvider == true)
    #expect(result.output.isEmpty)
}

// openrouter-chat-images.test.ts:218, "returns stopReason error when OpenRouter returns no choices or a choice error".
@Test func imageV170NoChoicesAndChoiceErrors() async {
    let cases: [(String, String)] = [
        (#"{"id":"empty","choices":[],"error":{"message":null,"code":null}}"#, "Provider returned no choices"),
        (#"{"id":"root","choices":[],"error":{"message":"  Root error  "}}"#, "Root error"),
        (#"{"id":"choice","error":{"message":"Top-level error"},"choices":[{"finish_reason":"error","error":{"message":"   ","code":""},"message":{"content":null}}]}"#, "Top-level error"),
        (#"{"id":"code","choices":[{"error":{"code":503},"message":{}}]}"#, "Provider error (503)"),
        (#"{"id":"native","choices":[{"finish_reason":"error","native_finish_reason":"MALFORMED_RESPONSE","message":{}}]}"#, "Provider finish_reason: error (native_finish_reason: MALFORMED_RESPONSE)"),
        // v1.8.0 openrouter-chat-images.ts:101 reads `message` only when it is an object: no error, empty output.
        (#"{"id":"missing-message","choices":[{"finish_reason":"stop"}]}"#, ""),
        (#"{"id":"end","choices":[{"finish_reason":"end","message":{"content":"ok"}}]}"#, "")
    ]
    for (json, message) in cases {
        let (result, _) = await imageV170Run(json)
        #expect(result.errorMessage == (message.isEmpty ? nil : message))
        #expect(result.stopReason == (message.isEmpty ? .stop : .error))
        #expect(result.responseId != nil)
    }
}

// openrouter-chat-images.test.ts:284, "applies OpenRouter reported usage.cost on successful image generation".
// openrouter-chat-images.test.ts:328, "reports reasoning and image tokens as subsets of output tokens".
@Test func imageV170CostAndTokenSplit() async {
    let (billed, _) = await imageV170Run(#"{"id":"billed","usage":{"prompt_tokens":15,"completion_tokens":1290,"cost":0.042,"is_byok":false},"choices":[{"finish_reason":"stop","message":{"images":[{"image_url":"data:image/png;base64,ZmFrZQ=="}]}}]}"#)
    #expect(billed.usage?.cost.total == 0.042)
    #expect(billed.usage?.cost.totalFromProvider == true)
    #expect(billed.usage?.reasoning == 0)
    #expect(billed.usage?.imageOutput == nil)
    let (split, _) = await imageV170Run(#"{"id":"split","usage":{"prompt_tokens":15,"completion_tokens":2290,"completion_tokens_details":{"reasoning_tokens":1000,"image_tokens":1120}},"choices":[{"finish_reason":"stop","message":{"content":null}}]}"#)
    #expect(split.usage?.output == 2290)
    #expect(split.usage?.reasoning == 1000)
    #expect(split.usage?.imageOutput == 1120)
    #expect(abs((split.usage?.cost.output ?? 0) - 0.14844) < 0.000000001)
    #expect(split.usage?.cost.totalFromProvider == false)
}

// image-model-data.test.ts:47-54, runtime price helper. The catalog data is P7.
@Test func imageV170PriceFallback() {
    #expect(openRouterImageCost(.init(prompt: "0.0000005", completion: "0.000003", imageOutput: "0.00006")).imageOutput == 60)
    #expect(openRouterImageCost(.init(completion: "0.000003", imageOutput: "bad")).imageOutput == 3)
    #expect(openRouterImageCost(.init(completion: "0.000003")).imageOutput == nil)
}
