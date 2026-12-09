import Foundation
import PiSwiftChord
import Testing

@Suite struct DeltaOpAtTests {
    private struct Vector: Decodable {
        let op: Delta.Op
        let atMember: Delta.Op
        let atNested: Delta.Op
    }

    @Test func placesTaggedOperationsUnderAPath() throws {
        let url = try #require(Bundle.module.url(forResource: "op-at-v180", withExtension: "json", subdirectory: "Fixtures"))
        let vectors = try JSONDecoder().decode([Vector].self, from: Data(contentsOf: url))
        #expect(vectors.count == 9)
        for vector in vectors {
            #expect(try Delta.opAt(["root"], vector.op) == vector.atMember)
            #expect(try Delta.opAt(["docs", 3, "body"], vector.op) == vector.atNested)
            #expect(throws: DeltaError.invalidOperation("path is empty")) {
                try Delta.opAt([], vector.op)
            }
        }
    }
}
