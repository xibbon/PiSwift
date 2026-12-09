import Foundation
import PiSwiftChord
import PiSwiftDurable
import Testing

#if os(macOS)
@Suite struct Schema3CrossLanguageTests {
    private struct Read: Decodable {
        let method: String
        let arguments: [JSONValue]
        let result: JSONValue
    }

    private struct Case: Decodable {
        enum Action: String, Decodable { case read, write, refuse }
        let file: String
        // nil selects JSONL. An empty prefix selects the default SQLite tables.
        let prefix: String?
        let action: Action
        let reads: [Read]
        let batches: [[StorageWrite]]?
    }

    private struct Plan: Decodable {
        let writes: [StorageWrite]
        let cases: [Case]
    }

    private func tag(_ mode: String, directory: URL) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let log = directory.appendingPathComponent(mode + ".log")
        try Data().write(to: log)
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        let child = Process()
        child.currentDirectoryURL = root
        child.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        child.arguments = ["node", "--experimental-strip-types", "Scripts/durable-fixtures/generate-schema3-v180.mjs",
                           mode, directory.path]
        child.standardOutput = handle
        child.standardError = handle
        try child.run()
        child.waitUntilExit()
        let output = try String(contentsOf: log, encoding: .utf8)
        try #require(child.terminationStatus == 0, "\(output)")
    }

    @Test func defaultAndPrefixedFilesAndJSONL() async throws {
        let directory = try sqliteTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try tag("--prepare", directory: directory)
        let data = try Data(contentsOf: directory.appendingPathComponent("plan.json"))
        let plan = try JSONValue(jsonData: data).decode(Plan.self)
        for item in plan.cases {
            let prefix = item.prefix == "" ? nil : item.prefix
            if item.action == .refuse {
                do {
                    let store = try await SqliteStorage.open(path: item.file, prefix: prefix)
                    try await store.close(context: .background)
                    Issue.record("Swift opened a database with a refused identity in \(item.file)")
                } catch let error as SqliteError {
                    #expect(error.message == "CHECK constraint failed: an indexed string holds a lone surrogate or NUL, which plain text cannot keep")
                }
                continue
            }
            let store: any DurableStorage
            if item.prefix == nil {
                store = try await JsonlStorage.open(directory: item.file, fileSystem: LocalExecutionEnv(cwd: item.file),
                    options: .init(fsync: true))
            } else {
                store = try await SqliteStorage.open(path: item.file, prefix: prefix)
            }
            do {
                if item.action == .write {
                    for (index, writes) in (item.batches ?? [plan.writes]).enumerated() {
                        let seq = try await store.commitOne(writes, context: .background)
                        #expect(seq.rawValue == Int64(index) + 1)
                    }
                }
                try #require(!item.reads.isEmpty)
                for read in item.reads {
                    let actual = try await PiSwiftDurableTests().sqliteReplayRead(read.method,
                        args: read.arguments, storage: store)
                    #expect(actual == read.result, "\(item.file), \(read.method)")
                }
            } catch {
                try? await store.close(context: .background)
                throw error
            }
            try await store.close(context: .background)
        }
        try tag("--verify", directory: directory)
    }
}
#endif
