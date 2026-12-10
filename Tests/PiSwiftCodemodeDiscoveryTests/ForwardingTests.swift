import Foundation
import PiSwiftAI
import PiSwiftCodingAgent
import PiSwiftDurable
import Testing

@Suite struct ForwardingTests {
    private struct DurableFixture: Decodable {
        struct Token: Decodable {
            let text: String
            let expected: [String]
        }

        struct Ranking: Decodable {
            struct Document: Decodable {
                let name: String
                let text: String
                let namespaceText: String?
            }

            let query: String
            let limit: Int
            let documents: [Document]
            let expected: [String]
        }

        let tokens: [Token]
        let rankings: [Ranking]
    }

    private struct CodingFixture: Decodable {
        struct Tool: Decodable {
            let name: String
            let description: String
            let parameters: [String: AnyCodable]
            let exposure: ToolExposure
            let namespace: PiSwiftCodingAgent.ToolNamespace?
        }

        struct Ranking: Decodable {
            let query: String
            let limit: Int
            let names: [String]
        }

        let tools: [Tool]
        let ranking: [Ranking]
    }

    private func fixture<T: Decodable>(_ path: String, as type: T.Type) throws -> T {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(path)
        return try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    /// Exercise both public projections on each owner's original fixture bytes.
    private func check(_ documents: [ToolSearchDocument], query: String, limit: Int, expected: [String]) {
        let durable = documents.map {
            PiSwiftDurable.SearchDocument(name: $0.name, text: $0.text, namespaceText: $0.namespaceText)
        }
        let coding = PiSwiftCodingAgent.Bm25Ranker().rank(query, documents: documents, limit: limit)
        #expect(coding.map(\.name) == expected, "Coding agent query \(query)")
        #expect(PiSwiftDurable.rankDocuments(query, documents: durable, limit: limit) == expected, "Durable query \(query)")
    }

    @Test func durableFixture() throws {
        let data = try fixture("PiSwiftDurableTests/Fixtures/search-v152.json", as: DurableFixture.self)
        for item in data.tokens {
            #expect(PiSwiftCodingAgent.tokenize(item.text) == item.expected)
            #expect(PiSwiftDurable.tokenize(item.text) == item.expected)
        }
        for row in data.rankings {
            let documents = row.documents.map {
                ToolSearchDocument(name: $0.name, text: $0.text, namespaceText: $0.namespaceText ?? "")
            }
            check(documents, query: row.query, limit: row.limit, expected: row.expected)
        }
    }

    @Test func codingAgentFixture() throws {
        let data = try fixture("PiSwiftCodingAgentTests/fixtures/codemode-cm-v152.json", as: CodingFixture.self)
        let documents = data.tools.filter { $0.exposure == .codemode || $0.exposure == .deferred }.map {
            createToolSearchDocument(ToolInfo(name: $0.name, description: $0.description,
                parameters: $0.parameters, exposure: $0.exposure, namespace: $0.namespace))
        }
        for row in data.ranking {
            check(documents, query: row.query, limit: row.limit, expected: row.names)
        }
    }

    @Test func customRankerScores() throws {
        let documents = [
            ToolSearchDocument(name: "left", text: "red red"),
            ToolSearchDocument(name: "right", text: "blue"),
        ]
        let ranker: any ToolRanker = PiSwiftCodingAgent.Bm25Ranker(k1: 2, b: 0)
        let matches = ranker.rank("red", documents: documents, limit: 8)
        #expect(matches.map(\.name) == ["left"])
        let match = try #require(matches.first)
        #expect(abs(match.score - log(2.0) * 1.5) < 1e-12)
    }
}
