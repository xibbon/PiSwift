import PiSwiftAI
import Testing
@testable import PiSwiftCodingAgent

@Suite struct RankedModelSelectionTests {
    private func model(
        _ provider: String, _ id: String, name: String? = nil, rank: Double? = nil, label: String? = nil
    ) -> Model {
        Model(
            id: id, name: name ?? id, api: .openAICompletions, provider: provider,
            baseUrl: "https://example.invalid", reasoning: false, input: [.text],
            cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
            contextWindow: 1000, maxTokens: 500, rank: rank, label: label
        )
    }

    // v1.9.0 model-resolver.test.ts: “fuzzy matches prefer the lowest rank”
    // and “rank orders fuzzy matches inside an explicit provider”.
    @Test(arguments: ["qwen3.8", "llama.cpp/27b"])
    func presetHasPriorityOverCacheAndDraft(_ pattern: String) {
        let catalog = [
            model("llama.cpp", "qwen3.8-27b"),
            model("llama.cpp", "unsloth/Qwen3.8-27B-GGUF:Q4_K_M", rank: 2),
            model("llama.cpp", "z-lab/Qwen3.8-27B-DFlash2-GGUF:Q4_K_M", rank: 3),
        ]
        for models in [catalog, Array(catalog.reversed())] {
            let resolved = resolveModelReference(.init(text: pattern), models, usable: { _ in false })
            #expect(resolved.model?.id == "qwen3.8-27b")
        }
    }

    @Test func fuzzyRankPrecedesAliasAndLatestID() {
        let catalog = [
            model("p", "series-20250101", rank: -0.5),
            model("p", "series-20260101", rank: -0.5),
            model("p", "series-latest"),
        ]
        for models in [catalog, Array(catalog.reversed())] {
            let resolved = resolveModelReference(.init(text: "SERIES:high"), models, usable: { _ in true })
            #expect(resolved.model?.id == "series-20260101")
            #expect(resolved.thinkingLevel == .high)
            let exact = resolveModelReference(.init(text: "series-latest"), models, usable: { _ in true })
            #expect(exact.model?.id == "series-latest")

            let aliases = [model("p", "a", name: "Series", rank: -0.5), model("p", "b", name: "Series", rank: -0.5)]
            let withAliases = resolveModelReference(.init(text: "SERIES"), models + aliases, usable: { _ in true })
            #expect(withAliases.model?.id == "b")
        }
    }

    @Test func usableProvidersAndSameIDAmbiguity() {
        let catalog = [
            model("first", "series-a", rank: -3),
            model("second", "series-b", rank: 0.5),
        ]
        let usable = resolveModelReference(.init(text: "series"), catalog, usable: { $0 == "second" })
        #expect(usable.model?.provider == "second")
        let both = resolveModelReference(.init(text: "series"), catalog, usable: { _ in true })
        #expect(both.model?.provider == "first")

        let tied = catalog + [model("third", "series-a", rank: 2)]
        for models in [tied, Array(tied.reversed())] {
            let result = resolveModelReference(.init(text: "series"), models, usable: { _ in true })
            #expect(result.status == .ambiguous)
            #expect(result.candidates.map(\.provider).sorted() == ["first", "third"])
            #expect(result.usableCount == 2)
        }
    }

    @Test func modelLabelAffectsOnlyTheListSearch() {
        let catalog = [model("local", "opaque", name: "Friendly", label: "Evening Star")]
        let label = resolveModelReference(.init(text: "evening"), catalog, usable: { _ in true })
        #expect(label.status == .notFound)
        let name = resolveModelReference(.init(text: "friend"), catalog, usable: { _ in true })
        #expect(name.model?.id == "opaque")
    }

    @Test func customModelCopiesRankAndLabelFromProviderBase() throws {
        let catalog = [model("local", "base", rank: -0.5, label: "Evening Star")]
        let result = resolveCliModel(
            cliModel: "local/custom:high", cliThinking: nil, inlineApiKey: false, availableModels: catalog
        )
        let custom = try #require(result.model)
        #expect(custom.id == "custom")
        #expect(custom.name == "custom")
        #expect(custom.rank == -0.5)
        #expect(custom.label == "Evening Star")
        #expect(result.thinkingLevel == .high)
    }
}
