import Foundation
import Testing
import PiSwiftAI
import PiSwiftChord
import PiSwiftDurableTesting
@testable import PiSwiftDurable

private func replaySetup(order: [String], changed: Bool = false) throws -> HarnessChatSetup {
    let setup = HarnessChatSetup(clock: TestClock(now: 7))
    for name in order {
        let text = name == "a" && changed ? "new text" : name
        let tool = try ToolRegistration(
            name: name, description: name == "a" && changed ? "new tool" : name,
            parameters: ["type": "object", "properties": [:]],
            execute: { _, _, _ in .result(.init(output: [])) }
        )
        try setup.registry.install(Extension(name: name, tools: [tool], sections: [
            section(name, tag: false) { _, _ in text }
        ]))
    }
    return setup
}

private enum SavedPromptChange: Sendable, CaseIterable {
    case orderOnly, sectionAndTool, headCut
}

@Suite struct DU2SavedPromptTests {
    // v1.8.0 prompt.ts:66–122 and v1.9.0 generation.ts:251–279.
    // The first request on an empty session has the same stored baseline in both versions.
    @Test(arguments: SavedPromptChange.allCases)
    fileprivate func firstPreparationAfterReopen(_ change: SavedPromptChange) async throws {
        let directory = try sqliteTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("prompt.sqlite").path
        let initial = try replaySetup(order: ["a", "b"])
        initial.models.setResponses([.message(chatAssistant("first answer"))])
        let saved = try await openChat(storage: SqliteStorage.open(path: path), setup: initial)
        #expect(try await generationSubmit(saved, "first input").wait(context: .background).status == "done")
        let history = try await allEntries(saved.root)
        #expect(history.map(\.kind) == ["pi.user", "pi.system", "pi.assistant"])
        let oldEntry = try #require(history.first { systemEntry.matches($0) })
        let schema: JSONValue = ["type": "object", "properties": [:]]
        let a: JSONValue = ["name": "a", "description": "a", "parameters": schema]
        let b: JSONValue = ["name": "b", "description": "b", "parameters": schema]
        let oldMessage: JSONValue = ["role": "system", "content": "", "sections": ["a": "a", "b": "b"],
                                     "toolsAdded": [a, b], "timestamp": 7]
        #expect(try oldEntry.model?.first?.jsonText() == oldMessage.jsonText())
        if change == .headCut {
            _ = try await saved.root.commit({ tx in
                try await tx.appendEntry(saved.root.id, value: .init(kind: "summary", head: .entry(oldEntry.id)))
            }, context: .background)
        }
        try await saved.harness.close(context: .background)

        // v1.8.0 stored the idle live state as an empty version 3 base.
        let storage = try await SqliteStorage.open(path: path)
        let address = DocumentAddress(kind: "pi.live", scope: .conversation(conversationId: saved.root.id))
        let live = try #require(try await storage.findDocument(address, at: .current, context: .background))
        let idle = try #require(try await storage.document(live.id, at: .current, context: .background))
        #expect(idle.value.isEmpty)
        _ = try await storage.commitOne([.documentChange(id: live.id, content: .base(version: 3, value: idle.value))],
                                        context: .background)
        #expect(try await storage.document(live.id, at: .current, context: .background)?.version == 3)
        try await storage.close(context: .background)

        let next = try replaySetup(order: ["b", "a"], changed: change == .sectionAndTool)
        let reopened = try await openChat(storage: SqliteStorage.open(path: path), setup: next)
        let requests = SessionTestLog<[Message]>()
        let cutoffs = SessionTestLog<EntryID>()
        next.models.setResponses([.factory { request, _, _, _ in
            requests.append(request.messages)
            let run = try #require(try await generationLive(reopened)?.run)
            let task = try #require(try await reopened.harness.getTask(id: run.taskId, context: .background))
            guard case .running(let raw, _) = task.state else { throw TaskDefinitionError("Expected a running request") }
            let checkpoint = try raw.decode(GenerationCheckpoint.self)
            #expect(checkpoint.phase == .request)
            cutoffs.append(try #require(checkpoint.cutoff))
            return chatAssistant("second answer")
        }])
        #expect(try await generationSubmit(reopened, "second input").wait(context: .background).status == "done")
        let entries = try await allEntries(reopened.root)
        let systems = entries.filter { systemEntry.matches($0) }
        #expect(systems.first == oldEntry)
        #expect(requests.count == 1)
        let messages = try #require(requests.values.first)
        let sections = replaySections(messages)
        let tools = getCurrentTools(messages)
        #expect(messages.compactMap { textOf($0) }.last == "second input")
        let systemMessages = messages.compactMap(\.transcriptSystemMessage)
        switch change {
        case .orderOnly:
            #expect(systems == [oldEntry])
            let input = try #require(entries.last { $0.kind == "pi.user" })
            #expect(cutoffs.values == [input.id])
            #expect(systemMessages.count == 1)
            #expect(sections.keys == ["a", "b"])
            #expect(tools.map(\.name) == ["a", "b"])
        case .sectionAndTool:
            #expect(systems.count == 2)
            let patch = try #require(systems.last)
            let changed: JSONValue = ["name": "a", "description": "new tool", "parameters": schema]
            let expected: JSONValue = ["role": "system", "content": "", "sections": ["a": "new text"],
                                       "toolsRemoved": [["name": "a"]], "toolsAdded": [changed], "timestamp": 7]
            #expect(try patch.model?.first?.jsonText() == expected.jsonText())
            #expect(patch.edits == nil)
            #expect(cutoffs.values == [patch.id])
            #expect(systemMessages.count == 2)
            #expect(sections.keys == ["a", "b"])
            #expect(sections["a"] == "new text")
            #expect(tools.map(\.name) == ["b", "a"])
            #expect(tools.last?.description == "new tool")
        case .headCut:
            #expect(systems.count == 2)
            let baseline = try #require(systems.last)
            let expected: JSONValue = ["role": "system", "content": "", "sections": ["b": "b", "a": "a"],
                                       "toolsAdded": [b, a], "timestamp": 7]
            #expect(try baseline.model?.first?.jsonText() == expected.jsonText())
            #expect(baseline.edits == [.omit(target: oldEntry.id)])
            #expect(cutoffs.values == [baseline.id])
            #expect(systemMessages.count == 1)
            #expect(sections.keys == ["b", "a"])
            #expect(tools.map(\.name) == ["b", "a"])
        }
        try await reopened.harness.close(context: .background)
    }
}
