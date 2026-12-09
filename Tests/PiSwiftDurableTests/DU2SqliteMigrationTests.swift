import Foundation
import PiSwiftChord
import Testing
@testable import PiSwiftDurable

@Suite("PiSwiftDurableTests.DU2SqliteMigrations")
struct DU2SqliteMigrationTests {
    private func seedVersionTwo(_ db: AppleSqliteDatabase, prefix: String) throws {
        let schema = try SqliteSchema(prefix: prefix)
        let migrations = Array(makeSqliteMigrations(for: schema).prefix(2))
        try applySqliteMigrations(db, schema: schema, migrations: migrations)
        let tables = schema.tables
        try db.exec("""
            INSERT INTO \(tables.tasks) VALUES (2, 1, '"pi.tool"', 'pending', 0, 0,
              '{"id":2,"conversationId":1,"kind":"pi.tool","version":1,"input":null,"background":false,"abortRequested":false,"state":{"status":"pending","checkpoint":{"phase":"run"}}}');
            INSERT INTO \(tables.submissions) VALUES
              (3, 1, '"owner:1"', 'queued', '{"id":3,"conversationId":1,"requestId":"owner:1","type":"input","status":"queued"}'),
              (4, 1, NULL, 'queued', '{"id":4,"conversationId":1,"type":"input","status":"queued"}');
            INSERT INTO \(tables.documents) VALUES
              (5, '"pi.live"', 0, '""', 'session', 0, 1, NULL, '{"id":5,"kind":"pi.live","scope":{"kind":"session"},"createdAt":1}'),
              (6, '"pi.cache"', 1, '"c12"', 'session', 0, 1, NULL, '{"id":6,"kind":"pi.cache","key":"c12","scope":{"kind":"session"},"createdAt":1}');
            """)
    }

    // v1.8.0 durable/test/sqlite-migrations.test.ts:137.
    @Test func prefixedOpenDecodesIndexedStringsAndPreservesOtherTables() async throws {
        let directory = try sqliteTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("migration.sqlite").path
        let db = try AppleSqliteDatabase(path: path)
        defer { try? db.close() }
        try seedVersionTwo(db, prefix: "app_")
        try seedVersionTwo(db, prefix: "other_")
        let indexQuery = "SELECT name, sql FROM sqlite_schema WHERE type = 'index' ORDER BY name"
        let indexes = try db.all(indexQuery)
        let store = try await SqliteStorage.open(path: path, prefix: "app_")
        let task = try TaskRecord(id: TaskID(2), conversationId: rootConversationID, kind: "pi.tool",
                                  version: 1, input: .null, state: .pending(checkpoint: ["phase": "run"]))
        let submission = try SubmissionRecord.input(id: SubmissionID(3), conversationId: rootConversationID,
                                                   requestId: "owner:1", state: .queued())
        let singleton = try DocumentRecord(id: DocumentID(5), kind: "pi.live", scope: .session(), createdAt: Seq(1))
        let member = try DocumentRecord(id: DocumentID(6), kind: "pi.cache", scope: .session(), createdAt: Seq(1), key: "c12")
        #expect(try await store.scanTasks(.init(kind: "pi.tool"), limit: 10, cursor: nil, context: .background).items == [task])
        #expect(try await store.submissionByRequest(rootConversationID, requestId: "owner:1", context: .background) == submission)
        for document in [singleton, member] {
            let address = DocumentAddress(kind: document.kind, scope: .session(), key: document.key)
            #expect(try await store.findDocument(address, at: .current, context: .background) == document)
            let query = DocumentQuery(scope: .session(), at: .current, kind: document.kind)
            #expect(try await store.scanDocuments(query, limit: 10, cursor: nil, context: .background).items == [document])
        }
        try await store.close(context: .background)

        #expect(try db.get("SELECT version FROM app_durable_schema") == ["version": .integer(3)])
        #expect(try db.get("SELECT kind, typeof(kind) AS t FROM app_tasks") == ["kind": .text("pi.tool"), "t": .text("text")])
        #expect(try db.all("SELECT request_id, typeof(request_id) AS t FROM app_submissions ORDER BY id") == [
            ["request_id": .text("owner:1"), "t": .text("text")], ["request_id": .null, "t": .text("null")],
        ])
        #expect(try db.all("SELECT kind, key_value, typeof(kind) AS k, typeof(key_value) AS v FROM app_documents ORDER BY id") == [
            ["kind": .text("pi.live"), "key_value": .text(""), "k": .text("text"), "v": .text("text")],
            ["kind": .text("pi.cache"), "key_value": .text("c12"), "k": .text("text"), "v": .text("text")],
        ])
        #expect(try db.all(indexQuery) == indexes)
        #expect(try db.get("SELECT version FROM other_durable_schema") == ["version": .integer(2)])
        #expect(try db.get("SELECT kind FROM other_tasks") == ["kind": .text(#""pi.tool""#)])
        let schema = try SqliteSchema(prefix: "app_")
        #expect(throws: SqliteFacadeError.newerSchema(found: 3, supported: 2)) {
            try applySqliteMigrations(db, schema: schema, migrations: Array(makeSqliteMigrations(for: schema).prefix(2)))
        }
    }

    // v1.8.0 durable/test/sqlite-migrations.test.ts:202. The SQL literals
    // preserve the JSON escapes until the migration checks their stored bytes.
    @Test(arguments: [
        #"UPDATE app_tasks SET kind = '"lone.\ud800"'"#,
        #"UPDATE app_tasks SET kind = '"nul.\u0000"'"#,
        #"UPDATE app_submissions SET request_id = '"low.\udfff"' WHERE id = 3"#,
        #"UPDATE app_documents SET kind = '"nul.\u0000"' WHERE id = 5"#,
        #"UPDATE app_documents SET key_value = '"lone.\ud800"', retired_at = 2 WHERE id = 6"#,
    ])
    func refusedOpenPreservesVersionAndBytes(sql: String) async throws {
        let directory = try sqliteTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("refusal.sqlite").path
        let db = try AppleSqliteDatabase(path: path)
        defer { try? db.close() }
        try seedVersionTwo(db, prefix: "app_")
        try db.exec(sql)
        func snapshot() throws -> [[SqliteRow]] {
            try [
                db.all("SELECT *, CAST(kind AS BLOB) AS kind_bytes FROM app_tasks ORDER BY id"),
                db.all("SELECT *, CAST(request_id AS BLOB) AS request_bytes FROM app_submissions ORDER BY id"),
                db.all("SELECT *, CAST(kind AS BLOB) AS kind_bytes, CAST(key_value AS BLOB) AS key_bytes FROM app_documents ORDER BY id"),
                db.all("SELECT * FROM app_durable_metadata"),
                db.all("SELECT type, name, sql FROM sqlite_schema ORDER BY name"),
            ]
        }
        let before = try snapshot()
        do {
            let store = try await SqliteStorage.open(path: path, prefix: "app_")
            try await store.close(context: .background)
            Issue.record("SQLite accepted the invalid index")
        } catch let error as SqliteError {
            #expect(error.message.contains("an indexed string holds a lone surrogate or NUL, which plain text cannot keep"))
        }
        #expect(try db.get("SELECT version FROM app_durable_schema") == ["version": .integer(2)])
        #expect(try snapshot() == before)
    }

    @Test func escapedBackslashMigratesAsText() async throws {
        let directory = try sqliteTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("backslash.sqlite").path
        let db = try AppleSqliteDatabase(path: path)
        defer { try? db.close() }
        try seedVersionTwo(db, prefix: "app_")
        try db.exec(#"UPDATE app_tasks SET kind = '"a\\ud800"', record = json_set(record, '$.kind', 'a\ud800')"#)
        let store = try await SqliteStorage.open(path: path, prefix: "app_")
        let tasks = try await store.scanTasks(.init(kind: #"a\ud800"#), limit: 10, cursor: nil, context: .background)
        #expect(tasks.items.map(\.kind) == [#"a\ud800"#])
        try await store.close(context: .background)
        #expect(try db.get("SELECT kind FROM app_tasks") == ["kind": .text(#"a\ud800"#)])
    }
}
