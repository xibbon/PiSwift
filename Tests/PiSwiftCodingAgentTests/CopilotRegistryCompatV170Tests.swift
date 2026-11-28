import Testing
import PiSwiftAI
import PiSwiftCodingAgent

// github-copilot.ts catalog at v1.7.0, lines 148–152 and 177–187.
@Test func modelRegistryPreservesGitHubCopilotResponsesCompatibility() throws {
    let registry = ModelRegistry(AuthStorage(":memory:"), modelsStore: InMemoryModelsStore(), networkEnabled: false)
    registry.registerProvider(HookProviderConfig(
        provider: "github-copilot", api: .openAIResponses, baseUrl: "https://api.individual.githubcopilot.com",
        models: [HookProviderModel(id: "gpt-6.1-sol", reasoning: true,
            compat: OpenAICompat(supportsMidConvoSystemMessages: true, supportsStrictMode: true,
                supportsAdditionalTools: true, supportsMidConvoEffort: true))]
    ), sourceId: "copilot-responses-compat")
    let model = try #require(registry.find("github-copilot", "gpt-6.1-sol"))

    #expect(model.api == .openAIResponses)
    #expect(model.compat?.supportsDeveloperRole == nil)
    #expect(model.compat?.supportsStrictMode == true)
    #expect(model.compat?.supportsMidConvoSystemMessages == true)
    #expect(model.compat?.supportsMidConvoEffort == true)
    #expect(model.compat?.supportsAdditionalTools == true)
}

// github-copilot.ts catalog at v1.7.0, lines 131–136 and 148–152.
@Test func modelRegistryPrefersExplicitGitHubCopilotCompletionsCompatibility() throws {
    let registry = ModelRegistry(AuthStorage(":memory:"), modelsStore: InMemoryModelsStore(), networkEnabled: false)
    registry.registerProvider(HookProviderConfig(
        provider: "github-copilot", api: .openAICompletions, baseUrl: "https://api.individual.githubcopilot.com",
        models: [HookProviderModel(id: "kimi-k3", reasoning: true,
            compat: OpenAICompat(supportsReasoningEffort: true, supportsStrictMode: true))]
    ), sourceId: "copilot-completions-compat")
    let model = try #require(registry.find("github-copilot", "kimi-k3"))
    #expect(model.compat?.supportsStore == false)
    #expect(model.compat?.supportsDeveloperRole == false)
    #expect(model.compat?.supportsReasoningEffort == true)
    #expect(model.compat?.supportsStrictMode == true)
}
