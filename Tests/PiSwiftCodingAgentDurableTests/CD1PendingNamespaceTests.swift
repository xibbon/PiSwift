import Foundation
import PiSwiftAI
import PiSwiftChord
import class PiSwiftCodingAgent.SettingsManager
@testable import PiSwiftCodingAgentDurable
import PiSwiftDurable
import PiSwiftDurableJSC
import PiSwiftDurableTesting
import Synchronization
import Testing

private let connecting = "- docs (connecting: its tools are not listed yet; a call to one by name waits for it): Docs"

private func toolRequest(_ name: String, _ arguments: [String: AnyCodable]) -> AssistantMessage {
    var message = chatAssistant("", reason: .toolUse)
    message.content = [.toolCall(.init(id: "request", name: name, arguments: arguments))]
    return message
}

private func messages(_ view: DurableHostView) throws -> [Message] {
    try view.rows.flatMap { row -> [Message] in
        guard case .entry(let entry) = row.item else { return [] }
        return try entry.messages() ?? []
    }
}

private func expectScriptOutput(_ expected: String, in transcript: [Message]) throws {
    let results = transcript.compactMap { message -> ToolResultMessage? in
        if case .toolResult(let result) = message, result.toolName == "codemode" { return result }
        return nil
    }
    #expect(results.count == 1)
    let result = try #require(results.first)
    // Codemode puts the header and the script output in separate text blocks.
    let text = result.content.compactMap { block -> String? in
        if case .text(let value) = block { return value.text }
        return nil
    }.joined()
    try #require(!result.isError, "\(text)")
    let marker = try #require(text.range(of: "\nOutput:\n"))
    let output = String(text[marker.upperBound...])
    #expect(output == expected)
}

@Suite(.timeLimit(.minutes(1)))
final class CD1PendingNamespaceTests: Sendable {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent("cd1-\(UUID())")
    private let models = FakeDurableModels()
    private let clock = TestClock(now: 1_000)
    private let hooks = Mutex<[String]>([])
    private let diagnostics = Mutex<[ToolDiagnostic]>([])

    deinit { try? FileManager.default.removeItem(at: base) }

    // Use the same coding registry as openDurable. Each open owns a new registry and JSC sandbox.
    private func withHost<T>(continuing id: String? = nil,
                             _ body: (OpenDurableResult, Registry) async throws -> T) async throws -> T {
        let cwd = base.appendingPathComponent("project")
        let agent = base.appendingPathComponent("agent")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: agent, withIntermediateDirectories: true)
        let sandbox = JSCCodemodeSandbox()
        var opened: OpenDurableResult?
        do {
            let registry = try createCodingRegistry(settingsManager: SettingsManager.create(cwd.path, agent.path),
                cwd: cwd.path, agentDirectory: agent.path, sandbox: sandbox)
            try registry.install(Extension(name: "library", namespaces: [
                .init(name: "docs", description: "Docs", pending: true)
            ]))
            try registry.install(Extension(name: "observer", hooks: [hook(ToolHooks(
                beforeTool: { [self] call, _, _ in
                    if call.parent != nil { hooks.withLock { $0.append("before " + call.name) } }
                    return nil
                }, afterTool: { [self] call, result, _, _ in
                    if call.parent != nil {
                        hooks.withLock { $0.append("after " + call.name) }
                        diagnostics.withLock { $0 += result.diagnostics ?? [] }
                    }
                    return nil
                }))]))
            let host = try await openDurable(.init(cwd: cwd.path, continueSession: id != nil,
                transcriptMode: .paged, sessionID: id), dependencies: .init(
                    agentDirectory: agent.path, makeModels: { [models] _ in
                        .init(models: models, available: models.models,
                              initial: { _ in .init(model: .init(provider: "faux", modelId: "faux-1")) })
                    }, clock: clock, registry: registry))
            opened = host
            let value = try await body(host, registry)
            await host.close()
            await sandbox.close()
            #expect(host.failure == nil)
            return value
        } catch {
            await opened?.close()
            await sandbox.close()
            throw error
        }
    }

    private func waitForPark(_ host: OpenDurableResult) async throws -> NestedToolSlot {
        try await eventually(timeout: .seconds(15)) {
            let view = host.hostView.hostCurrent()
            guard let slot = view.live.nestedTools?.first, slot.status == .sleeping else { return false }
            return view.sleepingTasks.contains { $0.id == slot.taskId && $0.phase == "call" }
        }
        let view = host.hostView.hostCurrent()
        let slot = try #require(view.live.nestedTools?.first)
        #expect(slot.name == "docs__Search")
        #expect(slot.parentTaskId == view.live.tools?.first?.taskId)
        #expect(view.sleepingTasks.first { $0.id == slot.taskId }?.until == 61_000)
        #expect(hooks.withLock { $0.isEmpty })
        #expect(models.state().callCount == 1)
        return slot
    }

    private func start(_ host: OpenDurableResult) async throws -> NestedToolSlot {
        let code = #"return await tools.docs.Search({text: "swift"}).catch(error => error.message);"#
        models.setResponses([.message(toolRequest("codemode", ["code": AnyCodable(code)])),
                             .message(chatAssistant("done"))])
        await host.hostController.submit("Search the docs", whenBusy: .followUp)
        let slot = try await waitForPark(host)
        let transcript = try messages(host.hostView.hostCurrent())
        let section = try #require(replaySections(transcript)["codemode"]?.stringValue)
        #expect(section.contains(connecting))
        return slot
    }

    private func waitForAnswer(_ host: OpenDurableResult) async throws -> [Message] {
        try await eventually(timeout: .seconds(15)) {
            let view = host.hostView.hostCurrent()
            return try view.live.run == nil && textOf(messages(view).last) == "done"
        }
        let view = host.hostView.hostCurrent()
        #expect(view.ending == nil)
        return try messages(view)
    }

    private func publish(_ registry: Registry, name: String, release: HarnessChatSignal? = nil) throws {
        let docs = ToolNamespace(name: "docs", description: "Docs", pending: false)
        let tool = try ToolRegistration(name: name, description: "Find a document",
            parameters: ["type": "object", "properties": ["text": ["type": "string"]]],
            namespace: docs) { args, api, context in
                try await api.details(["searching": true], context)
                await release?.wait()
                return .result(.init(output: [.text(.init(text: "found " + (args["text"]?.stringValue ?? "")))]))
            }
        try registry.install(Extension(name: "library", namespaces: [docs], tools: [tool]))
    }

    @Test func lateToolUsesRegisteredNameForHooksAndHostProgress() async throws {
        try await withHost { host, registry in
            let parked = try await start(host)
            let release = HarnessChatSignal()
            defer { release.signal() }
            try publish(registry, name: "docs__search", release: release)
            try await eventually {
                host.hostView.hostCurrent().live.nestedTools?.first?.details == ["searching": true]
            }
            let running = try #require(host.hostView.hostCurrent().live.nestedTools?.first)
            #expect(running.taskId == parked.taskId)
            #expect(running.status == .running)
            #expect(running.name == "docs__search")
            release.signal()
            try await expectScriptOutput("found swift", in: waitForAnswer(host))
            #expect(hooks.withLock { $0 } == ["before docs__search", "after docs__search"])
        }
    }

    @Test func clearedNamespaceListsAvailableTools() async throws {
        try await withHost { host, registry in
            _ = try await start(host)
            try publish(registry, name: "docs__list")
            let expected = "Tool docs__Search is not available: docs has no such tool. Its tools: docs__list"
            try await expectScriptOutput(expected, in: waitForAnswer(host))
            #expect(diagnostics.withLock { $0 } == [.init(severity: .error, message: expected, code: "tool_unavailable")])
        }
    }

    @Test func pendingCallExpiresAtOneMinute() async throws {
        try await withHost { host, _ in
            _ = try await start(host)
            clock.advance(by: 60_000)
            let expected = "Tool docs__Search is not available: docs is still connecting after a minute"
            try await expectScriptOutput(expected, in: waitForAnswer(host))
            #expect(diagnostics.withLock { $0 } == [.init(severity: .error, message: expected, code: "tool_unavailable")])
        }
    }

    @Test func restartResumesSameParkedCall() async throws {
        let (id, parked) = try await withHost { host, _ in
            let slot = try await start(host)
            return (host.hostView.hostCurrent().session.id, slot)
        }
        clock.advance(by: 20_000)
        try await withHost(continuing: id) { host, registry in
            #expect(host.hostView.hostCurrent().session.id == id)
            let restored = try await waitForPark(host)
            #expect(restored == parked)
            try publish(registry, name: "docs__search")
            try await expectScriptOutput("found swift", in: waitForAnswer(host))
            #expect(models.state().callCount == 2)
            #expect(hooks.withLock { $0 } == ["before docs__search", "after docs__search"])
        }
    }

    @Test func childSeesOnlyNamespacesOfSelectedExtensions() async throws {
        try await withHost { host, registry in
            // The built-in child removes the subagent extension. Leave its tool unchanged.
            var delegate = try #require(registry.snapshot().extension(name: "subagent"))
            delegate.namespaces.append(.init(name: "privateDocs", description: "Parent only", pending: true))
            try registry.install(delegate)
            try "CD1 project rule".write(to: base.appendingPathComponent("project/AGENTS.md"),
                                         atomically: true, encoding: .utf8)
            let code = """
                let hidden = false;
                try { void tools.privateDocs.Search; }
                catch (error) { hidden = error.message.startsWith("tools.privateDocs does not exist."); }
                return [hidden, typeof tools.docs.Search];
                """
            models.setResponses([
                .message(toolRequest("subagent", ["task": AnyCodable("Check the tool list")])),
                .message(toolRequest("codemode", ["code": AnyCodable(code)])),
                .message(chatAssistant("child answer")), .message(chatAssistant("done"))
            ])
            await host.hostController.submit("Delegate this", whenBusy: .followUp)
            let parent = try await waitForAnswer(host)
            #expect(parent.contains { message in
                guard case .toolResult(let result) = message, result.toolName == "subagent" else { return false }
                return !result.isError && textOf(message) == "child answer"
            })
            let section = try #require(replaySections(parent)["codemode"]?.stringValue)
            #expect(section.contains(connecting))
            #expect(section.contains("- privateDocs (connecting:"))
            #expect(getCurrentTools(parent).contains { $0.name == "subagent" })
            try await eventually { host.hostView.hostCurrent().conversations.count == 2 }
            let child = try #require(host.hostView.hostCurrent().conversations.first { $0.id != rootConversationID })
            await host.hostController.switchConversation(child.id)
            let transcript = try messages(host.hostView.hostCurrent())
            let sections = replaySections(transcript)
            let childSection = try #require(sections["codemode"]?.stringValue)
            #expect(childSection.contains(connecting))
            #expect(!childSection.contains("privateDocs"))
            #expect(!getCurrentTools(transcript).contains { $0.name == "subagent" })
            #expect(sections["model"]?.stringValue?.contains("faux-1 (provider: faux)") == true)
            #expect(sections["project_context"]?.stringValue?.contains("CD1 project rule") == true)
            try expectScriptOutput(#"[true,"function"]"#, in: transcript)
        }
    }
}
