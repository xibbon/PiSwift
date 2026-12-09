import PiSwiftChord
import PiSwiftDurable
@testable import PiSwiftDurableTesting

/// Run the Swift scalar-identity regression with each storage configuration.
func swiftStorageCases(
    withStorage: @escaping @Sendable (@Sendable (any DurableStorage) async throws -> Void) async throws -> Void
) -> [StorageConformanceCase] {
    storageConformanceCases(withStorage: withStorage) + [
        StorageConformanceCase(name: "keeps canonically equivalent indexed strings distinct") {
            try await withStorage { storage in
                try await StorageChecks(storage: storage).checkScalarIdentity()
            }
        }
    ]
}

private extension StorageChecks {
    func checkScalarIdentity() async throws {
        let root = try await root()
        let first = "\u{E9}", second = "e\u{301}"
        let task1 = try await mint(), task2 = try await mint(), sub1 = try await mint(), sub2 = try await mint()
        let kind1 = try await mint(), kind2 = try await mint(), key1 = try await mint(), key2 = try await mint()
        let session: JSONValue = ["kind": "session"]
        try await commit([
            Self.write("task", Self.task(task1, root, ["kind": .string(first)])), Self.write("task", Self.task(task2, root, ["kind": .string(second)])),
            Self.write("submission", Self.submission(sub1, root, ["requestId": .string(first)])), Self.write("submission", Self.submission(sub2, root, ["requestId": .string(second)])),
            Self.create(Self.documentRecord(kind1, first, session), ["identity": "first kind"]),
            Self.create(Self.documentRecord(kind2, second, session), ["identity": "second kind"]),
            Self.create(Self.documentRecord(key1, "family", session, ["key": .string(first)]), ["identity": "first key"]),
            Self.create(Self.documentRecord(key2, "family", session, ["key": .string(second)]), ["identity": "second key"])])
        try StorageAssertions.strictEqual(try await scan("task", ["kind": .string(first)]).ids, [task1])
        try StorageAssertions.strictEqual(try await scan("task", ["kind": .string(second)]).ids, [task2])
        try StorageAssertions.deepEqual(try await task(task1)?["kind"], .string(first))
        try StorageAssertions.deepEqual(try await task(task2)?["kind"], .string(second))
        try StorageAssertions.deepEqual(try await request(root, first)?["requestId"], .string(first))
        try StorageAssertions.deepEqual(try await request(root, first)?["id"], Self.number(sub1))
        try StorageAssertions.deepEqual(try await request(root, second)?["id"], Self.number(sub2))
        try StorageAssertions.deepEqual(try await find(["kind": .string(first), "scope": session])?["id"], Self.number(kind1))
        try StorageAssertions.deepEqual(try await find(["kind": .string(second), "scope": session])?["id"], Self.number(kind2))
        try StorageAssertions.deepEqual(try await find(["kind": "family", "key": .string(first), "scope": session])?["id"], Self.number(key1))
        try StorageAssertions.deepEqual(try await find(["kind": "family", "key": .string(second), "scope": session])?["id"], Self.number(key2))
        try StorageAssertions.strictEqual(try await scan("document", ["scope": session, "at": "current", "kind": .string(first)]).ids, [kind1])
    }
}
