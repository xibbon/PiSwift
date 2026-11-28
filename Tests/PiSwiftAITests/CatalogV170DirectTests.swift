import Testing
@testable import PiSwiftAI

@Suite("v1.7.0 direct catalog behavior")
struct CatalogV170DirectTests {
    @Test(arguments: [
        "claude-fable-5", "claude-fable-5.1", "claude-fable-5.2", "claude-haiku-4.5",
        "claude-haiku-5.5", "claude-opus-4.8", "claude-opus-5.5", "claude-sonnet-4.6",
        "claude-sonnet-5", "claude-sonnet-5.5",
    ])
    func copilotClaudeCacheLifetime(_ id: String) throws {
        let model = try #require(getModel(provider: "github-copilot", modelId: id))
        #expect(model.promptCache?.short == 300)
        #expect(model.promptCache?.long == 3_600)
    }

    @Test(arguments: ["claude-opus-5.5", "claude-sonnet-5.5", "claude-haiku-5.5", "claude-fable-5.1", "claude-fable-5.2"])
    func copilotClaudeCanChangeEffort(_ id: String) throws {
        let model = try #require(getModel(provider: "github-copilot", modelId: id))
        #expect(model.compat?.supportsMidConvoEffort == true)
    }

    @Test(arguments: ["claude-opus-4.8", "claude-opus-5.5", "claude-sonnet-5.5", "claude-haiku-5.5", "claude-fable-5", "claude-fable-5.1", "claude-fable-5.2"])
    func copilotClaudeCanChangeSystemAndTools(_ id: String) throws {
        let model = try #require(getModel(provider: "github-copilot", modelId: id))
        #expect(model.compat?.supportsMidConvoSystemMessages == true)
        #expect(model.compat?.supportsMidConvoToolChanges == true)
    }

    @Test(arguments: ["gpt-6-astra", "gpt-6-sol", "gpt-6-luna", "gpt-6.1-sol", "gpt-6.1-terra", "gpt-6.2-astra", "gpt-6.2-sol"])
    func copilotGPT6CanChangeEffortInConversation(_ id: String) throws {
        let model = try #require(getModel(provider: "github-copilot", modelId: id))
        #expect(model.api == .openAIResponses)
        #expect(model.compat?.supportsMidConvoEffort == true)
    }

    @Test func copilotLunaDecisionsAcceptsImages() throws {
        let model = try #require(getClassifierModel(provider: "github-copilot", modelId: "gpt-6-luna-decisions"))
        #expect(model.api == .openAIDecisions)
        #expect(model.input == [.text, .image])
    }

    @Test(arguments: ["global", "in", "us"])
    func bedrockKimiDoesNotReplayReasoning(_ region: String) throws {
        for suffix in ["kimi-k3", "kimi-k3.1"] {
            let model = try #require(getModel(provider: "amazon-bedrock", modelId: "\(region).moonshotai.\(suffix)"))
            #expect(model.compat?.supportsReasoningReplay == false)
        }
        let k31 = try #require(getModel(provider: "amazon-bedrock", modelId: "\(region).moonshotai.kimi-k3.1"))
        #expect(k31.thinkingLevelMap?[.off] == "none")
        #expect((k31.thinkingLevelMap?[.minimal] ?? "unexpected") == nil)
        for level in [ModelThinkingLevel.low, .medium, .high, .xhigh, .max] {
            #expect(k31.thinkingLevelMap?[level] == level.rawValue)
        }
    }

    @Test(arguments: ["global", "us"])
    func bedrockGLM53Levels(_ region: String) throws {
        let model = try #require(getModel(provider: "amazon-bedrock", modelId: "\(region).zai.glm-5.3"))
        #expect((model.thinkingLevelMap?[.off] ?? "unexpected") == nil)
        #expect((model.thinkingLevelMap?[.minimal] ?? "unexpected") == nil)
        for level in [ModelThinkingLevel.low, .medium, .high, .xhigh, .max] {
            #expect(model.thinkingLevelMap?[level] == level.rawValue)
        }
    }

    @Test(arguments: ["@cf/ibm-granite/granite-4.0-h-micro", "@cf/meta/llama-3.3-70b-instruct-fp8-fast", "@cf/openai/gpt-oss-120b", "@cf/openai/gpt-oss-20b"])
    func workersAIRequiresAssistantContent(_ id: String) throws {
        let model = try #require(getModel(provider: "cloudflare-workers-ai", modelId: id))
        #expect(model.compat?.requiresNonNullAssistantContent == true)
    }

    @Test(arguments: ["Ling-3.0-flash", "Ling-3.0-flash-VL", "Ling-3.0-tiny", "Ling-3.1-flash", "Ling-3.2-flash"])
    func antLingUsesDeepSeekThinking(_ id: String) throws {
        let model = try #require(getModel(provider: "ant-ling", modelId: id))
        #expect(model.compat?.thinkingFormat == .deepseek)
        #expect(model.compat?.supportsReasoningEffort == false)
    }

    @Test func openRouterImageUsesSeparateImageRate() throws {
        let model = try #require(getImageModel(provider: "openrouter", modelId: "google/gemini-3-pro-image-preview"))
        #expect(model.cost.output == 12)
        #expect(model.cost.imageOutput == 120)
    }

    @Test func anthropicThinkingOffFollowsSourceAndFallbackMetadata() throws {
        let opus = try #require(getModel(provider: "anthropic", modelId: "claude-opus-5"))
        let haiku = try #require(getModel(provider: "anthropic", modelId: "claude-haiku-5-5"))
        let sonnet = try #require(getModel(provider: "anthropic", modelId: "claude-sonnet-5-5"))
        let fable = try #require(getModel(provider: "anthropic", modelId: "claude-fable-5-2"))
        #expect(getSupportedThinkingLevels(opus).contains(.off))
        #expect(getSupportedThinkingLevels(haiku).contains(.off))
        #expect(!getSupportedThinkingLevels(sonnet).contains(.off))
        #expect(!getSupportedThinkingLevels(fable).contains(.off))
        #expect(fable.compat?.allowedFallbackModels?.map(\.model) == ["claude-opus-5"])
        let copilotHaiku = try #require(getModel(provider: "github-copilot", modelId: "claude-haiku-5.5"))
        let copilotSonnet = try #require(getModel(provider: "github-copilot", modelId: "claude-sonnet-5.5"))
        #expect(getSupportedThinkingLevels(copilotHaiku).contains(.off))
        #expect(!getSupportedThinkingLevels(copilotSonnet).contains(.off))
    }
}
