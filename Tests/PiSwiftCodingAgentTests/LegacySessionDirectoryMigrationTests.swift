import Foundation
import PiSwiftCodingAgent
import Testing

private struct MigrationProfile {
    let agent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    var sessions: URL { agent.appendingPathComponent("sessions", isDirectory: true) }

    func file(_ folder: String, _ name: String) -> URL {
        sessions.appendingPathComponent(folder, isDirectory: true).appendingPathComponent(name)
    }

    func write(_ bytes: Data, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: agent) }
}

private func migrationSession(_ cwd: String, parent: URL? = nil, body: Data = Data()) throws -> Data {
    var header = ["type": "session", "cwd": cwd, "id": "test-id", "timestamp": "2025-01-01T00:00:00Z",
                  "extra": "keep this field"]
    if let parent { header["parentSession"] = parent.path }
    var result = try JSONEncoder().encode(header)
    result.append(contentsOf: [0x0D, 0x0A])
    result.append(body)
    return result
}

private func checkMigrationLink(_ file: URL, target: URL, body: Data) throws {
    let data = try Data(contentsOf: file)
    let lf = try #require(data.firstIndex(of: 0x0A))
    #expect(data[lf - 1] == 0x0D)
    let header = try #require(JSONSerialization.jsonObject(with: data[..<lf]) as? [String: String])
    #expect(header["parentSession"] == target.path)
    #expect(header["extra"] == "keep this field")
    #expect(data.suffix(from: lf + 1) == body)
}

@Suite struct LegacySessionDirectoryMigrationTests {
    @Test func movesSessionsAndRepairsLinksAcrossFolders() throws {
        let profile = MigrationProfile()
        defer { profile.cleanUp() }
        let old = "---tmp-work--"
        let new = "--tmp-work--"
        let parent = profile.file(old, "b-parent.jsonl")
        let target = profile.file(new, "b-parent.jsonl")
        let movedChild = profile.file(old, "a-child.jsonl")
        let otherChild = profile.file("--project--", "child.jsonl")
        let external = profile.agent.appendingPathComponent("custom/child.jsonl")
        let parentData = try migrationSession("/tmp/work", body: Data([0xFF, 0x0A]))
        var body = Data("{\"parentSession\":\"".utf8)
        body.append(Data(parent.path.utf8))
        body.append(Data("\"}\r\n".utf8))
        body.append(contentsOf: [0xFF, 0x00])
        let childData = try migrationSession("/tmp/work", parent: parent, body: body)
        try profile.write(parentData, to: parent)
        try profile.write(childData, to: movedChild)
        try profile.write(try migrationSession("/project", parent: parent, body: body), to: otherChild)
        let lastUsed = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: lastUsed], ofItemAtPath: otherChild.path)
        try profile.write(childData, to: external)
        try profile.write(Data(), to: profile.file(old, ".DS_Store"))

        let report = try migrateLegacySessionDirectories(agentDir: profile.agent.path)
        #expect(report.movedFileCount == 2)
        #expect(report.rewrittenParentLinkCount == 2)
        #expect(report.skippedConflicts.isEmpty)
        #expect(report.removedFolders == [parent.deletingLastPathComponent().path])
        #expect(!FileManager.default.fileExists(atPath: parent.deletingLastPathComponent().path))
        #expect(try Data(contentsOf: target) == parentData)
        let newChild = profile.file(new, "a-child.jsonl")
        try checkMigrationLink(newChild, target: target, body: body)
        try checkMigrationLink(otherChild, target: target, body: body)
        #expect(try otherChild.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == lastUsed)
        #expect(try Data(contentsOf: external) == childData)

        let rewritten = try Data(contentsOf: newChild)
        let second = try migrateLegacySessionDirectories(agentDir: profile.agent.path)
        #expect(second.movedFileCount == 0)
        #expect(second.rewrittenParentLinkCount == 0)
        #expect(second.skippedConflicts.isEmpty)
        #expect(second.removedFolders.isEmpty)
        #expect(try Data(contentsOf: newChild) == rewritten)
    }

    @Test func keepsConflictsAndChecksEachHeaderInAMixedFolder() throws {
        let profile = MigrationProfile()
        defer { profile.cleanUp() }
        let old = "---tmp-mixed--"
        let new = "--tmp-mixed--"
        let conflict = profile.file(old, "conflict.jsonl")
        let existing = profile.file(new, "conflict.jsonl")
        let source = profile.file(old, "move.jsonl")
        let destination = profile.file(new, "move.jsonl")
        let existingBytes = Data("existing destination".utf8)
        let bytes = try migrationSession("/tmp/mixed")
        let referencesConflict = try migrationSession("/tmp/mixed", parent: conflict)
        try profile.write(bytes, to: conflict)
        try profile.write(existingBytes, to: existing)
        try profile.write(referencesConflict, to: source)

        let retained = [
            profile.file(old, "elsewhere.jsonl"): try migrationSession("/tmp/other"),
            profile.file(old, "no-cwd.jsonl"): Data(#"{"type":"session"}"#.utf8),
            profile.file(old, "message.jsonl"): Data(#"{"type":"message","cwd":"/tmp/mixed"}"#.utf8),
            profile.file(old, "bad.jsonl"): Data("invalid header".utf8),
            profile.file(old, "notes.txt"): bytes,
            profile.file("custom", "session.jsonl"): bytes,
        ]
        for (file, data) in retained { try profile.write(data, to: file) }

        let report = try migrateLegacySessionDirectories(agentDir: profile.agent.path)
        #expect(report.movedFileCount == 1)
        #expect(report.skippedConflicts == [conflict.path])
        #expect(report.rewrittenParentLinkCount == 0)
        #expect(report.removedFolders.isEmpty)
        #expect(try Data(contentsOf: conflict) == bytes)
        #expect(try Data(contentsOf: existing) == existingBytes)
        #expect(try Data(contentsOf: destination) == referencesConflict)
        #expect(!FileManager.default.fileExists(atPath: source.path))
        for (file, data) in retained {
            #expect(try Data(contentsOf: file) == data)
        }

        let second = try migrateLegacySessionDirectories(agentDir: profile.agent.path)
        #expect(second.movedFileCount == 0)
        #expect(second.skippedConflicts == [conflict.path])
        #expect(second.rewrittenParentLinkCount == 0)
        #expect(second.removedFolders.isEmpty)
    }

    @Test func handlesOverlappingFolderNamesInOneRun() throws {
        let profile = MigrationProfile()
        defer { profile.cleanUp() }
        // The old folder for /x is the new folder for /-x.
        let outer = profile.file("----x--", "same.jsonl")
        let middle = profile.file("---x--", "same.jsonl")
        let inner = profile.file("--x--", "same.jsonl")
        let child = profile.file("--other--", "child.jsonl")
        let original = try migrationSession("/x")
        try profile.write(original, to: middle)
        try profile.write(try migrationSession("/-x", parent: middle), to: outer)
        try profile.write(try migrationSession("/other", parent: outer), to: child)

        let report = try migrateLegacySessionDirectories(agentDir: profile.agent.path)
        #expect(report.movedFileCount == 2)
        #expect(report.skippedConflicts.isEmpty)
        #expect(report.rewrittenParentLinkCount == 2)
        #expect(try Data(contentsOf: inner) == original)
        try checkMigrationLink(middle, target: inner, body: Data())
        try checkMigrationLink(child, target: middle, body: Data())
        let second = try migrateLegacySessionDirectories(agentDir: profile.agent.path)
        #expect(second.movedFileCount == 0)
        #expect(second.rewrittenParentLinkCount == 0)
    }

    @Test func restoresFilesAfterADestinationError() throws {
        let profile = MigrationProfile()
        defer { profile.cleanUp() }
        let first = profile.file("---x--", "parent.jsonl")
        let second = profile.file("---blocked--", "child.jsonl")
        let parent = try migrationSession("/x")
        let child = try migrationSession("/blocked", parent: first)
        try profile.write(parent, to: first)
        try profile.write(child, to: second)
        let obstruction = profile.sessions.appendingPathComponent("--blocked--")
        try profile.write(Data(), to: obstruction)

        #expect(throws: (any Error).self) {
            try migrateLegacySessionDirectories(agentDir: profile.agent.path)
        }
        #expect(try Data(contentsOf: first) == parent)
        #expect(try Data(contentsOf: second) == child)
        #expect(!FileManager.default.fileExists(atPath: profile.file("--x--", "parent.jsonl").path))

        try FileManager.default.removeItem(at: obstruction)
        let report = try migrateLegacySessionDirectories(agentDir: profile.agent.path)
        #expect(report.movedFileCount == 2)
        #expect(report.rewrittenParentLinkCount == 1)
    }

    @Test func missingProfileHasNoChanges() throws {
        let profile = MigrationProfile()
        defer { profile.cleanUp() }
        let report = try migrateLegacySessionDirectories(agentDir: profile.agent.path)
        #expect(report.movedFileCount == 0)
        #expect(report.skippedConflicts.isEmpty)
        #expect(report.rewrittenParentLinkCount == 0)
        #expect(report.removedFolders.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: profile.agent.path))
    }
}
