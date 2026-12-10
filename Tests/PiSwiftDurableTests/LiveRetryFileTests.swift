import Foundation
import Testing
import PiSwiftChord
@testable import PiSwiftDurable

#if os(macOS)
@Suite struct LiveRetryFileTests {
    private var scripts: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Scripts/durable-fixtures")
    }

    private func runTaggedDriver(_ mode: String, directory: URL) throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        child.arguments = ["node", "--experimental-strip-types", scripts.appendingPathComponent("generate-live-retry-v190.mjs").path, mode, directory.path]
        var environment = ProcessInfo.processInfo.environment
        environment["npm_config_offline"] = "true"
        child.environment = environment
        let logURL = directory.appendingPathComponent("\(mode).log")
        try Data().write(to: logURL)
        let log = try FileHandle(forWritingTo: logURL)
        defer { try? log.close() }
        child.standardOutput = log
        child.standardError = log
        try child.run()
        child.waitUntilExit()
        let output = try String(contentsOf: logURL, encoding: .utf8)
        try #require(child.terminationStatus == 0, "\(mode) exited with \(child.terminationStatus)\n\(output)")
    }

    private func open(_ path: URL, backend: String) async throws -> any DurableStorage {
        if backend == "jsonl" {
            return try await JsonlStorage.open(directory: path.path, fileSystem: LocalExecutionEnv(cwd: path.path))
        }
        return try await SqliteStorage.open(path: path.path, prefix: backend == "prefix" ? "pi_" : nil)
    }

    private func version3Token() throws -> ConversationDocToken<JSONObject> {
        try ConversationDocToken(kind: "pi.live", version: 3, fork: .initial, initial: { [:] },
                                 checkpointWhen: { _, _, _ in false })
    }

    private func assertRaw(_ storage: any DurableStorage, docId: DocumentID, matches expected: JSONValue) async throws {
        let raw = try #require(try await storage.document(docId, at: .current, context: .background))
        #expect(raw.version == expected["version"]?.intValue)
        #expect(try raw.value.jsonText() == expected["value"]?.jsonText())
    }

    private func readTaggedFile(_ path: URL, backend: String, old: Bool, kind: String, cases: JSONValue) async throws {
        let storage = try await open(path, backend: backend)
        let session = try await Session.open(storage: storage, now: { 1_000 }, context: .background)
        do {
            let id = rootConversationID
            let address = DocumentAddress(kind: "pi.live", scope: .conversation(conversationId: id))
            let docId = try #require(try await storage.findDocument(address, at: .current, context: .background)).id
            let original = try #require(cases[old ? "old" : "new"])
            let current = try #require(cases[old ? "migrated" : "new"])
            try await assertRaw(storage, docId: docId, matches: original)
            let live = try #require(try await session.snapshot(LiveDoc, conversationId: id, context: .background))
            #expect(try JSONValue(encoding: live) == current["value"])
            let retry = try #require(kind == "generation" ? live.generation?.retry : live.compactions?.first?.retry)
            let fields = kind == "generation" ? current["value"]?["generation"]?["retry"] :
                current["value"]?["compactions"]?[0]?["retry"]
            #expect(try JSONValue(encoding: retry).jsonText() == fields?.jsonText())
            #expect(retry.from == (old ? retry.at : 1_000))
            #expect(retry.at == 61_000)
            try await assertRaw(storage, docId: docId, matches: original)
            if old {
                _ = try await session.commit({ tx in try await tx.doc(LiveDoc, conversationId: id) }, context: .background)
                try await assertRaw(storage, docId: docId, matches: current)
            }
            let expected = DocumentDefinitionError("Document \(docId.rawValue) (pi.live) has newer version 4 than 3")
            let legacy = try version3Token()
            await #expect(throws: expected) {
                _ = try await session.snapshot(legacy, conversationId: id, context: .background)
            }
        } catch {
            try? await session.close(context: .background)
            throw error
        }
        try await session.close(context: .background)
    }

    private func writeSwiftFile(_ path: URL, backend: String, old: Bool, kind: String, cases: JSONValue) async throws {
        let storage = try await open(path, backend: backend)
        let session = try await Session.open(storage: storage, now: { 1_000 }, context: .background)
        do {
            let id = try await session.commit({ tx in try await tx.createRootConversation().id }, context: .background)
            let source = try #require(cases[old ? "old" : "new"]?["value"]?.objectValue)
            let legacy = try version3Token()
            try await session.commit({ tx in
                if old {
                    let draft = try await tx.doc(legacy, conversationId: id)
                    for (key, value) in source { try draft.set(key, value) }
                } else {
                    let draft = try await tx.doc(LiveDoc, conversationId: id)
                    for (key, value) in source {
                        if key == "generation", kind == "generation" {
                            var generation = try value.decode(LiveGeneration.self)
                            let error = try #require(generation.retry).error
                            generation.retry = LiveRetry(from: 1_000, at: 61_000, error: error)
                            try draft.set(key, JSONValue(encoding: generation))
                        } else if key == "compactions", kind == "compaction" {
                            var statuses = try value.decode([CompactionStatus].self)
                            let error = try #require(statuses.first?.retry).error
                            statuses[0].retry = LiveRetry(from: 1_000, at: 61_000, error: error)
                            try draft.set(key, JSONValue(encoding: statuses))
                        } else {
                            try draft.set(key, value)
                        }
                    }
                }
            }, context: .background)
        } catch {
            try? await session.close(context: .background)
            throw error
        }
        try await session.close(context: .background)
    }

    @Test func taggedAndSwiftReadersOpenEachOthersVersion3And4Retries() async throws {
        let directory = try sqliteTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try JSONValue(jsonData: Data(contentsOf: scripts.appendingPathComponent("live-retry-v190.json")))
        try runTaggedDriver("--prepare", directory: directory)
        for backend in ["sqlite", "prefix", "jsonl"] {
            for kind in ["generation", "compaction"] {
                let cases = try #require(fixture[kind])
                for old in [true, false] {
                    let input = directory.appendingPathComponent("\(backend)-\(old ? "old" : "new")-\(kind)")
                    try await readTaggedFile(input, backend: backend, old: old, kind: kind, cases: cases)
                    let output = directory.appendingPathComponent("\(backend)-swift\(old ? "-old" : "")-\(kind)")
                    try await writeSwiftFile(output, backend: backend, old: old, kind: kind, cases: cases)
                }
            }
        }
        try runTaggedDriver("--verify", directory: directory)
    }
}
#endif
