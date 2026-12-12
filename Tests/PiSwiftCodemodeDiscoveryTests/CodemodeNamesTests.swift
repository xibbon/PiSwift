import Foundation
import PiSwiftCodemodeDiscovery
import Testing

@Suite
struct CodemodeNamesTests {
    private struct Fixture: Decodable {
        struct Row: Decodable {
            let name: String
            let candidates: [String]
            let namespaces: [String]
            let identifier: String
            let comparable: String
            let match: Int?
            let pending: String?
        }
        let rows: [Row]
    }

    // Scripts/codemode-fixtures/generate-names-v1100.mjs runs the tagged names.ts in Node.
    @Test func taggedNames() throws {
        let url = try #require(Bundle.module.url(forResource: "names-v1100", withExtension: "json",
                                                 subdirectory: "Fixtures"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        #expect(Set(fixture.rows.map { Array($0.name.utf16) }).count == 5000)
        for (index, row) in fixture.rows.enumerated() {
            let match = findToolNamed(Array(row.candidates.enumerated()), name: row.name, by: \.element)
            let pending = pendingNamespaceOf(row.name, namespaces: row.namespaces)
            #expect(toCodemodeIdentifier(row.name).utf16.elementsEqual(row.identifier.utf16), "row \(index)")
            #expect(comparableName(row.name).utf16.elementsEqual(row.comparable.utf16), "row \(index)")
            #expect(match?.offset == row.match, "row \(index)")
            #expect(pending.map { Array($0.utf16) } == row.pending.map { Array($0.utf16) }, "row \(index)")
        }
    }

    @Test func exactNamePrecedesComparableMatches() {
        let names = ["Delete-File", "delete_file", "é", "e\u{301}"]
        let tools = names.map { DiscoveryTool(name: $0) }
        #expect(findToolNamed(tools, name: "deleteFile") == nil)
        #expect(findToolNamed(tools, name: "Delete-File")?.name == "Delete-File")
        #expect(findToolNamed(tools, name: "e\u{301}")?.name.utf16.count == 2)
        #expect(pendingNamespaceOf("e\u{301}__run", namespaces: ["é"]) == nil)
        #expect(pendingNamespaceOf("a__b__run", namespaces: ["a__b", "a"]) == "a__b")
    }
}
