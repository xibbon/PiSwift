import Foundation
import PiSwiftAI
import PiSwiftCodingAgent
import Testing

@Suite struct ModelCredentialLookupTests {
    // Upstream v1.8.0 credential-print.test.ts:41-53.
    @Test func environmentKeyQualifiesForModelLookup() async throws {
        let marker = "/tmp/pi-credential-command-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: marker) }
        let auth = AuthStorage.inMemory(["anthropic": .apiKey(ApiKeyCredential(key: "!touch \(marker)"))])
        let registry = ModelRegistry(auth, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        let env = ["OPENAI_API_KEY": "env-test-key"]
        let models = registry.credentialModels(matching: "openai/gpt-5.5", env: env)
        let model = try #require(models.first { $0.provider == "openai" })
        #expect(model.id == "gpt-5.5")
        #expect(await registry.credential(for: model, type: .apiKey, env: env) == "env-test-key")
        #expect(await registry.credential(for: model, type: .oauth, env: env) == nil)
        #expect(!FileManager.default.fileExists(atPath: marker))
    }

    @Test func modelsFileKeyQualifiesForModelLookup() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = """
        {"providers":{"custom":{
          "baseUrl":"https://example.invalid/v1","api":"openai-completions","apiKey":"file-test-key",
          "models":[{"id":"private-model","headers":{"Authorization":"Bearer unused-header"}}]
        }}}
        """
        try config.write(to: dir.appendingPathComponent("models.json"), atomically: true, encoding: .utf8)
        let registry = ModelRegistry(.inMemory(), dir.path, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        let models = registry.credentialModels(matching: "private-model:high")
        let model = try #require(models.first)
        #expect(models.map(\.provider) == ["custom"])
        #expect(await registry.credential(for: model, type: .apiKey) == "file-test-key")
        #expect(await registry.credential(for: model, type: .oauth) == nil)
    }

    @Test func credentialUsesSelectedModelAuthorizationHeader() async throws {
        let registry = ModelRegistry(.inMemory(), modelsStore: InMemoryModelsStore(), networkEnabled: false)
        let env = ["ANTHROPIC_AUTH_TOKEN": "provider-token"]
        registry.registerProvider(HookProviderConfig(provider: "anthropic", api: .anthropicMessages,
            baseUrl: "https://example.invalid", models: [
                HookProviderModel(id: "first", headers: ["authorization": "bearer first-token"]),
                HookProviderModel(id: "second", headers: ["AUTHORIZATION": "BEARER second-token"]),
            ]), sourceId: "test")
        let model = try #require(registry.credentialModels(matching: "anthropic/second", env: env).first)
        #expect(await registry.credential(for: model, type: .apiKey, env: env) == "second-token")
        #expect(await registry.credential(for: model, type: .oauth, env: env) == nil)
    }

    @Test func runtimeApiKeyCannotReplaceOAuthForExport() async throws {
        let expires = Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000
        let auth = AuthStorage.inMemory(["openai": .oauth(OAuthCredential(access: "stored-token", refresh: nil, expires: expires))])
        let registry = ModelRegistry(auth, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        let model = try #require(registry.find("openai", "gpt-5.5"))
        #expect(await registry.credential(for: model, type: .oauth) == "stored-token")
        auth.setRuntimeApiKey("openai", "override-key")
        #expect(await registry.credential(for: model, type: .oauth) == nil)
    }

    @Test(arguments: ["custom", "google-gemini-cli"])
    func unsupportedOrInvalidOAuthCannotUseModelHeader(provider: String) async throws {
        let expires = Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000
        // Gemini CLI requires a project ID to derive its request credential.
        let auth = AuthStorage.inMemory([provider: .oauth(OAuthCredential(access: "stored-token", refresh: nil, expires: expires))])
        let registry = ModelRegistry(auth, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        registry.registerProvider(HookProviderConfig(provider: provider, api: .openAICompletions,
            baseUrl: "https://example.invalid", models: [
                HookProviderModel(id: "local-model", headers: ["Authorization": "Bearer model-key"]),
            ]), sourceId: "test")
        let model = try #require(registry.find(provider, "local-model"))
        #expect(await registry.credential(for: model, type: .oauth) == nil)
    }
}
