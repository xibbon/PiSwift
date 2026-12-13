#if os(macOS)
import Foundation
import PiSwiftChord
import PiSwiftDurable
import PiSwiftDurableTesting
import Testing

@Suite("PiSwiftDurableTests.CodemodeWarningFiles", .timeLimit(.minutes(2)))
struct CodemodeWarningFileTests {
    private struct Fixture: Decodable {
        let stage: String
        let prefix: String?
        let src: String
        let dest: String
        let expected: JSONValue

        func open(_ path: String) async throws -> any DurableStorage {
            if let prefix {
                return try await SqliteStorage.open(path: path, prefix: prefix.isEmpty ? nil : prefix)
            }
            return try await JsonlStorage.open(directory: path, fileSystem: LocalExecutionEnv(cwd: path))
        }
    }

    private let code = "return [await tools.first({}), await tools.second({})]"

    private func tagged(_ mode: String, directory: URL) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let log = directory.appendingPathComponent(mode + ".log")
        try Data().write(to: log)
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.currentDirectoryURL = root
        process.arguments = ["node", "--experimental-strip-types", "Scripts/durable-fixtures/generate-schema3-v180.mjs",
                             mode, directory.path]
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
        process.waitUntilExit()
        let output = try String(contentsOf: log, encoding: .utf8)
        try #require(process.terminationStatus == 0, "\(output)")
    }

    private struct Runtime {
        let setup = HarnessChatSetup()
        let results = SessionTestLog<ToolExecutionResult>()
        let calls = SessionTestLog<String>()
        let sandbox: DeterministicCodemodeSandbox

        init(truncate: Bool) throws {
            sandbox = DeterministicCodemodeSandbox(fingerprint: "schema3-fixture") { state in
                switch state.seq {
                case 0: return .init(calls: [.init(name: "first", args: [:])])
                case 1: return .init(calls: [.init(name: "second", args: [:])])
                default:
                    let values = state.deliveries.compactMap { e10Value($0.outcome) }
                    #expect(values == ["first\n", "second\n"])
                    return .init(result: .init(value: .array(values)))
                }
            }
            var tool = try createCodemodeTool(options: .init(sandbox: sandbox))
            let execute = tool.executeOutcome
            tool.executeOutcome = { [results] args, api, context in
                let outcome = try await execute(args, api, context)
                if case .result(let result) = outcome { results.append(result) }
                return outcome
            }
            let nested = try ["first", "second"].map { name in
                try ToolRegistration(name: name, description: name, parameters: ["type": "object"], replay: .safe,
                    outputLimits: .init(maxLines: 1)) { [calls] _, _, _ in
                        calls.append(name)
                        let text = name + (truncate ? "\ntail" : "\n")
                        return .result(.init(output: [.text(.init(text: text))],
                            diagnostics: [.init(severity: .info, message: "Full output: /" + name, code: "full_output")]))
                    }
            }
            try setup.registry.install(Extension(name: "schema3-fixture", tools: [tool] + nested))
        }

        func open(_ storage: any DurableStorage) async throws -> Harness {
            try await Harness.open(storage: storage, options: .init(models: setup.models, registry: setup.registry,
                now: { 1_000 }, onReport: { [setup] in setup.reports.append($0) }), context: .background)
        }
    }

    // Record the Swift Harness commits through the actual outer return.
    private func swiftWrites(truncate: Bool) async throws -> [[StorageWrite]] {
        let runtime = try Runtime(truncate: truncate)
        let storage = ControlledStorage()
        let harness = try await runtime.open(storage)
        do {
            runtime.setup.models.setResponses([.message(e10Call(code)), .message(chatAssistant("done"))])
            let root = try await harness.root(options: .init(agent: .init(model: .set(.init(provider: "faux",
                modelId: "faux-1")))), context: .background)
            try await e10Submit(.init(harness: harness, root: root))
            #expect(runtime.calls.values == ["first", "second"])
            #expect(runtime.results.count == 1)
            let batches = await storage.commitBatches.flatMap { $0 }
            try await harness.close(context: .background)
            return batches
        } catch {
            try? await harness.close(context: .background)
            throw error
        }
    }

    // Stop at the same durable boundary as the tag, before task documents retire.
    private func export(_ item: Fixture, writes: [[StorageWrite]]) async throws {
        let storage = try await item.open(item.dest)
        let kind = item.stage == "interrupted" ? CodemodeJournalDoc.definition.kind : CodemodeRunDoc.definition.kind
        var document: DocumentID?
        var found = false
        do {
            for batch in writes {
                _ = try await storage.commitOne(batch, context: .background)
                for case .documentCreate(let record, _, _) in batch where record.kind == kind { document = record.id }
                guard let document, let saved = try await storage.document(document, at: .current, context: .background)
                else { continue }
                if item.stage == "interrupted" { found = saved.value["entries"]?.arrayValue?.count == 2 }
                else if let result = saved.value["result"] {
                    #expect(result["diagnostics"] == item.expected["diagnostics"])
                    #expect(result["output"] == item.expected["output"])
                    found = true
                }
                if found { break }
            }
            try #require(found, "Missing \(item.stage) in Swift commits")
        } catch {
            try? await storage.close(context: .background)
            throw error
        }
        try await storage.close(context: .background)
    }

    private func resume(_ item: Fixture) async throws {
        let runtime = try Runtime(truncate: true)
        runtime.setup.models.setResponses([.message(chatAssistant("done"))])
        let harness = try await runtime.open(item.open(item.src))
        do {
            try harness.resume()
            try await eventually { runtime.results.count == 1 }
            let result = try #require(runtime.results.values.first)
            let warnings = try JSONValue(encoding: result.diagnostics ?? [])
            #expect(warnings == (item.expected["diagnostics"] ?? []))
            #expect(result.isError == false)
            let output = result.output?.compactMap { block in
                if case .text(let text) = block { return text.text }
                return nil
            }
            #expect(output == item.expected["output"]?.arrayValue?.compactMap { $0["text"]?.stringValue })
            #expect(await runtime.sandbox.starts.count == (item.stage == "interrupted" ? 1 : 0))
            #expect(runtime.calls.values.isEmpty)
        } catch {
            try? await harness.close(context: .background)
            throw error
        }
        try await harness.close(context: .background)
    }

    @Test func runtimesReopenEachOthersFiles() async throws {
        let directory = try sqliteTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try tagged("--prepare-codemode-v1100", directory: directory)
        let data = try Data(contentsOf: directory.appendingPathComponent("codemode-runs.json"))
        let plan = try JSONDecoder().decode([Fixture].self, from: data)
        let modern = try await swiftWrites(truncate: true)
        let clean = try await swiftWrites(truncate: false)
        #expect(plan.count == 9)
        for item in plan {
            try await resume(item)
            try await export(item, writes: item.stage == "legacy" ? clean : modern)
        }
        // Use the same module and tool versions on both sides of the restart.
        try tagged("--verify-codemode-v1100", directory: directory)
    }
}
#endif
