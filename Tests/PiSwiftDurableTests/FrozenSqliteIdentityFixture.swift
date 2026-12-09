import Foundation
import PiSwiftChord
import Testing
@testable import PiSwiftDurable

// v1.8.0 sqlite-migrations.test.ts:202–211. The frozen files store a NUL in document 33's key.
func checkFrozenSqliteIdentity(_ fixture: String, prefix: String? = nil, version: Int64) async throws {
    let directory = try sqliteTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = try #require(Bundle.module.url(forResource: fixture, withExtension: "sqlite", subdirectory: "Fixtures"))
    let invalid = directory.appendingPathComponent("invalid.sqlite")
    try FileManager.default.copyItem(at: source, to: invalid)
    let tables = try SqliteSchema(prefix: prefix).tables

    func indexBytes() throws -> [[SqliteRow]] {
        let db = try AppleSqliteDatabase(path: invalid.path)
        defer { try? db.close() }
        let schema = try db.all("SELECT singleton, version FROM \(tables.durableSchema)")
        #expect(schema == [["singleton": .integer(1), "version": .integer(version)]])
        let record = try #require(try db.get("""
            SELECT CAST(key_value AS BLOB) AS key_bytes, CAST(record AS BLOB) AS record_bytes
            FROM \(tables.documents) WHERE id = 33
            """))
        #expect(record["key_bytes"] == .blob(Data(#""key\u0000session""#.utf8)))
        return try [
            db.all("SELECT id, CAST(kind AS BLOB) AS kind FROM \(tables.tasks) ORDER BY id"),
            db.all("SELECT id, CAST(request_id AS BLOB) AS request_id FROM \(tables.submissions) ORDER BY id"),
            db.all("SELECT id, CAST(kind AS BLOB) AS kind, CAST(key_value AS BLOB) AS key_value FROM \(tables.documents) ORDER BY id"),
            [record],
        ]
    }

    let before = try indexBytes()
    await #expect {
        let storage = try await SqliteStorage.open(path: invalid.path, prefix: prefix)
        try await storage.close(context: .background)
    } throws: {
        ($0 as? SqliteError)?.message == "CHECK constraint failed: an indexed string holds a lone surrogate or NUL, which plain text cannot keep"
    }
    #expect(try indexBytes() == before)

    // Rename just this key on a second legacy copy. Replay every public read on two opens.
    let valid = directory.appendingPathComponent("valid.sqlite")
    try FileManager.default.copyItem(at: source, to: valid)
    let legacy = try AppleSqliteDatabase(path: valid.path)
    defer { try? legacy.close() }
    try legacy.run("""
        UPDATE \(tables.documents) SET key_value = ?, record = json_set(record, '$.key', ?)
        WHERE id = 33
        """, [.text(#""key-session""#), .text("key-session")])
    try legacy.close()

    let readsURL = try #require(Bundle.module.url(forResource: "records", withExtension: "json", subdirectory: "Fixtures"))
    let tagged = try String(contentsOf: readsURL, encoding: .utf8)
    let validReads = tagged.replacingOccurrences(of: #""key\u0000session""#, with: #""key-session""#)
    let reads = try #require(JSONValue(jsonText: validReads)["reads"]?.arrayValue)
    try #require(!reads.isEmpty)
    for _ in 0..<2 {
        let storage = try await SqliteStorage.open(path: valid.path, prefix: prefix)
        do {
            for read in reads {
                let method = try #require(read["method"]?.stringValue)
                let actual = try await PiSwiftDurableTests().sqliteReplayRead(method, args: #require(read["arguments"]?.arrayValue), storage: storage)
                #expect(actual == read["result"], "\(fixture), \(method)")
            }
        } catch { try? await storage.close(context: .background); throw error }
        try await storage.close(context: .background)
    }
}
