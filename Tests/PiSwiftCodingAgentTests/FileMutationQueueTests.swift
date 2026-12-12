import Foundation
import Testing
import PiSwiftAI
import PiSwiftAgent
@testable import PiSwiftCodingAgent

private struct MutationGate: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream(of: Void.self)
    }

    func wait() async { for await _ in stream {} }
    func open() { continuation.finish() }
}

private struct MutationFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mutation-\(UUID().uuidString)")

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
    func path(_ name: String) -> String { root.appendingPathComponent(name).path }
}

@Suite(.timeLimit(.minutes(1))) struct FileMutationQueueTests {
    enum PathPair: Sendable, CaseIterable {
        case same, symlink, distinct, missingBelowSymlink
    }

    @Test(arguments: PathPair.allCases) func queueSerializesOnlyMatchingPaths(_ pair: PathPair) async throws {
        let fixture = try MutationFixture()
        defer { fixture.remove() }
        let firstPath: String
        let secondPath: String
        switch pair {
        case .same:
            firstPath = fixture.path("new.txt")
            secondPath = fixture.root.path + "/unused/.././new.txt"
        case .symlink:
            firstPath = fixture.path("target.txt")
            secondPath = fixture.path("alias.txt")
            try writeMutationFile(firstPath, "hello\n")
            try FileManager.default.createSymbolicLink(atPath: secondPath, withDestinationPath: firstPath)
        case .distinct:
            firstPath = fixture.path("a.txt")
            secondPath = fixture.path("b.txt")
        case .missingBelowSymlink:
            try FileManager.default.createDirectory(atPath: fixture.path("real"), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: fixture.path("alias"), withDestinationPath: "real")
            firstPath = fixture.path("real/new.txt")
            secondPath = fixture.path("alias/new.txt")
        }

        let started = MutationGate()
        let release = MutationGate()
        let order = LockedState<[String]>([])
        let queue = FileMutationQueue.shared
        let first = Task {
            defer { started.open() }
            try await queue.withFileLock(firstPath) {
                order.withLock { $0.append("first:start") }
                started.open()
                await release.wait()
                order.withLock { $0.append("first:end") }
            }
        }
        await started.wait()
        let second = Task {
            try await queue.withFileLock(secondPath) { order.withLock { $0.append("second") } }
        }
        let serial = pair == .same || pair == .symlink
        let timer = Task {
            try? await Task.sleep(for: .milliseconds(serial ? 60 : 1_000))
            release.open()
        }
        try await second.value
        timer.cancel()
        try await first.value
        let expected = serial ? ["first:start", "first:end", "second"] : ["first:start", "second", "first:end"]
        #expect(order.withLock { $0 } == expected)
    }

    @Test func queuePropagatesOtherRealPathErrors() async throws {
        let fixture = try MutationFixture()
        defer { fixture.remove() }
        let loop = fixture.path("loop")
        try FileManager.default.createSymbolicLink(atPath: loop, withDestinationPath: "loop")
        await #expect(throws: POSIXError(.ELOOP)) {
            try await FileMutationQueue.shared.withFileLock(loop) {
                Issue.record("Mutation ran for a symlink loop")
            }
        }
    }

    @Test(arguments: [false, true]) func editAndWriteShareTheQueue(_ replaceWithWrite: Bool) async throws {
        let fixture = try MutationFixture()
        defer { fixture.remove() }
        let file = fixture.path("parallel.txt")
        try writeMutationFile(file, "alpha\nbeta\ngamma\n")
        let probe = MutationWriteProbe(firstContent: "ALPHA\nbeta\ngamma\n")
        let edit = mutationEdit(cwd: fixture.root.path, probe: probe)
        let write = createWriteTool(cwd: fixture.root.path, writeFile: probe.write)
        let first = Task {
            defer { probe.started.open() }
            return try await edit.execute("first", mutationEditArguments(file, from: "alpha", to: "ALPHA"), nil, nil)
        }
        await probe.started.wait()
        let second = Task {
            if replaceWithWrite {
                return try await write.execute("second", mutationWriteArguments(file, "replacement\n"), nil, nil)
            }
            return try await edit.execute("second", mutationEditArguments(file, from: "beta", to: "BETA"), nil, nil)
        }
        try? await Task.sleep(for: .milliseconds(60))
        probe.release.open()
        _ = try await (first.value, second.value)
        #expect(try String(contentsOfFile: file, encoding: .utf8) ==
            (replaceWithWrite ? "replacement\n" : "ALPHA\nBETA\ngamma\n"))
    }

    @Test(arguments: [false, true]) func abortKeepsQueueLockedUntilTheWriteFinishes(_ useEdit: Bool) async throws {
        let fixture = try MutationFixture()
        defer { fixture.remove() }
        let file = fixture.path("abort.txt")
        try writeMutationFile(file, "alpha\nbeta\n")
        let probe = MutationWriteProbe(firstContent: useEdit ? "ALPHA\nbeta\n" : "first\n")
        let tool = useEdit ? mutationEdit(cwd: fixture.root.path, probe: probe)
            : createWriteTool(cwd: fixture.root.path, writeFile: probe.write)
        let token = CancellationToken()
        let firstArgs = useEdit ? mutationEditArguments(file, from: "alpha", to: "ALPHA")
            : mutationWriteArguments(file, "first\n")
        let secondArgs = useEdit ? mutationEditArguments(file, from: "beta", to: "BETA")
            : mutationWriteArguments(file, "second\n")

        let first = Task {
            defer { probe.started.open() }
            return try await tool.execute("first", firstArgs, token, nil)
        }
        await probe.started.wait()
        token.cancel()
        let second = Task { try await tool.execute("second", secondArgs, nil, nil) }
        try? await Task.sleep(for: .milliseconds(60))
        probe.release.open()
        do {
            _ = try await first.value
            Issue.record("Expected the first mutation to report the abort")
        } catch {
            #expect(error.localizedDescription == "Operation aborted")
        }
        _ = try await second.value
        #expect(try String(contentsOfFile: file, encoding: .utf8) == (useEdit ? "ALPHA\nBETA\n" : "second\n"))
    }
}

private struct MutationWriteProbe: Sendable {
    let firstContent: String
    let started = MutationGate()
    let release = MutationGate()
    private let settled = LockedState(false)

    func write(_ path: String, _ content: String) async throws {
        if content == firstContent {
            started.open()
            await release.wait()
            try writeMutationFile(path, content)
            settled.withLock { $0 = true }
        } else {
            #expect(settled.withLock { $0 })
            try writeMutationFile(path, content)
        }
    }
}

private func mutationEdit(cwd: String, probe: MutationWriteProbe) -> AgentTool {
    createEditTool(cwd: cwd, generateDiff: { path, base, changed, replacements in
        generateEditDiff(path: path, baseContent: base, newContent: changed, replacements: replacements)
    }, writeFile: probe.write)
}

private func mutationEditArguments(_ path: String, from old: String, to new: String) -> [String: AnyCodable] {
    ["path": AnyCodable(path), "edits": AnyCodable([["oldText": old, "newText": new]])]
}

private func mutationWriteArguments(_ path: String, _ content: String) -> [String: AnyCodable] {
    ["path": AnyCodable(path), "content": AnyCodable(content)]
}
