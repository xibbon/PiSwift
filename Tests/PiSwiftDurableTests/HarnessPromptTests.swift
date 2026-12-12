import Testing
import Synchronization
import PiSwiftAI
import PiSwiftChord
@testable import PiSwiftDurable
import PiSwiftDurableTesting

private struct PromptTranscript {
    var entries: [EntryRecord] = []
    var next: Int64 = 1
    mutating func append(_ draft: EntryDraft) throws -> EntryID {
        let id = try EntryID(next); next += 1
        let head: EntryID?
        switch draft.head { case .self?: head = id; case .entry(let target)?: head = target; case nil: head = nil }
        entries.append(EntryRecord(id: id, conversationId: rootConversationID, kind: draft.kind,
                                   model: draft.model, data: draft.data, head: head, edits: draft.edits))
        return id
    }
    // v1.9.0 harness-prompt.test.ts:39–70,258–283. Check values and replay order separately.
    mutating func apply(_ desired: JSONObject, tools: [DurableToolDeclaration] = []) throws -> [EntryDraft] {
        let before = try deriveContext(entries: entries)
        let draft = try planSystemEntry(view: before, desired: desired, tools: tools, timestamp: 7)
        if let draft { _ = try append(draft) }
        let after = try deriveContext(entries: entries)
        let sections = replaySections(after.messages)
        #expect(sections == desired)

        let offered = getCurrentTools(after.messages)
        #expect(offered.count == tools.count)
        for tool in tools {
            let actual = try #require(offered.first { $0.name == tool.declaration.name })
            #expect(declarationsEqual(actual, tool.declaration))
        }

        if let head = before.head, !before.entries.contains(where: { systemEntry.matches($0) && $0.id > head.id }) {
            #expect(sections.keys == desired.keys)
            #expect(offered.map(\.name) == tools.map { $0.declaration.name })
            let retained = before.entries.filter { systemEntry.matches($0) }.map { ContextEdit.omit(target: $0.id) }
            #expect(draft?.edits == (retained.isEmpty ? nil : retained))
        } else {
            let kept = replaySections(before.messages).keys.filter { desired.contains($0) }
            #expect(Array(sections.keys.prefix(kept.count)) == kept)
            let added = (before.rawContributions ?? []).flatMap { $0["toolsAdded"]?.arrayValue ?? [] }
            let unchanged = try getCurrentTools(before.messages).compactMap { old -> String? in
                guard let next = tools.first(where: { $0.declaration.name == old.name }) else { return nil }
                let raw = try #require(added.last { $0["name"]?.stringValue == old.name }?.objectValue)
                return try durableDeclarationsEqual(DurableToolDeclaration(json: raw), next) ? old.name : nil
            }
            #expect(offered.prefix(unchanged.count).map(\.name) == unchanged)
            #expect(draft?.edits == nil)
        }
        guard let draft else { return [] }
        #expect(draft.model?.count == 1)
        #expect(draft.model?.first?["role"] == "system")
        #expect(draft.model?.first?["content"] == "")
        #expect(draft.model?.first?["timestamp"] == 7)
        return [draft]
    }
    func shownSections() throws -> [String] {
        try replaySections(deriveContext(entries: entries).messages).keys
    }
    func offeredTools() throws -> [String] {
        try getCurrentTools(deriveContext(entries: entries).messages).map(\.name)
    }
    mutating func marker(_ head: EntryDraftHead) throws -> EntryID {
        try append(EntryDraft(kind: "summary", model: try EntryRecord.encodeMessages([promptUser("summary")]), head: head))
    }
}
private func promptUser(_ text: String) -> Message { .user(UserMessage(content: .text(text), timestamp: 1)) }
private func patch(_ draft: EntryDraft) -> JSONValue? { draft.model?.first?["sections"] }
private func promptTool(_ name: String, _ description: String? = nil) throws -> DurableToolDeclaration {
    try DurableToolDeclaration(name: name, description: description ?? name, parameters: ["type": .string("object"), "properties": .object([:])])
}
private func promptMessage(
    _ sections: JSONObject? = nil, removed: [String] = [], added: [JSONObject] = [], timestamp: Int64 = 7
) -> JSONValue {
    var message: JSONObject = ["role": "system", "content": ""]
    if let sections { message["sections"] = .object(sections) }
    if !removed.isEmpty { message["toolsRemoved"] = .array(removed.map { ["name": .string($0)] }) }
    if !added.isEmpty { message["toolsAdded"] = .array(added.map { .object($0) }) }
    message["timestamp"] = .number(Double(timestamp))
    return .object(message)
}
private enum PromptTestError: Error { case render, cancelled }

@Suite struct HarnessPromptTests {
    @Test("renders sections in order with tags, omissions, wrappers, and failures")
    func rendering() async throws {
        let registry = createRegistry()
        try registry.install(Extension(name: "base", sections: [
            section("preamble", tag: false) { _, _ in "You are helpful." },
            section("cwd") { _, _ in "/repo" }, section("skipped") { _, _ in nil },
            section("failing") { _, _ in throw PromptTestError.render },
            section("new-failing") { _, _ in throw PromptTestError.render }
        ]))
        try registry.install(Extension(name: "git", wraps: [wrapSection("cwd") { inner in
            var result = inner
            result.render = { input, context in "\(try await inner.render(input, context) ?? "") (git)" }
            return result
        }]))
        let reports = Mutex(0)
        let agent = resolveAgent(state: nil, snapshot: registry.snapshot(), settings: resolveSettings(nil))
        let shown: JSONObject = ["failing": .string("<failing>\nold\n</failing>"), "cwd": .string("stale")]
        let desired = try await renderSections(agent.sections, input: PromptInput(conversationId: rootConversationID, agent: agent), shown: shown,
                                             report: { _ in reports.withLock { $0 += 1 } }, context: .background)
        #expect(desired == ["preamble": .string("You are helpful."), "cwd": .string("<cwd>\n/repo (git)\n</cwd>"), "failing": .string("<failing>\nold\n</failing>")])
        #expect(reports.withLock { $0 } == 2)
    }

    @Test("replays untagged path and Unicode keys and patches only the changed section")
    func untaggedKeyReplay() async throws {
        let path = "docs/README.md", composed = "\u{E9}", decomposed = "e\u{301}"
        let setup = HarnessChatSetup()
        try setup.registry.install(Extension(name: "files", sections: [
            section(path, tag: false) { _, _ in "Read me" },
            section(composed, tag: false) { _, _ in "Replaced" },
            section(decomposed, tag: false) { input, _ in
                input.shown[path] == nil ? "Before" : "After"
            }
        ]))
        try setup.registry.install(Extension(name: "override", sections: [
            section(composed, tag: false) { input, _ in
                // The second render fails: the harness must reuse "Keep" for this exact key.
                if input.shown[path] != nil { throw PromptTestError.render }
                return "Keep"
            }
        ]))
        let prompts = Mutex<[String]>([])
        let reply = FakeDurableResponseStep.factory { request, _, _, _ in
            prompts.withLock { $0.append(getCurrentSystemPrompt(request.messages)) }
            return chatAssistant("OK")
        }
        setup.models.setResponses([reply, reply])
        let opened = try await openChat(setup: setup)
        #expect(try await generationSubmit(opened).wait(context: .background).status == "done")
        #expect(try await generationSubmit(opened, "again").wait(context: .background).status == "done")
        let entries = try await allEntries(opened.root)
        let systems = entries.filter(systemEntry.matches)
        let baseline = try #require(systems.first?.model?.first?["sections"]?.objectValue)
        #expect(baseline.keys.map { Array($0.utf16) } == [path, composed, decomposed].map { Array($0.utf16) })
        #expect(baseline == [path: "Read me", composed: "Keep", decomposed: "Before"])
        #expect(systems.count == 2)
        #expect(systems.last?.model?.first?["sections"] == .object([decomposed: "After"]))
        let messages = try systems.flatMap { entry in
            let encoded = try JSONValue.array(entry.model ?? []).jsonText()
            let stored = try JSONValue(jsonText: encoded).arrayValue
            return try EntryRecord(id: entry.id, conversationId: entry.conversationId, kind: entry.kind, model: stored).messages() ?? []
        }
        #expect(replaySections(messages) == [path: "Read me", composed: "Keep", decomposed: "After"])
        #expect(prompts.withLock { $0 } == ["Read me\n\nKeep\n\nBefore", "Read me\n\nKeep\n\nAfter"])
        try await opened.harness.close(context: .background)
    }

    @Test("propagates section errors after cancellation")
    func cancellation() async throws {
        let cancelled = ChordContext.background.withCancel(); cancelled.cancel()
        let input = PromptInput(conversationId: rootConversationID, agent: Agent())
        await #expect(throws: PromptTestError.cancelled) {
            try await renderSections([section("a") { _, _ in throw PromptTestError.cancelled }], input: input, shown: [:], context: cancelled.context)
        }
    }

    @Test("replays sections in place, deletes on null, and appends re-additions")
    func replay() {
        func system(_ sections: [(String, String?)]) -> Message { .system(SystemMessage(content: .text(""), sections: .init(sections), timestamp: 1)) }
        #expect(replaySections([system([("a", "1"), ("b", "2"), ("c", "3")]), promptUser("x"), system([("b", "20"), ("a", nil)]), system([("a", "10")])]) == ["b": .string("20"), "c": .string("3"), "a": .string("10")])
    }

    @Test("emits minimal value patches, removals, and additions")
    func minimal() throws {
        var transcript = PromptTranscript()
        #expect(try transcript.apply(["a": "1", "b": "2", "c": "3"]).map(patch) == [.object(["a": "1", "b": "2", "c": "3"])])
        #expect(try transcript.apply(["a": "1", "b": "20", "c": "3", "d": "4"]).map(patch) == [.object(["b": "20", "d": "4"])])
        #expect(try transcript.apply(["a": "1", "c": "3", "d": "4"]).map(patch) == [.object(["b": .null])])
        #expect(try transcript.apply(["a": "1", "c": "3", "d": "4"]).isEmpty)
        #expect(try transcript.apply([:]).map(patch) == [.object(["a": .null, "c": .null, "d": .null])])
    }

    // v1.9.0 harness-prompt.test.ts:183–201.
    @Test("sends nothing for order-only changes and patches new and returning sections as one key each, keeping the shown order")
    func reorder() throws {
        var transcript = PromptTranscript()
        _ = try transcript.apply(["a": "1", "b": "2"])
        #expect(try transcript.apply(["b": "2", "a": "1"]).isEmpty)
        #expect(try transcript.shownSections() == ["a", "b"])
        #expect(try transcript.apply(["a": "1", "x": "9", "b": "2"]).map(patch) == [.object(["x": "9"])])
        #expect(try transcript.shownSections() == ["a", "b", "x"])

        var readded = PromptTranscript()
        let desired: JSONObject = ["a": "1", "b": "2", "c": "3"]
        _ = try readded.apply(desired)
        #expect(try readded.apply(["a": "1", "c": "3"]).map(patch) == [.object(["b": .null])])
        #expect(try readded.apply(desired).map(patch) == [.object(["b": "2"])])
        #expect(try readded.shownSections() == ["a", "c", "b"])
        _ = try readded.marker(.self)
        #expect(try readded.apply(desired).map(patch) == [.object(desired)])
        #expect(try readded.shownSections() == ["a", "b", "c"])
    }

    @Test("rebaselines after a head marker, omitting retained deltas on both sides of it")
    func rebaseline() throws {
        var transcript = PromptTranscript()
        _ = try transcript.apply(["a": "1", "b": "2"])
        _ = try transcript.append(EntryDraft(kind: "pi.user", model: EntryRecord.encodeMessages([promptUser("hi")])))
        _ = try transcript.apply(["a": "1", "b": "20"])
        let delta = transcript.entries.last!.id
        _ = try transcript.marker(.entry(delta))
        let first = try transcript.apply(["a": "1", "b": "20"])
        #expect(first.first?.edits == [.omit(target: delta)])
        let baseline = transcript.entries.last!.id
        #expect(try transcript.apply(["a": "1", "b": "21"]).map(patch) == [.object(["b": "21"])])
        let after = transcript.entries.last!.id
        _ = try transcript.marker(.entry(delta))
        #expect(try transcript.apply(["a": "1", "b": "21"]).first?.edits == [.omit(target: delta), .omit(target: baseline), .omit(target: after)])
    }

    @Test("writes a complete post-head baseline even when replay already matches")
    func baselineMatches() throws {
        var transcript = PromptTranscript()
        _ = try transcript.apply(["a": "1"])
        let baseline = transcript.entries.last!.id
        _ = try transcript.marker(.entry(baseline))
        let first = try transcript.apply(["a": "1"])
        #expect(first.first?.edits == [.omit(target: baseline)])
        #expect(first.map(patch) == [.object(["a": "1"])])
        _ = try transcript.marker(.self)
        #expect(try transcript.apply([:]).map(patch) == [.object([:])])
        #expect(try transcript.apply([:]).isEmpty)
    }

    // v1.9.0 harness-prompt.test.ts:286–302.
    @Test("adds, removes and replaces changed declarations, keeping the offered order")
    func toolChanges() throws {
        var transcript = PromptTranscript()
        let a = try promptTool("a"), b = try promptTool("b"), c = try promptTool("c")
        func messages(_ desired: [DurableToolDeclaration]) throws -> [[JSONValue]?] {
            try transcript.apply([:], tools: desired).map(\.model)
        }
        #expect(try messages([a, b]) == [[promptMessage(added: [a.json, b.json])]])
        #expect(try messages([a, b]).isEmpty)
        #expect(try messages([a, b, c]) == [[promptMessage(added: [c.json])]])
        #expect(try messages([a, c]) == [[promptMessage(removed: ["b"])]])
        let changed = try promptTool("a", "changed")
        #expect(try messages([changed, c]) == [[promptMessage(removed: ["a"], added: [changed.json])]])
        #expect(try transcript.offeredTools() == ["c", "a"])
        #expect(try messages([changed, c]).isEmpty)
        #expect(try messages([b, changed, c]) == [[promptMessage(added: [b.json])]])
        #expect(try transcript.offeredTools() == ["c", "a", "b"])
        #expect(try messages([]) == [[promptMessage(removed: ["c", "a", "b"])]])
    }

    // v1.9.0 harness-prompt.test.ts:305–334.
    @Test("puts tool changes on the section entry and re-declares every tool in order after a head cut")
    func toolChangesLast() throws {
        var transcript = PromptTranscript()
        let a = try promptTool("a"), b = try promptTool("b"), c = try promptTool("c")
        let initial: JSONObject = ["x": "1", "y": "2"]
        #expect(try transcript.apply(initial, tools: [a]).map(\.model) == [[promptMessage(initial, added: [a.json])]])
        let kept = try transcript.append(EntryDraft(kind: "pi.user", model: EntryRecord.encodeMessages([promptUser("keep")])))
        let reordered = try transcript.apply(["y": "2", "x": "1"], tools: [a, b])
        #expect(reordered.map(\.model) == [[promptMessage(added: [b.json])]])
        let firstDelta = try #require(transcript.entries.last?.id)
        let desired: JSONObject = ["y": "2", "x": "10"]
        let combined = try transcript.apply(desired, tools: [a, b, c])
        #expect(combined.map(\.model) == [[promptMessage(["x": "10"], added: [c.json])]])
        let secondDelta = try #require(transcript.entries.last?.id)
        #expect(try transcript.apply(desired, tools: [c, b, a]).isEmpty)

        _ = try transcript.marker(.entry(kept))
        let expected = [promptMessage(desired, added: [c.json, b.json, a.json])]
        let baseline = try transcript.apply(desired, tools: [c, b, a])
        #expect(baseline.map(\.model) == [expected])
        #expect(baseline.first?.edits == [.omit(target: firstDelta), .omit(target: secondDelta)])
        #expect(try transcript.offeredTools() == ["c", "b", "a"])
        _ = try transcript.marker(.self)
        let next = try transcript.apply(desired, tools: [c, b, a])
        #expect(next.map(\.model) == [expected])
        #expect(next.first?.edits == nil)
    }

    // v1.9.0 ai/src/utils/transcript.ts:123–140. Preserve the model fields and their schema.
    @Test func onlyModelDeclarationFieldsAffectTheStoredTool() throws {
        var transcript = PromptTranscript()
        let schema: JSONObject = ["type": "object", "properties": ["x": ["type": "string"]]]
        let declaration: JSONObject = ["name": "inspect", "description": "Read a row.", "parameters": .object(schema), "constrainedSampling": false]
        let registration = try DurableToolDeclaration(json: [
            "label": "Inspect", "constrainedSampling": false, "parameters": .object(schema),
            "description": "Read a row.", "name": "inspect"
        ])
        let added = try transcript.apply([:], tools: [registration])
        let stored = try #require(added.first?.model?.first?["toolsAdded"]?[0]?.objectValue)
        #expect(try stored.jsonText() == declaration.jsonText())
        let same = try DurableToolDeclaration(json: declaration)
        #expect(try transcript.apply([:], tools: [same]).isEmpty)
    }

    @Test func pluralPlannersReturnZeroOrOneDraft() throws {
        let a = try harnessTestTool("a"), b = try harnessTestTool("b")
        let registrations = [a, b]
        let declarations = try registrations.map(DurableToolDeclaration.init)
        let desired: JSONObject = ["x": "1", "y": "2"]
        let view = ContextView()
        let initial = try #require(try planSystemEntry(view: view, desired: desired, registrations: registrations, timestamp: 7))
        #expect(try planSystemEntries(view: view, desired: desired, registrations: registrations, timestamp: 7) == [initial])
        #expect(try planSystemEntries(view: view, desired: desired, tools: declarations, timestamp: 7) == [initial])

        let aiTools = registrations.map(\.declaration)
        let aiDraft = try #require(try planSystemEntry(view: view, desired: desired, tools: aiTools, timestamp: 7))
        #expect(try planSystemEntries(view: view, desired: desired, tools: aiTools, timestamp: 7) == [aiDraft])

        var transcript = PromptTranscript()
        _ = try transcript.append(initial)
        let after = try deriveContext(entries: transcript.entries)
        let reordered: JSONObject = ["y": "2", "x": "1"]
        #expect(try planSystemEntries(view: after, desired: reordered, registrations: [b, a], timestamp: 7).isEmpty)
        #expect(try planSystemEntries(view: after, desired: reordered, tools: Array(declarations.reversed()), timestamp: 7).isEmpty)
        var aiTranscript = PromptTranscript()
        _ = try aiTranscript.append(aiDraft)
        let afterAI = try deriveContext(entries: aiTranscript.entries)
        #expect(try planSystemEntries(view: afterAI, desired: reordered, tools: Array(aiTools.reversed()), timestamp: 7).isEmpty)
    }

    @Test("schema key order changes cause a new declaration")
    func schemaOrder() throws {
        let left = try DurableToolDeclaration(name: "x", description: "x", parameters: ["type": "object", "properties": .object([:])])
        let right = try DurableToolDeclaration(name: "x", description: "x", parameters: ["properties": .object([:]), "type": "object"])
        #expect(try !durableDeclarationsEqual(left, right))
        var transcript = PromptTranscript()
        _ = try transcript.apply([:], tools: [left])
        let changed = try transcript.apply([:], tools: [right])
        #expect(changed.first?.model?.first?["toolsRemoved"]?.arrayValue?.count == 1)
        #expect(changed.first?.model?.first?["toolsAdded"]?.arrayValue?.count == 1)
    }
}
