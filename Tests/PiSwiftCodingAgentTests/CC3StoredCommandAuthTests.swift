import Foundation
import Testing
@testable import PiSwiftCodingAgent

@Suite(.serialized) struct CC3StoredCommandAuthTests {
    // Upstream auth-storage.test.ts: "runs a command-backed key again after it is saved".
    @Test func savedCommandKeyInvalidatesOnlyItsResult() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cc3-auth-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keyFile = directory.appendingPathComponent("key")
        let otherFile = directory.appendingPathComponent("other")
        let command = "!cat '\(keyFile.path)'"
        let otherCommand = "!cat '\(otherFile.path)'"
        defer { clearConfigValueCacheEntry(command); clearConfigValueCacheEntry(otherCommand) }
        let auth = AuthStorage(":memory:")
        auth.set("cc3", credential: .apiKey(ApiKeyCredential(key: command)))
        auth.set("other", credential: .apiKey(ApiKeyCredential(key: otherCommand)))
        #expect(await auth.getApiKey("cc3") == nil)
        #expect(await auth.getApiKey("other") == nil)
        try "key-value".write(to: keyFile, atomically: true, encoding: .utf8)
        try "other-value".write(to: otherFile, atomically: true, encoding: .utf8)
        #expect(await auth.getApiKey("cc3") == nil)
        auth.set("cc3", credential: .apiKey(ApiKeyCredential(key: command)))
        #expect(await auth.getApiKey("cc3") == "key-value")
        #expect(await auth.getApiKey("other") == nil)
    }

    // Upstream 12164-stored-command-key-auth-status.test.ts: "reports a stored key whose command fails as stored but not configured".
    @Test func unresolvedStoredCommandKeepsStoredSource() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cc3-status-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keyFile = directory.appendingPathComponent("key")
        let counter = directory.appendingPathComponent("runs")
        let command = "!echo run >> '\(counter.path)'; cat '\(keyFile.path)'"
        let auth = AuthStorage(":memory:")
        auth.set("failing-command", credential: .apiKey(ApiKeyCredential(key: command)))
        auth.set("working-command", credential: .apiKey(ApiKeyCredential(key: "!echo key")))
        defer { clearConfigValueCacheEntry(command); clearConfigValueCacheEntry("!echo key") }
        let registry = ModelRegistry(auth, directory.path)
        for provider in ["failing-command", "working-command"] {
            registry.registerProvider(HookProviderConfig(provider: provider, api: .openAICompletions,
                baseUrl: "https://example.invalid/v1", models: [HookProviderModel(id: "model")]), sourceId: "cc3")
        }
        _ = await registry.refresh(ModelsRefreshOptions(allowNetwork: false))
        #expect(registry.getProviderAuthStatus("failing-command") == ProviderAuthStatus(configured: false, source: "stored"))
        #expect(registry.getProviderAuthStatus("working-command") == ProviderAuthStatus(configured: true, source: "stored"))
        #expect(registry.hasConfiguredAuth(try #require(registry.find("failing-command", "model"))) == false)
        #expect(registry.hasConfiguredAuth(try #require(registry.find("working-command", "model"))) == true)
        #expect(try String(contentsOf: counter, encoding: .utf8) == "run\n")
        try "recovered".write(to: keyFile, atomically: true, encoding: .utf8)
        auth.set("failing-command", credential: .apiKey(ApiKeyCredential(key: command)))
        #expect(registry.getProviderAuthStatus("failing-command") == ProviderAuthStatus(configured: false, source: "stored"))
        #expect(try String(contentsOf: counter, encoding: .utf8) == "run\n")
        await registry.refreshProviderAuthStatus("failing-command")
        #expect(registry.getProviderAuthStatus("failing-command") == ProviderAuthStatus(configured: true, source: "stored"))
        #expect(try String(contentsOf: counter, encoding: .utf8) == "run\nrun\n")
    }
}
