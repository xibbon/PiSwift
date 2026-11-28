import Foundation
import Testing
import PiSwiftAI
@testable import PiSwiftCodingAgent

private let copilotProvider = "github-copilot"
private let copilotChatId = "gpt-6-luna"
private let copilotLunaId = "gpt-6-luna-decisions"
private let copilotMicrosoftId = "microsoft-decision-1"
private let copilotToken = "tid=test;exp=9999999999;proxy-ep=proxy.business.githubcopilot.com;"

private struct CopilotClassifierFixture {
    let auth = AuthStorage(":memory:")
    let registry: ModelRegistry

    init() {
        registry = ModelRegistry(auth, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        registry.registerProvider(HookProviderConfig(
            provider: copilotProvider, api: .openAIResponses, baseUrl: "https://api.individual.githubcopilot.com",
            headers: [
                "Copilot-Integration-Id": "vscode-chat", "Editor-Version": "vscode/1.107.0",
                "Editor-Plugin-Version": "copilot-chat/0.35.0", "User-Agent": "GitHubCopilotChat/0.35.0",
            ],
            models: [
                .chat(HookProviderModel(id: copilotChatId)),
                .chat(HookProviderModel(id: "other-chat")),
                .classifier(HookProviderClassifierModel(
                    id: copilotLunaId, name: "GPT-6 Luna Decisions", api: .openAIDecisions, input: [.text, .image],
                    cost: ModelCost(input: 0.1, output: 0, cacheRead: 0.1, cacheWrite: 0.1, tiers: [
                        ModelCostTier(inputTokensAbove: 272_000, input: 0.2, output: 0, cacheRead: 0.2, cacheWrite: 0.2),
                    ]), contextWindow: 872_000
                )),
                .classifier(HookProviderClassifierModel(
                    id: copilotMicrosoftId, name: "Microsoft-Decision-1", api: .typesafeSystemOne,
                    cost: ModelCost(input: 0.042, output: 0, cacheRead: 0, cacheWrite: 0), contextWindow: 32_768
                )),
            ]
        ), sourceId: "copilot-classifier-test")
    }

    func setOAuth(classifierIds: [String]?) {
        auth.set(copilotProvider, credential: .oauth(OAuthCredential(
            access: copilotToken, refresh: "refresh", expires: Date().timeIntervalSince1970 * 1000 + 3_600_000,
            availableModelIds: [copilotChatId], availableClassifierModelIds: classifierIds
        )))
    }

    func classifier(_ id: String) throws -> ClassifierModel {
        let entry = registry.getModelOfType(.classifier, provider: copilotProvider, modelId: id)
        let model = entry.flatMap { entry -> ClassifierModel? in
            if case .classifier(let model) = entry { return model }
            return nil
        }
        return try #require(model)
    }
}

private actor CopilotClassifierClient: ProviderHTTPClient {
    let body: String
    var requests: [URLRequest] = []

    init(body: String) { self.body = body }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        requests.append(request)
        return ProviderHTTPResponse(statusCode: 200, body: Data(body.utf8))
    }
}

private func copilotClassifierContext(images: [ImageContent]? = nil) -> ClassifierContext {
    ClassifierContext(state: ["text": AnyCodable("Looks good")], questions: [
        "approved": .bool(instructions: "Does this express approval?", trueCriterion: "Approval", falseCriterion: "No approval"),
    ], images: images)
}

@Suite(.timeLimit(.minutes(1))) struct CopilotClassifierV170Tests {
    // github-copilot-oauth.test.ts:180 and classifier-models.test.ts:329.
    @Test(arguments: [nil, [], [copilotLunaId], [copilotMicrosoftId]] as [[String]?])
    func copilotAvailabilityKeepsChatAndClassifierCatalogsSeparate(ids: [String]?) async {
        let fixture = CopilotClassifierFixture()
        fixture.setOAuth(classifierIds: ids)
        let allClassifiers = [copilotLunaId, copilotMicrosoftId]
        let availableClassifiers = ids ?? allClassifiers

        #expect(fixture.registry.getModelsOfType(.classifier, provider: copilotProvider).map(\.id).sorted() == allClassifiers.sorted())
        #expect(fixture.registry.getAllModels(provider: copilotProvider).count == 4)
        #expect(fixture.registry.find(copilotProvider, copilotMicrosoftId) == nil)
        #expect(await fixture.registry.getAvailableOfType(.classifier, provider: copilotProvider).map(\.id).sorted() == availableClassifiers.sorted())
        #expect(await fixture.registry.getAvailableOfType(.chat, provider: copilotProvider).map(\.id) == [copilotChatId])
        #expect(await fixture.registry.getAllAvailable(provider: copilotProvider).map(\.id).sorted() == ([copilotChatId] + availableClassifiers).sorted())
        #expect(await fixture.registry.getAvailable().filter { $0.provider == copilotProvider }.map(\.id) == [copilotChatId])
    }

    @Test func copilotApiKeyAllowsClassifiersWithoutAnAccountCatalog() async {
        let fixture = CopilotClassifierFixture()
        fixture.auth.set(copilotProvider, credential: .apiKey(ApiKeyCredential(key: "secret")))
        #expect(await fixture.registry.getAvailableOfType(.classifier, provider: copilotProvider).map(\.id).sorted() == [copilotLunaId, copilotMicrosoftId])
    }

    // classifier-models.test.ts:290.
    @Test func copilotLunaSendsImagesToAccountDecisionsEndpoint() async throws {
        let fixture = CopilotClassifierFixture()
        fixture.setOAuth(classifierIds: [copilotLunaId])
        let model = try fixture.classifier(copilotLunaId)
        let client = CopilotClassifierClient(
            body: #"{"answers":[{"type":"predicate","name":"approved","probability":0.8}]}"#
        )
        let options = ClassifierOptions(httpClient: client)
        let context = copilotClassifierContext(images: [ImageContent(data: "aW1hZ2U=", mimeType: "image/png")])
        let result = await fixture.registry.classify(model, context: context, options: options)

        #expect(model.api == .openAIDecisions)
        #expect(model.contextWindow == 872_000)
        #expect(model.input == [.text, .image])
        #expect(result.stopReason == .stop)
        if case .bool(let probability) = result.answers["approved"] {
            #expect(probability == 0.8)
        } else {
            Issue.record("Expected a predicate answer")
        }
        let requests = await client.requests
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.url?.absoluteString == "https://api.business.githubcopilot.com/v1/decisions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(copilotToken)")
        #expect(request.value(forHTTPHeaderField: "Copilot-Integration-Id") == "vscode-chat")
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["model"] as? String == copilotLunaId)
        let input = try #require(body["input"] as? [[String: Any]])
        let parts = try #require(input.first?["content"] as? [[String: String]])
        #expect(parts == [
            ["type": "input_text", "text": #"{"text":"Looks good"}"#],
            ["type": "input_image", "image_url": "data:image/png;base64,aW1hZ2U="],
        ])
    }

    // classifier-models.test.ts:248. As upstream, the account list filters availability only (no direct-call guard).
    @Test(arguments: [nil, [copilotMicrosoftId]] as [[String]?])
    func copilotMicrosoftRoutesToAccountSystemOne(ids: [String]?) async throws {
        let fixture = CopilotClassifierFixture()
        fixture.setOAuth(classifierIds: ids)
        let model = try fixture.classifier(copilotMicrosoftId)
        let client = CopilotClassifierClient(body: #"{"answers":{"approved":{"type":"noul","noul":0.8}}}"#)
        let result = await fixture.registry.classify(model, context: copilotClassifierContext(), options: ClassifierOptions(httpClient: client))
        let requests = await client.requests
        #expect(result.stopReason == .stop)
        if case .bool(let probability) = result.answers["approved"] {
            #expect(probability == 0.8)
        } else {
            Issue.record("Expected a predicate answer")
        }
        #expect(requests.map { $0.url?.absoluteString } == ["https://api.business.githubcopilot.com/v1/systemone"])
        #expect(requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer \(copilotToken)")
        #expect(requests.first?.value(forHTTPHeaderField: "Editor-Version") == "vscode/1.107.0")
        #expect(requests.first?.value(forHTTPHeaderField: "Copilot-Integration-Id") == "vscode-chat")
    }
}

@Suite(.timeLimit(.minutes(1))) struct CopilotAuthStorageV170Tests {
    @Test(arguments: [nil, [], [copilotLunaId]] as [[String]?])
    func authJSONReadsAndPersistsOptionalClassifierList(ids: [String]?) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("copilot-auth-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("auth.json")
        var entry: [String: Any] = [
            "type": "oauth", "access": copilotToken, "refresh": "refresh", "expires": 2_000_000_000_000,
            "availableModelIds": [copilotChatId],
        ]
        entry["availableClassifierModelIds"] = ids
        try JSONSerialization.data(withJSONObject: [copilotProvider: entry]).write(to: path)

        let auth = AuthStorage(path.path)
        let stored = auth.get(copilotProvider)
        let credential = try #require(stored)
        if case .oauth(let oauth) = credential {
            #expect(oauth.availableModelIds == [copilotChatId])
            #expect(oauth.availableClassifierModelIds == ids)
        } else {
            Issue.record("Expected stored OAuth credentials")
        }
        auth.set(copilotProvider, credential: credential)
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: [String: Any]])
        #expect(json[copilotProvider]?["availableModelIds"] as? [String] == [copilotChatId])
        #expect(json[copilotProvider]?["availableClassifierModelIds"] as? [String] == ids)
        #expect((json[copilotProvider]?["availableClassifierModelIds"] != nil) == (ids != nil))
    }

    @Test func oauthRefreshReceivesAndPersistsClassifierCatalog() async {
        let backend = InMemoryAuthStorageBackend()
        let auth = AuthStorage(storage: backend)
        auth.set(copilotProvider, credential: .oauth(OAuthCredential(
            access: "expired", refresh: "refresh", expires: 0,
            availableModelIds: [copilotChatId], availableClassifierModelIds: [copilotLunaId]
        )))
        auth.setOAuthOverridesForTesting(OAuthOverrides(getOAuthApiKey: { provider, credentials in
            #expect(provider == .githubCopilot)
            #expect(credentials[copilotProvider]?.availableClassifierModelIds == [copilotLunaId])
            return (OAuthCredentials(
                refresh: "refresh", access: copilotToken, expires: 2_000_000_000_000,
                availableModelIds: [copilotChatId], availableClassifierModelIds: []
            ), copilotToken)
        }, oauthApiKey: nil))

        #expect(await auth.getApiKey(copilotProvider) == copilotToken)
        let reloaded = AuthStorage(storage: backend)
        if case .oauth(let oauth) = reloaded.get(copilotProvider) {
            #expect(oauth.availableClassifierModelIds == [])
            #expect(oauth.availableModelIds == [copilotChatId])
        } else {
            Issue.record("Expected refreshed OAuth credentials")
        }
    }
}
