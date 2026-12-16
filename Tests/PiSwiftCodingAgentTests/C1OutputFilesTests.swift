import Foundation
import Testing
import PiSwiftAI
import PiSwiftAgent
@testable import PiSwiftCodingAgent

private func c1ExpectPrivateOutput(_ path: String, prefix: String, extension fileExtension: String) throws {
    let url = URL(fileURLWithPath: path)
    let attributes = try FileManager.default.attributesOfItem(atPath: path)
    let permissions = try #require(attributes[.posixPermissions] as? NSNumber)
    #expect(permissions.intValue & 0o777 == 0o600)
    #expect(url.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL)
    let escapedExtension = NSRegularExpression.escapedPattern(for: fileExtension)
    #expect(url.lastPathComponent.range(of: "^\(prefix)-[0-9a-f]{16}\(escapedExtension)$", options: .regularExpression) != nil)
}

// Upstream v1.0.3 output-files.ts creates private whole-file and streamed output.
@Test func c1OutputFilesWholeAndStream() throws {
    let bytes = Data([0, 1, 2, 0xff])
    let path = try writeOutputFile(prefix: "pi-c1", extension: ".bin", data: bytes)
    defer { try? FileManager.default.removeItem(atPath: path) }
    try c1ExpectPrivateOutput(path, prefix: "pi-c1", extension: ".bin")
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == bytes)

    let file = try createOutputFileStream(prefix: "pi-c1", extension: ".log")
    defer {
        try? file.stream.close()
        try? FileManager.default.removeItem(atPath: file.path)
    }
    try c1ExpectPrivateOutput(file.path, prefix: "pi-c1", extension: ".log")
    try file.stream.write(contentsOf: bytes.prefix(2))
    try file.stream.write(contentsOf: bytes.suffix(2))
    try file.stream.close()
    try c1ExpectPrivateOutput(file.path, prefix: "pi-c1", extension: ".log")
    #expect(try Data(contentsOf: URL(fileURLWithPath: file.path)) == bytes)
    #expect(file.path != path)
}

// Upstream's wx rejects both an existing file and a symbolic link.
@Test(arguments: [false, true]) func c1OutputFilesExclusiveCreateRejectsExistingPath(link: Bool) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pi-c1-fixture-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let target = directory.appendingPathComponent("target")
    let bytes = Data("keep this data".utf8)
    try bytes.write(to: target)
    let path = link ? directory.appendingPathComponent("link") : target
    if link { try FileManager.default.createSymbolicLink(at: path, withDestinationURL: target) }
    #expect(throws: POSIXError.self) { try createOutputFileStream(at: path.path) }
    #expect(try Data(contentsOf: target) == bytes)
    if link {
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: path.path) == target.path)
    }
}

private struct C1OutputBashOperations: BashOperations {
    let chunks: [String]
    var failAfterOutput = false

    func execute(_ command: String, options: BashExecutorOptions?) async throws -> BashResult {
        for chunk in chunks { options?.onChunk?(chunk) }
        if failAfterOutput { throw POSIXError(.EIO) }
        return BashResult(output: chunks.joined(), exitCode: 0, cancelled: false, truncated: false)
    }
}

#if os(macOS)
@Test func c1OutputFilesBashToolSavesOnlyOneCopy() async throws {
    let output = String(repeating: "line\n", count: DEFAULT_MAX_LINES + 1)
    let writes = LockedState(0)
    var options = BashToolOptions(operations: SystemBashOperations())
    options.outputFileWriter = OutputFileWriter { _, _, data in
        writes.withLock { $0 += 1 }
        #expect(data == Data(output.utf8))
        return .saved("/fixture/full-output.log")
    }
    let tool = createBashTool(cwd: "/tmp", options: options)
    let command = "i=0; while [ $i -le \(DEFAULT_MAX_LINES) ]; do echo line; i=$((i+1)); done"
    let result = try await tool.execute("c1", ["command": AnyCodable(command)], nil, nil)
    #expect(writes.withLock { $0 } == 1)
    #expect((result.details?.value as? [String: Any])?["fullOutputPath"] as? String == "/fixture/full-output.log")
}
#endif

@Test func c1OutputFilesBashToolDiscardsFailedStream() async throws {
    let operations = C1OutputBashOperations(chunks: [String(repeating: "x", count: DEFAULT_MAX_BYTES + 1)],
                                            failAfterOutput: true)
    let tool = createBashTool(cwd: "/tmp", options: BashToolOptions(operations: operations))
    let streamed = LockedState<String?>(nil)
    await #expect(throws: POSIXError.self) {
        _ = try await tool.execute("c1", ["command": AnyCodable("unused")], nil, { update in
            let path = (update.details?.value as? [String: Any])?["fullOutputPath"] as? String
            streamed.withLock { $0 = path }
        })
    }
    let path = try #require(streamed.withLock { $0 })
    defer { try? FileManager.default.removeItem(atPath: path) }
    #expect(!FileManager.default.fileExists(atPath: path))
}

// Swift's streaming spill and final line-truncation fallback map to OutputAccumulator.
@Test(arguments: [false, true]) func c1OutputFilesBashToolPaths(streamed: Bool) async throws {
    let chunks = streamed
        ? [String(repeating: "a", count: DEFAULT_MAX_BYTES + 1), "\ntail", "\nend"]
        : [String(repeating: "line\n", count: DEFAULT_MAX_LINES + 1)]
    let tool = createBashTool(cwd: FileManager.default.currentDirectoryPath,
                              options: BashToolOptions(operations: C1OutputBashOperations(chunks: chunks)))
    let result = try await tool.execute("c1", ["command": AnyCodable("unused")], nil, nil)
    let fields = try #require(result.details?.value as? [String: Any])
    let path = try #require(fields["fullOutputPath"] as? String)
    defer { try? FileManager.default.removeItem(atPath: path) }
    try c1ExpectPrivateOutput(path, prefix: "pi-bash", extension: ".log")
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data(chunks.joined().utf8))
}

// Without a reported path, structured output keeps its bounded text and writes no file.
@Test func c1OutputFilesBashStructuredFallbackDoesNotWriteUnreportedFile() throws {
    let directory = FileManager.default.temporaryDirectory
    let previous = Set(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))
    let prefix = UUID().uuidString
    let output = prefix + String(repeating: "x", count: 1_048_577)
    let result = try structuredBashOutput(output, tempFilePath: nil)
    let paths = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .filter { !previous.contains($0) && $0.lastPathComponent.hasPrefix("pi-bash-") }
    #expect(result.truncated)
    #expect(result.content.hasPrefix(prefix))
    #expect(result.content.hasSuffix("x"))
    #expect(result.content.contains("bytes omitted"))
    #expect(paths.isEmpty)
}

#if !canImport(UIKit)
// Swift's process executor uses the same helper as upstream's executor spill.
@Test func c1OutputFilesBashExecutorPath() async throws {
    let size = DEFAULT_MAX_BYTES + 1
    let result = try await executeBash("printf '%\(size)s' x")
    let path = try #require(result.fullOutputPath)
    defer { try? FileManager.default.removeItem(atPath: path) }
    #expect(result.truncated)
    try c1ExpectPrivateOutput(path, prefix: "pi-bash", extension: ".log")
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data((String(repeating: " ", count: size - 1) + "x").utf8))
}
#endif

// Upstream v1.0.3 MCP output covers text spills and binary resource extensions.
@Test(arguments: [".txt", ".bin", ".pdf"]) func c1OutputFilesMcpPath(fileExtension: String) async throws {
    let bytes = Data([0, 0xff, 1, 2])
    let url = try await saveMcpOutput(bytes, extension: fileExtension)
    defer { try? FileManager.default.removeItem(at: url) }
    try c1ExpectPrivateOutput(url.path, prefix: "pi-mcp", extension: fileExtension)
    #expect(try Data(contentsOf: url) == bytes)
}
