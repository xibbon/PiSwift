import Foundation
import Synchronization
import Testing
import PiSwiftAI
import PiSwiftChord
import PiSwiftDurable
import PiSwiftDurableTesting

@Suite struct ReadmeLocalExamplesTests {
    @Test func quickStart() async throws {
        // README: quick-start
        let context = ChordContext.background
        let models = FakeDurableModels(responses: [.message(fauxAssistantMessage(
            content: [.text(TextContent(text: "Paris."))], timestamp: 1))])
        let registry = createRegistry()
        try registry.install(Extension(name: "terse", sections: [
            section("preamble", tag: false) { _, _ in "You answer in one word." }
        ]))
        let harness = try await Harness.open(storage: MemoryStorage(),
            options: .init(models: models, registry: registry), context: context)
        let root = try await harness.root(options: .init(agent: .init(
            model: .set(.init(provider: "faux", modelId: "faux-1")))), context: context)
        let submission = try await root.submit(
            .input(content: .text("Capital of France?")), context: context)
        let settled = try await submission.wait(context: context)
        if let answer = settled.answer {
            let entry = try await root.commit({ tx in try await tx.entry(answer) }, context: context)
            let messages = try entry?.messages()
            print(messages ?? [])
        }
        try await harness.close(context: context)
        // README: end
        #expect(settled.status == "done")
        #expect(models.state().callCount == 1)
    }

    @Test func persistAndResume() async throws {
        let directory = try sqliteTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("readme.sqlite").path
        let context = ChordContext.background
        let models = FakeDurableModels(responses: [.message(fauxAssistantMessage(
            content: [.text(TextContent(text: "Hello."))], timestamp: 1))])
        let registry = createRegistry()
        // README: persist-and-resume
        let options = HarnessOptions(models: models, registry: registry)
        let first = try await Harness.open(storage: SqliteStorage.open(path: path),
            options: options, context: context)
        let root = try await first.root(options: .init(agent: .init(
            model: .set(.init(provider: "faux", modelId: "faux-1")))), context: context)
        let original = try await root.submit(.input(content: .text("Hello"),
            requestId: "greeting-1"), context: context)
        _ = try await original.wait(context: context)
        try await first.close(context: context)

        let reopened = try await Harness.open(storage: SqliteStorage.open(path: path),
            options: options, context: context)
        let sameRoot = try await reopened.root(context: context)
        try reopened.resume()
        let again = try await sameRoot.submit(.input(content: .text("Hello"),
            requestId: "greeting-1"), context: context)
        // again.id == original.id: no second input is admitted.
        let settled = try await again.wait(context: context)
        try await reopened.close(context: context)
        // README: end
        #expect(sameRoot.id == root.id)
        #expect(again.id == original.id)
        #expect(settled.status == "done")
        #expect(models.state().callCount == 1)
    }

    @Test func extensionsToolsAndWatching() async throws {
        let context = ChordContext.background
        let models = FakeDurableModels(responses: [
            .message(fauxAssistantMessage(content: [.toolCall(ToolCall(
                id: "echo-1", name: "echo", arguments: ["text": AnyCodable("hello")]))],
                stopReason: .toolUse, timestamp: 1)),
            .message(fauxAssistantMessage(content: [.text(TextContent(text: "Done."))], timestamp: 2))
        ])
        let registry = createRegistry()
        // README: extensions-and-tools
        let echo = try ToolRegistration(name: "echo", description: "Return text",
            parameters: ["type": "object", "properties": .object([
                "text": .object(["type": "string"])
            ]), "required": .array(["text"])], replay: .safe) { args, _, _ in
                ToolExecutionResult(output: [.text(TextContent(
                    text: args["text"]?.stringValue ?? ""))])
            }
        try registry.install(Extension(name: "echo", tools: [echo]))
        // README: end
        let harness = try await Harness.open(storage: MemoryStorage(),
            options: .init(models: models, registry: registry), context: context)
        let root = try await harness.root(options: .init(agent: .init(
            model: .set(.init(provider: "faux", modelId: "faux-1")))), context: context)
        // README: watching
        let observed = Mutex<[ConversationView]>([])
        let watch = try await root.watch(context: context)
        let initial = watch.value
        try watch.start { call, _ in
            guard case .value(let value, let ops, _) = call else { Issue.record("Unexpected watch failure"); return }
            // A UI can render value. A remote observer can apply the exact ops.
            observed.withLock { $0.append(value) }
            print(ops.count)
        }
        // README: end
        let submission = try await root.submit(.input(content: .text("Echo hello")), context: context)
        #expect(try await submission.wait(context: context).status == "done")
        await watch.waitUntilIdle()
        _ = await watch.stop()
        #expect(initial.entries.isEmpty)
        let latest = try #require(observed.withLock { $0.last })
        let result = try #require(latest.entries.first { $0.kind == "pi.tool-result" })
        if case .toolResult(let message) = try result.messages()?.first {
            if case .text(let text) = message.content.first {
                #expect(text.text == "hello")
            } else { Issue.record("Expected tool text") }
        } else { Issue.record("Expected an echo tool result") }
        try await harness.close(context: context)
    }
    @Test func codingTools() async throws {
        let directory = try readmeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let projectDirectory = directory.path
        try Data("hello world\n".utf8).write(to: directory.appendingPathComponent("notes.txt"))
        let models = readmeEditModels()
        // README: coding-tools
        let registry = createRegistry()
        try registry.install(try CodingTools)
        let harness = try await Harness.open(storage: MemoryStorage(),
            options: .init(models: models, registry: registry,
                env: { target, _ in LocalExecutionEnv(cwd: target.cwd ?? projectDirectory) }),
            context: .background)
        let root = try await harness.root(options: .init(agent: .init(
            model: .set(.init(provider: "faux", modelId: "faux-1")),
            cwd: .set(projectDirectory))), context: .background)
        let submission = try await root.submit(
            .input(content: .text("Edit notes.txt: replace world with durable.")),
            context: .background)
        let settled = try await submission.wait(context: .background)
        try await harness.close(context: .background)
        // README: end
        #expect(settled.status == "done")
        #expect(try String(contentsOf: directory.appendingPathComponent("notes.txt"), encoding: .utf8) == "hello durable\n")
    }

    @Test func fileToolsOnly() async throws {
        let directory = try readmeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("hello world\n".utf8).write(to: directory.appendingPathComponent("notes.txt"))
        let models = readmeEditModels()
        let registry = createRegistry()
        try registry.install(try CodingTools)
        let env = LocalExecutionEnv(cwd: directory.path)
        let harness = try await Harness.open(storage: MemoryStorage(),
            options: .init(models: models, registry: registry, env: { _, _ in env }), context: .background)
        let root = try await harness.root(options: .init(agent: .init(
            model: .set(.init(provider: "faux", modelId: "faux-1")))), context: .background)
        // README: file-tools-only
        try await root.configure(change: .init(tools: .set(.exact([
            createReadTool(), createWriteTool(), createEditTool()
        ]))), context: .background)
        // README: end
        #expect(try await root.agent(context: .background).tools.map(\.name) == ["read", "write", "edit"])
        let submission = try await root.submit(.input(content: .text("Edit notes.txt")), context: .background)
        #expect(try await submission.wait(context: .background).status == "done")
        #expect(try String(contentsOf: directory.appendingPathComponent("notes.txt"), encoding: .utf8) == "hello durable\n")
        try await harness.close(context: .background)
        await env.cleanup(context: .background)
    }

    #if os(macOS)
    @Test func timingWrapper() async throws {
        let directory = try readmeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let env = LocalExecutionEnv(cwd: directory.path)
        try await env.writeFile(".venv/bin/activate", content: .text("export README_VENV=active\n"), context: .background).get()
        let models = FakeDurableModels(responses: [
            .message(fauxAssistantMessage(content: [.toolCall(ToolCall(id: "bash-1", name: "bash",
                arguments: ["command": AnyCodable("printf '%s' \"$README_VENV\"")]))], stopReason: .toolUse, timestamp: 1)),
            .message(fauxAssistantMessage(content: [.text(.init(text: "Done."))], timestamp: 2))
        ])
        let registry = createRegistry()
        try registry.install(try CodingTools)
        // README: timing-wrapper
        let venv = Extension(name: "venv", tools: [try createBashTool(options: .init(
            commandPrefix: "source .venv/bin/activate"))])
        let durations = Mutex<[Duration]>([])
        let timing = Extension(name: "timing", wraps: [wrapTool(try createBashTool()) { bash in
            var wrapped = bash
            wrapped.execute = { args, api, context in
                let start = ContinuousClock.now
                defer { durations.withLock { $0.append(start.duration(to: .now)) } }
                return try await bash.execute(args, api, context)
            }
            return wrapped
        }])
        try registry.install(venv)
        try registry.install(timing)
        // README: end
        let harness = try await Harness.open(storage: MemoryStorage(),
            options: .init(models: models, registry: registry, env: { _, _ in env }), context: .background)
        let root = try await harness.root(options: .init(agent: .init(
            model: .set(.init(provider: "faux", modelId: "faux-1")))), context: .background)
        let submission = try await root.submit(.input(content: .text("Check the environment")), context: .background)
        #expect(try await submission.wait(context: .background).status == "done")
        #expect(durations.withLock { $0.count } == 1)
        let entries = try await allEntries(root)
        let result = try #require(entries.first { $0.kind == "pi.tool-result" })
        if case .toolResult(let message) = try result.messages()?.first {
            if case .text(let text) = message.content.first { #expect(text.text == "active") }
            else { Issue.record("Expected command text") }
        } else { Issue.record("Expected a tool result") }
        try await harness.close(context: .background)
        await env.cleanup(context: .background)
    }

    @Test func environmentArgv() async throws {
        let directory = try readmeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let projectDirectory = directory.path
        // README: environment-argv
        let env = LocalExecutionEnv(cwd: projectDirectory)
        let output = Mutex("")
        let result = await env.exec(.argv(["/usr/bin/printf", "%s", "literal $text"]),
            options: .init(timeout: .seconds(3), onOutput: { text, _, info in
                if info.stream == .stdout { output.withLock { $0 += text } }
            }), context: .background)
        await env.cleanup(context: .background)
        // README: end
        #expect(try result.get().exitCode == 0)
        #expect(output.withLock { $0 } == "literal $text")
    }
    #endif

    @Test func jsonlStorage() async throws {
        let directory = try readmeLocalDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessionDirectory = directory.appendingPathComponent("session").path
        let context = ChordContext.background
        // README: jsonl-storage
        let storage = try await JsonlStorage.open(directory: sessionDirectory,
            options: .init(fsync: true), context: context)
        let rootID = rootConversationID
        let result = try await storage.commit([[.conversation(value: ConversationRecord(id: rootID))]],
            receive: { _, _ in }, context: context)
        if case .refused(_, let error) = result { throw error }
        try await storage.close(context: context)
        let reopened = try await JsonlStorage.open(directory: sessionDirectory, context: context)
        let saved = try await reopened.conversation(rootID, context: context)
        try await reopened.close(context: context)
        // README: end
        #expect(saved?.id == rootID)
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("session/main.jsonl").path))
    }

    @Test func environmentConformance() async throws {
        // README: environment-conformance
        let cases = envConformanceCases(capabilities: .init(exec: false, symlinks: false, watch: false)) { use in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let env = LocalExecutionEnv(cwd: directory.path)
            do {
                try await use(env)
                await env.cleanup(context: .background)
            } catch {
                await env.cleanup(context: .background)
                throw error
            }
        }
        for testCase in cases { try await testCase.run() }
        // README: end
        #expect(cases.count == 9)
    }
}

private func readmeLocalDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pi-readme-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func readmeEditModels() -> FakeDurableModels {
    FakeDurableModels(responses: [
        .message(fauxAssistantMessage(content: [.toolCall(ToolCall(id: "edit-1", name: "edit", arguments: [
            "path": AnyCodable("notes.txt"),
            "edits": AnyCodable([["oldText": "world", "newText": "durable"]])
        ]))], stopReason: .toolUse, timestamp: 1)),
        .message(fauxAssistantMessage(content: [.text(.init(text: "Done."))], timestamp: 2))
    ])
}
