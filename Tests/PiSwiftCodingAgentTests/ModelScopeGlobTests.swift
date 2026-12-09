import PiSwiftAI
@testable import PiSwiftCodingAgent
import Testing

@Suite struct ModelScopeGlobTests {
    @Test func countsNestedAndAdjacentAlternativesBeforeMatching() throws {
        let pattern = "{alpha,{beta,gamma}}-{1,2}*"
        let matcher = try ModelScopeGlob(pattern, alternativeLimit: 6)
        #expect(matcher.matches("ALPHA-1"))
        #expect(matcher.matches("gamma-2-large"))
        #expect(!matcher.matches("beta-3"))
        #expect(throws: ModelScopeGlob.LimitError.self) {
            try ModelScopeGlob(pattern, alternativeLimit: 5)
        }
    }

    @Test func bracesWithoutAnActiveCommaStayLiteral() throws {
        let cases = [(#"\{a,b\}*"#, "{a,b}"), ("{{a,b}}*", "{{a,b}}"), ("{a,b*", "{a,b"), ("{1..3}*", "{1..3}")]
        for (pattern, literal) in cases {
            let matcher = try ModelScopeGlob(pattern, alternativeLimit: 1)
            #expect(matcher.matches(literal + "-suffix"))
        }
    }

    @Test func rejectedScopeIsReportedBeforeAnyMatchAndOtherScopesKeepTheirOrder() {
        let prefix = String(repeating: "a", count: 17)
        let rejected = String(repeating: "{a,b}", count: 17) + "*"
        let models = [prefix, "vendor/C-2", "b-1", "last", ".hidden"].map { id in
            Model(id: id, name: id, api: .openAICompletions, provider: "scope", baseUrl: "",
                  reasoning: false, input: [.text], cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
                  contextWindow: 1000, maxTokens: 100)
        }
        let result = resolveModelScopeFromModels([rejected, "last", "SCOPE/**/{b,c}-[12]:high", "*-1:low"], models)
        #expect(result.diagnostics.map(\.pattern) == [rejected])
        #expect(result.diagnostics.map(\.message) == ["Model scope exceeds the limit of 100000 brace alternatives."])
        #expect(result.scopedModels.map(\.model.id) == ["last", "vendor/C-2", "b-1"])
        #expect(result.scopedModels.map(\.thinkingLevel) == [nil, .high, .high])
    }
}
