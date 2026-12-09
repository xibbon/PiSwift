import Foundation
import PiSwiftAI
import PiSwiftCodingAgent
import Testing

private actor CatalogRequestClient: ProviderHTTPClient {
    let body: Data
    private(set) var requests: [URLRequest] = []

    init(_ json: String) {
        body = Data(json.utf8)
    }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        requests.append(request)
        return ProviderHTTPResponse(statusCode: 200, body: body)
    }
}

private func catalogRegistry(for provider: String) -> ModelRegistry {
    let auth = AuthStorage(":memory:")
    auth.set(provider, credential: .apiKey(ApiKeyCredential(key: "test")))
    return ModelRegistry(auth, modelsStore: InMemoryModelsStore(), networkEnabled: false)
}

private func checkClassifier(_ provider: String, _ id: String, _ window: Int, _ url: String) async throws {
    let registry = catalogRegistry(for: provider)
    guard case .classifier(let model)? = registry.getModelOfType(.classifier, provider: provider, modelId: id) else {
        Issue.record("Missing classifier \(provider)/\(id)")
        return
    }
    #expect(registry.find(provider, id) == nil)
    #expect(model.api == .typesafeSystemOne)
    #expect(model.contextWindow == window)
    #expect(model.input == [.text, .image])
    #expect(model.compat?.imageInput == .stateImageURLs)
    #expect(model.compat?.sendImageOptInHeader == false)
    let client = CatalogRequestClient(#"{"answers":{"circle":{"type":"noul","noul":0.8}}}"#)
    let context = ClassifierContext(state: ["text": AnyCodable("Check the shape")],
        questions: ["circle": .bool(instructions: "Is this a circle?", trueCriterion: "Circle", falseCriterion: "Other")],
        images: [ImageContent(data: "aGk=", mimeType: "image/png")])
    let result = await registry.classify(model, context: context, options: ClassifierOptions(httpClient: client))
    #expect(result.stopReason == .stop)
    let requests = await client.requests
    #expect(requests.count == 1)
    let request = try #require(requests.first)
    #expect(request.httpMethod == "POST")
    #expect(request.url?.absoluteString == url)
    #expect(request.value(forHTTPHeaderField: "TypeSafe-Danger-Zone-Images") == nil)
    let data = try #require(request.httpBody)
    let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(payload["model"] as? String == id)
    let state = try #require(payload["state"] as? [[String: Any]])
    #expect(state.count == 2)
    #expect(state.first?["type"] as? String == "image_url")
    #expect((state.first?["image_url"] as? [String: String])?["url"] == "data:image/png;base64,aGk=")
    #expect(state.last?["text"] as? String == "Check the shape")
    guard case .bool(let probability)? = result.answers["circle"] else {
        Issue.record("Expected a Boolean answer from \(provider)/\(id)")
        return
    }
    #expect(probability == 0.8)
}

@Suite(.timeLimit(.minutes(1)))
struct CatalogV180RegistryTests {
    @Test(arguments: [
        ("black-forest-labs/flux-3-image", ImageApi.openrouterImages, "/api/v1/images"),
        ("google/gemini-3-pro-image", ImageApi.openrouterChatImages, "/api/v1/chat/completions"),
    ])
    func openRouterImageDispatch(_ id: String, _ api: ImageApi, _ path: String) async throws {
        let model = try #require(getImageModel(provider: "openrouter", modelId: id))
        #expect(model.api == api)
        let response = api == .openrouterImages
            ? #"{"data":[{"b64_json":"aGk=","media_type":"image/png"}]}"#
            : #"{"choices":[{"message":{"images":[{"image_url":{"url":"data:image/png;base64,aGk="}}]}}]}"#
        let client = CatalogRequestClient(response)
        let registry = catalogRegistry(for: "openrouter")
        let result = await registry.generateImages(model, context: ImagesContext(input: [.text(TextContent(text: "Draw a circle"))]),
            options: ImagesOptions(httpClient: client))
        #expect(result.stopReason == .stop)
        #expect(result.api == api)
        let requests = await client.requests
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.url?.absoluteString == "https://openrouter.ai" + path)
        #expect(request.httpMethod == "POST")
        let data = try #require(request.httpBody)
        let payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(payload["model"] as? String == id)
        guard case .image(let image)? = result.output.first else {
            Issue.record("Expected an image from the provider")
            return
        }
        #expect(image.data == "aGk=")
    }

    @Test(arguments: [
        ("jev-1.13", 64_000), ("jev-1.13-free", 64_000), ("jev-1.14", 64_000),
        ("gemini-decision-1", 262_144), ("gpt-6-luna-decision", 922_000),
    ])
    func zenClassifierDispatch(_ id: String, _ window: Int) async throws {
        try await checkClassifier("opencode", id, window, "https://opencode.ai/inference/systemone/v1/systemone")
    }

    @Test(arguments: [("jev-1.14", 64_000), ("gemini-decision-1", 262_144), ("gpt-6-luna-decision", 922_000)])
    func goClassifierDispatch(_ id: String, _ window: Int) async throws {
        try await checkClassifier("opencode-go", id, window, "https://opencode.ai/inference/go/systemone/v1/systemone")
    }

    @Test(arguments: [
        ("decision-models/baseten-bison-latest", 135_168), ("decision-models/baseten-elephant-9b-latest", 16_384),
        ("decision-models/baseten-groundhog-latest", 16_384), ("decision-models/baseten-joey-2b-latest", 16_384),
        ("decision-models/baseten-mammoth-27b-latest", 16_384),
    ])
    func basetenClassifierDispatch(_ id: String, _ window: Int) async throws {
        try await checkClassifier("baseten", id, window, "https://inference.baseten.co/v1/systemone")
    }
}
