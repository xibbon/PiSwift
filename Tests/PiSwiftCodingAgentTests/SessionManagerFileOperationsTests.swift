import Foundation
import PiSwiftAI
import Testing
import TestEnvironmentSupport
@testable import PiSwiftCodingAgent

// MARK: - loadEntriesFromFile tests

@Test func loadEntriesFromFileNonExistent() {
    let entries = loadEntriesFromFile("/nonexistent/path/file.jsonl")
    #expect(entries.isEmpty)
}

@Test func loadEntriesFromFileEmpty() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let file = tempDir.appendingPathComponent("empty.jsonl")
    try "".write(to: file, atomically: true, encoding: .utf8)

    let entries = loadEntriesFromFile(file.path)
    #expect(entries.isEmpty)
}

@Test func loadEntriesFromFileNoHeader() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let file = tempDir.appendingPathComponent("no-header.jsonl")
    try "{\"type\":\"message\",\"id\":\"1\"}\n".write(to: file, atomically: true, encoding: .utf8)

    let entries = loadEntriesFromFile(file.path)
    #expect(entries.isEmpty)
}

@Test func loadEntriesFromFileMalformed() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let file = tempDir.appendingPathComponent("malformed.jsonl")
    try "not json\n".write(to: file, atomically: true, encoding: .utf8)

    let entries = loadEntriesFromFile(file.path)
    #expect(entries.isEmpty)
}

@Test func loadEntriesFromFileValid() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let file = tempDir.appendingPathComponent("valid.jsonl")
    let content = """
    {"type":"session","id":"abc","timestamp":"2025-01-01T00:00:00Z","cwd":"/tmp"}
    {"type":"message","id":"1","parentId":null,"timestamp":"2025-01-01T00:00:01Z","message":{"role":"user","content":"hi","timestamp":1}}
    """
    try content.write(to: file, atomically: true, encoding: .utf8)

    let entries = loadEntriesFromFile(file.path)
    #expect(entries.count == 2)
    #expect(entries[0].type == "session")
    #expect(entries[1].type == "message")
}

@Test func loadEntriesFromFileSkipsMalformedLines() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let file = tempDir.appendingPathComponent("mixed.jsonl")
    let content = """
    {"type":"session","id":"abc","timestamp":"2025-01-01T00:00:00Z","cwd":"/tmp"}
    not valid json
    {"type":"message","id":"1","parentId":null,"timestamp":"2025-01-01T00:00:01Z","message":{"role":"user","content":"hi","timestamp":1}}
    """
    try content.write(to: file, atomically: true, encoding: .utf8)

    let entries = loadEntriesFromFile(file.path)
    #expect(entries.count == 2)
}

// MARK: - isValidSessionFile tests

@Test func isValidSessionFileNonExistent() {
    #expect(!isValidSessionFile("/nonexistent/path/file.jsonl"))
}

@Test func isValidSessionFileEmpty() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let file = tempDir.appendingPathComponent("empty.jsonl")
    try "".write(to: file, atomically: true, encoding: .utf8)

    #expect(!isValidSessionFile(file.path))
}

@Test func isValidSessionFileNoHeader() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let file = tempDir.appendingPathComponent("no-header.jsonl")
    try "{\"type\":\"message\",\"id\":\"1\"}\n".write(to: file, atomically: true, encoding: .utf8)

    #expect(!isValidSessionFile(file.path))
}

@Test func isValidSessionFileValid() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let file = tempDir.appendingPathComponent("valid.jsonl")
    try "{\"type\":\"session\",\"id\":\"abc\",\"timestamp\":\"2025-01-01T00:00:00Z\",\"cwd\":\"/tmp\"}\n".write(to: file, atomically: true, encoding: .utf8)

    #expect(isValidSessionFile(file.path))
}

// MARK: - findMostRecentSession tests

@Test func findMostRecentSessionEmptyDir() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    #expect(findMostRecentSession(tempDir.path) == nil)
}

@Test func findMostRecentSessionNonExistent() {
    #expect(findMostRecentSession("/nonexistent/path") == nil)
}

@Test func findMostRecentSessionIgnoresNonJsonl() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    try "hello".write(to: tempDir.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
    try "{}".write(to: tempDir.appendingPathComponent("file.json"), atomically: true, encoding: .utf8)

    #expect(findMostRecentSession(tempDir.path) == nil)
}

@Test func findMostRecentSessionIgnoresInvalid() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    try "{\"type\":\"message\"}\n".write(to: tempDir.appendingPathComponent("invalid.jsonl"), atomically: true, encoding: .utf8)

    #expect(findMostRecentSession(tempDir.path) == nil)
}

@Test func findMostRecentSessionSingleValid() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let file = tempDir.appendingPathComponent("session.jsonl")
    try "{\"type\":\"session\",\"id\":\"abc\",\"timestamp\":\"2025-01-01T00:00:00Z\",\"cwd\":\"/tmp\"}\n".write(to: file, atomically: true, encoding: .utf8)

    #expect(findMostRecentSession(tempDir.path) == file.path)
}

@Test func findMostRecentSessionReturnsNewest() async throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let file1 = tempDir.appendingPathComponent("older.jsonl")
    let file2 = tempDir.appendingPathComponent("newer.jsonl")

    try "{\"type\":\"session\",\"id\":\"old\",\"timestamp\":\"2025-01-01T00:00:00Z\",\"cwd\":\"/tmp\"}\n".write(to: file1, atomically: true, encoding: .utf8)
    try await Task.sleep(for: .milliseconds(50))
    try "{\"type\":\"session\",\"id\":\"new\",\"timestamp\":\"2025-01-01T00:00:00Z\",\"cwd\":\"/tmp\"}\n".write(to: file2, atomically: true, encoding: .utf8)

    #expect(findMostRecentSession(tempDir.path) == file2.path)
}

@Test func findMostRecentSessionSkipsInvalidReturnsValid() async throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let invalid = tempDir.appendingPathComponent("invalid.jsonl")
    let valid = tempDir.appendingPathComponent("valid.jsonl")

    try "{\"type\":\"not-session\"}\n".write(to: invalid, atomically: true, encoding: .utf8)
    try await Task.sleep(for: .milliseconds(50))
    try "{\"type\":\"session\",\"id\":\"abc\",\"timestamp\":\"2025-01-01T00:00:00Z\",\"cwd\":\"/tmp\"}\n".write(to: valid, atomically: true, encoding: .utf8)

    #expect(findMostRecentSession(tempDir.path) == valid.path)
}

// MARK: - SessionManager.open with corrupted files

@Test func openInitializesEmptyFile() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let emptyFile = tempDir.appendingPathComponent("empty.jsonl")
    try "".write(to: emptyFile, atomically: true, encoding: .utf8)

    let sm = try SessionManager.open(emptyFile.path, tempDir.path)

    #expect(!sm.getSessionId().isEmpty)
    #expect(sm.getHeader() != nil)
    #expect(sm.getHeader()?.type == "session")

    let content = try String(contentsOf: emptyFile, encoding: .utf8)
    let lines = content.split(separator: "\n", omittingEmptySubsequences: true)
    #expect(lines.count == 1)
    let header = try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
    #expect(header?["type"] as? String == "session")
    #expect(header?["id"] as? String == sm.getSessionId())
}

@Test func openRejectsFileWithoutHeader() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("no-header.jsonl")
    let contents = Data(#"{"type":"message","id":"orphaned"}"#.utf8)
    try contents.write(to: file)

    do {
        _ = try SessionManager.open(file.path, root.path)
        Issue.record("Expected an invalid session file error")
    } catch SessionManagerError.invalidSessionFile(let path) {
        #expect(path == file.path)
    }
    #expect(try Data(contentsOf: file) == contents)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [file.lastPathComponent])
}

@Test func openPreservesExplicitPath() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let explicitPath = tempDir.appendingPathComponent("my-session.jsonl")
    let sm = try SessionManager.open(explicitPath.path, tempDir.path)

    #expect(sm.getSessionFile() == explicitPath.path)
    #expect(!FileManager.default.fileExists(atPath: explicitPath.path))
    try sm.appendMessageChecked(userMsg("first"))
    #expect(try SessionManager.open(explicitPath.path).getEntryCount() == 1)
}

@Test func setSessionFileAdvancesSessionGeneration() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let other = try SessionManager.open(tempDir.appendingPathComponent("other.jsonl").path, tempDir.path)
    try other.appendMessageChecked(userMsg("other"))
    let sm = SessionManager.create(tempDir.path, tempDir.path)
    for _ in 0..<3 { _ = sm.newSession() }
    let before = sm.sessionGeneration
    #expect(before > other.sessionGeneration)
    sm.setSessionFile(other.getSessionFile()!)
    // A cache warm that started before the switch must not match the replacement session.
    #expect(sm.getSessionFile() == other.getSessionFile())
    #expect(sm.sessionGeneration > before)
}

@Test func openUsesCwdOverrideInsteadOfHeaderCwd() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let storedCwd = tempDir.appendingPathComponent("stored-project").path
    let overrideCwd = tempDir.appendingPathComponent("override-project").path
    let file = tempDir.appendingPathComponent("session.jsonl")
    let header = #"{"type":"session","version":3,"id":"abc","timestamp":"2025-01-01T00:00:00Z","cwd":"\#(storedCwd)"}"#
    try (header + "\n").write(to: file, atomically: true, encoding: .utf8)

    for cwdOverride in [nil, overrideCwd] {
        let opened = try SessionManager.open(file.path, tempDir.path, cwdOverride)
        #expect(opened.getSessionId() == "abc")
        #expect(opened.getCwd() == (cwdOverride ?? storedCwd))
        // The override does not change the header of the file.
        #expect(opened.getHeader()?.cwd == storedCwd)

        let validated = try SessionManager.openValidated(file.path, tempDir.path, cwdOverride)
        #expect(validated.getCwd() == (cwdOverride ?? storedCwd))
    }
}

@Test func sessionStartedAfterOpenWithCwdOverrideRecordsTheOverride() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    // The project folder moved after the session was written, so the stored cwd is stale.
    let staleCwd = tempDir.appendingPathComponent("old-container/project").path
    let currentCwd = tempDir.appendingPathComponent("new-container/project").path
    let file = tempDir.appendingPathComponent("session.jsonl")
    let header = #"{"type":"session","version":3,"id":"abc","timestamp":"2025-01-01T00:00:00Z","cwd":"\#(staleCwd)"}"#
    try (header + "\n").write(to: file, atomically: true, encoding: .utf8)

    let sm = try SessionManager.open(file.path, tempDir.path, currentCwd)
    guard let newFile = sm.newSession() else {
        Issue.record("expected persisted session file")
        return
    }
    #expect(sm.getHeader()?.cwd == currentCwd)
    let content = try String(contentsOfFile: newFile, encoding: .utf8)
    let firstLine = content.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
    let newHeader = try JSONSerialization.jsonObject(with: Data(firstLine.utf8)) as? [String: Any]
    #expect(newHeader?["cwd"] as? String == currentCwd)
}

@Test func createUsesExplicitSessionIdForPersistedHeader() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("session-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let sm = try SessionManager.create(tempDir.path, tempDir.path, sessionId: "fixed-session-id")
    sm.appendMessage(userMsg("hello"))
    sm.appendMessage(assistantMsg("hi"))

    #expect(sm.getSessionId() == "fixed-session-id")
    guard let sessionFile = sm.getSessionFile() else {
        Issue.record("expected persisted session file")
        return
    }
    let content = try String(contentsOfFile: sessionFile, encoding: .utf8)
    let firstLine = content.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
    let header = try JSONSerialization.jsonObject(with: Data(firstLine.utf8)) as? [String: Any]
    #expect(header?["id"] as? String == "fixed-session-id")
}

@Test func sessionDirEnvironmentOverrideExpandsTilde() {
    let resolved = getSessionDirEnvironmentOverride([
        ENV_CODING_AGENT_SESSION_DIR: "~/pi-sessions"
    ])
    #expect(resolved == URL(fileURLWithPath: getHomeDir()).appendingPathComponent("pi-sessions").path)
}

@Test func openRejectsDirectory() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    #expect(throws: SessionManagerError.self) { try SessionManager.open(directory.path) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
}

// A private profile keeps each directory test independent of the user's sessions.
private func withSessionDirectoryProfile(_ test: (URL) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let previous = ProcessInfo.processInfo.environment[ENV_AGENT_DIR]
    setenv(ENV_AGENT_DIR, root.appendingPathComponent("profile").path, 1)
    defer {
        if let previous { setenv(ENV_AGENT_DIR, previous, 1) } else { unsetenv(ENV_AGENT_DIR) }
    }
    try test(root)
}

@Test(.processEnvironment) func openedSessionUsesDefaultOfOverriddenCwdForNewFiles() throws {
    try withSessionDirectoryProfile { root in
        let a = root.appendingPathComponent("a").path
        let b = root.appendingPathComponent("b").path
        let source = SessionManager.create(a)
        try source.appendMessageChecked(userMsg("original"))
        let path = try #require(source.getSessionFile())

        let reopened = try SessionManager.openValidated(path, nil, b)
        #expect(reopened.getSessionFile() == path)
        let defaultB = SessionManager.create(b).getSessionDir()
        #expect(reopened.getSessionDir() == defaultB)
        #expect(reopened.getCustomSessionDir() == nil)
        #expect(reopened.usesDefaultSessionDir())
        let next = try #require(reopened.newSession())
        try reopened.appendMessageChecked(userMsg("new"))
        #expect(URL(fileURLWithPath: next).deletingLastPathComponent().path == defaultB)
        #expect(try SessionManager.open(next).getHeader()?.cwd == b)
    }
}

@Test(.processEnvironment) func explicitCustomSessionDirectorySurvivesOpen() throws {
    try withSessionDirectoryProfile { root in
        let custom = root.appendingPathComponent("flat").path
        let source = SessionManager.create(root.appendingPathComponent("a").path, custom)
        try source.appendMessageChecked(userMsg("saved"))
        let reopened = try SessionManager.open(try #require(source.getSessionFile()), custom, root.path)
        #expect(reopened.getSessionDir() == custom)
        #expect(reopened.getCustomSessionDir() == custom)
        #expect(!reopened.usesDefaultSessionDir())
    }
}

@Test(.processEnvironment) func explicitDefaultAndSymlinkUseDefaultStorage() throws {
    try withSessionDirectoryProfile { root in
        let cwd = root.appendingPathComponent("project").path
        let dir = SessionManager.create(cwd).getSessionDir()
        let parent = URL(fileURLWithPath: dir).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let storeAlias = root.appendingPathComponent("store-alias")
        try FileManager.default.createSymbolicLink(at: storeAlias, withDestinationURL: parent)
        let missing = storeAlias.appendingPathComponent(URL(fileURLWithPath: dir).lastPathComponent)
        #expect(SessionManager.create(cwd, missing.path).getCustomSessionDir() == nil)
        #expect(!FileManager.default.fileExists(atPath: dir))
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: dir)
        for candidate in [dir, dir + "/./", alias.path, ""] {
            let session = SessionManager.create(cwd, candidate)
            #expect(session.getSessionDir() == dir)
            #expect(session.usesDefaultSessionDir())
            #expect(session.getCustomSessionDir() == nil)
        }
        let memory = SessionManager.inMemory(cwd)
        #expect(memory.usesDefaultSessionDir())
        #expect(memory.getCustomSessionDir() == nil)
        #expect(memory.getSessionDir().isEmpty)
        #expect(memory.getResumeTarget() == nil)
    }
}

@Test(.processEnvironment) func openingExternalSessionDefersDirectoryCreation() throws {
    try withSessionDirectoryProfile { root in
        let cwd = root.appendingPathComponent("missing").path
        let source = SessionManager.create(cwd, root.path)
        try source.appendMessageChecked(userMsg("saved"))
        let path = try #require(source.getSessionFile())
        let opened = try SessionManager.openValidated(path)
        let destination = opened.getSessionDir()
        #expect(!FileManager.default.fileExists(atPath: destination))
        try opened.appendMessageChecked(userMsg("continued"))
        #expect(try SessionManager.open(path).getEntryCount() == 2)
        #expect(!FileManager.default.fileExists(atPath: destination))
        let next = try #require(opened.newSession())
        try opened.appendMessageChecked(userMsg("new"))
        #expect(URL(fileURLWithPath: next).deletingLastPathComponent().path == destination)
        #expect(FileManager.default.fileExists(atPath: next))
    }
}

@Test(.processEnvironment) func externalSessionResumesByFullPath() throws {
    try withSessionDirectoryProfile { root in
        let source = try SessionManager.create(root.path, root.path, sessionId: "resume-me")
        #expect(source.getResumeTarget() == nil)
        try source.appendMessageChecked(userMsg("saved"))
        let path = try #require(source.getSessionFile())
        #expect(source.getResumeTarget() == "resume-me")
        let opened = try SessionManager.open(path)
        #expect(opened.isPersisted())
        #expect(opened.getCustomSessionDir() == nil)
        #expect(opened.getResumeTarget() == path)
        let custom = root.appendingPathComponent("other").path
        let outsideCustom = try SessionManager.open(path, custom)
        #expect(outsideCustom.getCustomSessionDir() == custom)
        #expect(outsideCustom.getResumeTarget() == path)
        try FileManager.default.removeItem(atPath: path)
        #expect(opened.getResumeTarget() == nil)
    }
}

@Test(.processEnvironment) func continuesExistingSwiftProfileWithEncodedLeadingSlash() throws {
    try withSessionDirectoryProfile { root in
        let folder = root.appendingPathComponent("profile/sessions/---work-acme--")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("saved.jsonl").path
        let header = #"{"type":"session","version":3,"id":"saved","cwd":"/work/acme","timestamp":"2025-01-01T00:00:00Z"}"#
        try (header + "\n").write(toFile: path, atomically: true, encoding: .utf8)

        let cwd = "/work/acme"
        let tagFolder = root.appendingPathComponent("profile/sessions/--work-acme--")
        let manager = SessionManager.continueRecent(cwd)
        #expect(manager.getSessionId() == "saved")
        #expect(manager.getSessionDir() == tagFolder.path)
        #expect(manager.getSessionFile() == path)
        #expect(manager.getCustomSessionDir() == nil)
        #expect(manager.getResumeTarget() == "saved")
        #expect(SessionManager.findById(cwd, "saved") == path)

        let opened = try SessionManager.open(path, folder.path)
        #expect(opened.getCustomSessionDir() == nil)
        let leaf = try opened.appendMessageChecked(userMsg("continued here"))
        #expect(try SessionManager.open(path).getLeafId() == leaf)
        let fork = try SessionManager.forkFrom(path, cwd, folder.path)
        let forkPath = try #require(fork.getSessionFile())
        let branch = try #require(opened.createBranchedSession(leaf))
        let next = try #require(try manager.newSessionChecked())
        try manager.appendMessageChecked(userMsg("new file"))
        for file in [forkPath, branch, next] {
            #expect(URL(fileURLWithPath: file).deletingLastPathComponent().path == tagFolder.path)
            #expect(FileManager.default.fileExists(atPath: file))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["saved.jsonl"])
    }
}

@Test func sessionFolderNamesMatchTheTagAndLegacyRules() {
    let inputs = ["/Users/x", #"C:\x"#, "/", "/a:b", "", "relative/path", #"\project"#,
                  #"\\server\share"#, "//double", "/🙂/café", "/\u{301}x", "/a:\u{301}b"]
    for cwd in inputs {
        let stripped = cwd.replacingOccurrences(of: #"^[/\\]"#, with: "", options: .regularExpression)
        let tag = stripped.replacingOccurrences(of: #"[/\\:]"#, with: "-", options: .regularExpression)
        #expect(sessionFolderName(forCwd: cwd) == "--" + tag + "--")
    }
    #expect(sessionFolderName(forCwd: "/Users/x") == "--Users-x--")
    #expect(legacySessionFolderName(forCwd: "/Users/x") == "---Users-x--")
    #expect(sessionFolderName(forCwd: "/") == "----")
    #expect(legacySessionFolderName(forCwd: "/") == "-----")
    #expect(sessionFolderName(forCwd: "/a:b") == "--a-b--")
    #expect(sessionFolderName(forCwd: #"C:\x"#) == "--C--x--")
    #expect(legacySessionFolderName(forCwd: #"C:\x"#) == "--C--x--")
}

@Test(.processEnvironment) func rootSessionMigrationUsesTheTagFolder() throws {
    try withSessionDirectoryProfile { root in
        let profile = root.appendingPathComponent("profile")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let source = profile.appendingPathComponent("root-session.jsonl")
        let header = SessionHeader(version: 3, id: "root-session", timestamp: "2025-01-01T00:00:00Z",
                                   cwd: #"/work\project:x"#)
        let bytes = Data((encodeSessionHeader(header) + "\n").utf8)
        try bytes.write(to: source)
        migrateSessionsFromAgentRoot()
        let target = profile.appendingPathComponent("sessions/--work-project-x--/root-session.jsonl")
        #expect(try Data(contentsOf: target) == bytes)
        #expect(!FileManager.default.fileExists(atPath: source.path))
    }
}

@Test func listMergesBothProfileFoldersInModificationOrder() async throws {
    let profile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: profile) }
    let cwd = "/work/acme"
    let sessions = profile.appendingPathComponent("sessions")
    let current = sessions.appendingPathComponent("--work-acme--")
    let legacy = sessions.appendingPathComponent("---work-acme--")
    func save(_ id: String, in directory: URL, modified: TimeInterval) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(id + ".jsonl")
        let header = SessionHeader(version: 3, id: id, timestamp: "2025-01-01T00:00:00Z", cwd: cwd)
        try (encodeSessionHeader(header) + "\n").write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)],
                                              ofItemAtPath: file.path)
        return file.path
    }
    _ = try save("copied", in: current, modified: 100)
    let recentCopy = try save("copied", in: legacy, modified: 200)
    let currentOnly = try save("current-only", in: current, modified: 300)
    let legacyOnly = try save("legacy-only", in: legacy, modified: 400)
    let expected = [legacyOnly, currentOnly, recentCopy]
    let listed = await SessionManager.list(cwd, agentDir: profile.path)
    #expect(listed.map(\.path) == expected)
    let all = await SessionManager.listAll(inAgentDir: profile.path)
    func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
    #expect(all.map { resolved($0.path) } == expected.map(resolved))
}

@Test func listAllCustomDirectoryPublishesEveryCwdAndHonorsCancellation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let custom = root.appendingPathComponent("flat").path
    for (index, cwd) in ["a", "b", "a"].enumerated() {
        let session = try SessionManager.create(root.appendingPathComponent(cwd).path, custom, sessionId: "s\(index)")
        try session.appendMessageChecked(userMsg("saved"))
    }
    let nested = SessionManager.create(root.path, root.appendingPathComponent("flat/nested").path)
    try nested.appendMessageChecked(userMsg("nested"))
    let snapshots = LockedState<[[String]]>([])
    let result = try await SessionManager.listAll(customSessionDir: custom, onPartial: { loaded, total, partial in
        #expect(total == 3)
        #expect(loaded == partial.count)
        #expect(partial.map(\.modified) == partial.map(\.modified).sorted(by: >))
        snapshots.withLock { $0.append(partial.map(\.id)) }
    })
    #expect(Set(result.map(\.id)) == ["s0", "s1", "s2"])
    #expect(snapshots.withLock { $0.first?.count } == 1)
    #expect(snapshots.withLock { $0.last } == result.map(\.id))
    let current = await SessionManager.list(root.appendingPathComponent("a").path, custom)
    #expect(Set(current.map(\.id)) == ["s0", "s2"])

    let batches = LockedState(0)
    let cancelled = Task {
        try await SessionManager.listAll(customSessionDir: custom, onPartial: { _, _, _ in
            batches.withLock { $0 += 1 }
            withUnsafeCurrentTask { $0?.cancel() }
        })
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    #expect(batches.withLock { $0 } == 1)
}

@Test(.processEnvironment) func emptyAndMissingExternalFilesUseTheirActualParent() throws {
    try withSessionDirectoryProfile { root in
        let cwd = root.appendingPathComponent("project").path
        let empty = root.appendingPathComponent("empty.jsonl")
        try Data().write(to: empty)
        let recovered = try SessionManager.openValidated(empty.path, nil, cwd)
        #expect(isValidSessionFile(empty.path))
        #expect(recovered.getSessionFile() == empty.path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["empty.jsonl"])
        let target = root.appendingPathComponent("new-parent/external.jsonl")
        let opened = try SessionManager.openValidated(target.path, nil, cwd)
        #expect(!FileManager.default.fileExists(atPath: target.deletingLastPathComponent().path))
        try opened.appendMessageChecked(userMsg("first"))
        #expect(isValidSessionFile(target.path))
        #expect(try SessionManager.open(target.path).getHeader()?.cwd == cwd)
        #expect(!FileManager.default.fileExists(atPath: opened.getSessionDir()))
    }
}

@Test(arguments: ["user@x", "my id", "", "invalid/id", ".first", "last-", "last\n"])
func createRejectsInvalidSessionId(_ id: String) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    do {
        _ = try SessionManager.create(root.path, root.path, sessionId: id)
        Issue.record("Expected an invalid session ID error")
    } catch SessionManagerError.invalidSessionId {
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}

@Test func sdkChecksSessionIdBeforeOtherOptions() async throws {
    let options = CreateAgentSessionOptions(sessionId: "my id", toolNames: ["read", "+edit"], sessionManager: .inMemory())
    do {
        _ = try await createAgentSession(options)
        Issue.record("Expected an invalid session ID error")
    } catch SessionManagerError.invalidSessionId {
        // The session ID check also applies when the caller supplies a manager.
    }
}

@Test func invalidNewSessionKeepsActiveSession() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let manager = try SessionManager.create(root.path, root.path, sessionId: "A-1_b.2")
    let first = try manager.appendMessageChecked(userMsg("first"))
    let path = try #require(manager.getSessionFile())
    let contents = try Data(contentsOf: URL(fileURLWithPath: path))
    let options = NewSessionOptions(id: "my id")
    #expect(manager.newSession(options) == nil)
    #expect(manager.getLastWriteError() == String(describing: SessionManagerError.invalidSessionId))
    #expect(throws: SessionManagerError.self) { try manager.newSessionChecked(options) }
    #expect(manager.getSessionId() == "A-1_b.2")
    #expect(manager.getHeader()?.id == "A-1_b.2")
    #expect(manager.getSessionFile() == path)
    #expect(manager.getLeafId() == first)
    #expect(manager.getEntries().map(\.id) == [first])
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == contents)
}

@Test func invalidForkIdLeavesBothDirectoriesAlone() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = root.appendingPathComponent("source.jsonl")
    // A normal read would append a newline to this header.
    let contents = Data(#"{"type":"session","version":3,"id":"source","timestamp":"2025-01-01T00:00:00Z","cwd":"/tmp"}"#.utf8)
    try contents.write(to: source)
    let target = root.appendingPathComponent("target")
    do {
        _ = try SessionManager.forkFrom(source.path, root.path, target.path, options: .init(id: "my id"))
        Issue.record("Expected an invalid session ID error")
    } catch SessionManagerError.invalidSessionId {
        #expect(try Data(contentsOf: source) == contents)
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }
}

@Test func inMemoryAcceptsArbitraryInitialId() {
    let manager = SessionManager.inMemory(options: .init(id: "my id"))
    #expect(manager.getHeader()?.id == "my id")
    #expect(manager.getSessionId() == "my id")
    #expect(!manager.appendMessage(userMsg("first")).isEmpty)
    #expect(manager.getSessionFile() == nil)
}

@Test func isProfileSessionDirMatchesOnlyTheProfileFolder() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("profile-dir-\(UUID().uuidString)")
    let agentDir = root.appendingPathComponent("agent")
    try FileManager.default.createDirectory(at: agentDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let link = root.appendingPathComponent("agent-link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: agentDir)
    let cwd = "/work/project"
    for name in ["--work-project--", "---work-project--"] {
        let viaLink = link.appendingPathComponent("sessions").appendingPathComponent(name).path
        #expect(isProfileSessionDir(viaLink, cwd: cwd, agentDir: agentDir.path))
        #expect(!isProfileSessionDir(viaLink, cwd: "/work/other", agentDir: agentDir.path))
    }
    #expect(!isProfileSessionDir(root.appendingPathComponent("flat").path, cwd: cwd, agentDir: agentDir.path))
}
