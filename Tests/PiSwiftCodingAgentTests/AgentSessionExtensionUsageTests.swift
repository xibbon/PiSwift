import Foundation
import Testing
import PiSwiftAI
import PiSwiftAgent
@testable import PiSwiftCodingAgent

// v1.8.0 test/suite/agent-session-extension-usage.test.ts
@Suite struct AgentSessionExtensionUsageTests {
    private let record = UsageRecord(kind: "subagent", provider: "subagent-provider", model: "subagent-model",
        usage: Usage(input: 10, output: 20, cacheRead: 30, cacheWrite: 40, totalTokens: 100,
                     cost: UsageCost(input: 0.1, output: 0.2, cacheRead: 0.3, cacheWrite: 0.4, total: 1)))

    private func makeSession(_ manager: SessionManager, _ extensionFactory: InlineExtension) throws -> AgentSession {
        let loaded = ExtensionLoader.load(extensionFactory, cwd: manager.getCwd(), eventBus: createEventBus())
        let hook = try #require(loaded.hook)
        let registry = ModelRegistry(.inMemory())
        let runner = HookRunner([hook], manager.getCwd(), manager, registry)
        return AgentSession(config: AgentSessionConfig(agent: Agent(), sessionManager: manager,
            settingsManager: .inMemory(), resourceLoader: TestResourceLoader(), hookRunner: runner,
            modelRegistry: registry))
    }

    @Test func countsExtensionUsageAndSavesTheEntryAfterHostRebinding() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = SessionManager.create(dir.path, dir.path)
        let returned = LockedState<SessionEntry?>(nil)
        var withEmptyNote = record
        withEmptyNote.note = ""
        let session = try makeSession(manager, InlineExtension(name: "billing") { [withEmptyNote] api in
            api.on("session_start") { [weak api] (_: SessionStartEvent, _: HookContext) in
                let entry = try #require(api).appendUsage(withEmptyNote)
                returned.withLock { $0 = entry }
                return nil
            }
        })
        defer { session.dispose() }
        session.hookRunner?.initialize(getModel: { nil }, appendEntryHandler: { _, _ in })
        let events = LockedState<[String]>([])
        _ = session.subscribe { event in
            if case .entryAppended(let entry) = event { events.withLock { $0.append(entry.id) } }
        }
        let parent = manager.getLeafId()
        let before = session.getSessionStats()
        await session.startExtensions()
        let entry = try #require(returned.withLock { $0 })
        #expect(events.withLock { $0 } == [entry.id])
        #expect(entry.parentId == parent)
        #expect(manager.getLeafId() == entry.id)
        #expect(sessionTimestampMilliseconds(entry.timestamp) != nil)
        let after = session.getSessionStats()
        #expect(after.tokens.input == before.tokens.input + 10)
        #expect(after.tokens.output == before.tokens.output + 20)
        #expect(after.cost == before.cost + 1)
        #expect(after.totalMessages == before.totalMessages)
        #expect(after.toolCalls == before.toolCalls)
        #expect(after.toolResults == before.toolResults)
        let row = try #require(getUsageCostBreakdown(manager.getEntries()).first { $0.key == "subagent-provider/subagent-model" })
        #expect(row.tokens == 100)
        #expect(row.cost == 1)
        #expect(session.messages.isEmpty)

        // The tag keeps a usage-only session in memory (session-manager.ts:1204): the first
        // conversation message writes the file with every buffered entry, the usage record included.
        let path = try #require(manager.getSessionFile())
        #expect(!FileManager.default.fileExists(atPath: path))
        manager.appendMessage(.user(UserMessage(content: .text("after usage"))))
        let reopened = try SessionManager.openValidated(path, dir.path)
        #expect(reopened.buildSessionProjection().messages.count == 1)
        guard case .usage(let saved) = reopened.getEntry(entry.id) else {
            Issue.record("The reopened session has no usage entry.")
            return
        }
        #expect(saved.kind == record.kind)
        #expect(saved.model == record.model)
        #expect(saved.provider == record.provider)
        #expect(saved.usage.input == 10)
        #expect(saved.usage.output == 20)
        #expect(saved.usage.cacheRead == 30)
        #expect(saved.usage.cacheWrite == 40)
        #expect(saved.usage.totalTokens == 100)
        #expect(saved.usage.cost.total == 1)
        #expect(saved.note == nil)
        let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
        let line = try #require(lines.first { $0.contains("\"id\":\"\(entry.id)\"") })
        let json = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(json["type"] as? String == "usage")
        #expect(json["note"] == nil)
    }

    @Test func failedWriteThrowsAndPreservesTheLeaf() throws {
        // A usage-only session is not written (session-manager.ts:1204). Start the file with a
        // conversation message, then put a directory at its path: the next append must fail even as root.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = SessionManager.create(dir.path, dir.path)
        try manager.appendMessageChecked(.user(UserMessage(content: .text("start"))))
        let path = try #require(manager.getSessionFile())
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        let captured = LockedState<HookAPI?>(nil)
        let session = try makeSession(manager, InlineExtension(name: "billing") { api in
            captured.withLock { $0 = api }
        })
        defer { session.dispose() }
        let events = LockedState<[String]>([])
        _ = session.subscribe { event in
            if case .entryAppended(let entry) = event { events.withLock { $0.append(entry.id) } }
        }
        let api = try #require(captured.withLock { $0 })
        let before = manager.getEntries().map(\.id)
        let leaf = manager.getLeafId()
        #expect(throws: SessionManagerError.self) { try api.appendUsage(record) }
        var invalid = record
        invalid.usage.cost.total = .infinity
        #expect(throws: EncodingError.self) { try api.appendUsage(invalid) }
        #expect(events.withLock { $0.isEmpty })
        #expect(manager.getEntries().map(\.id) == before)
        #expect(manager.getLeafId() == leaf)
    }

    @Test func unboundAndStaleCallsThrowTheirRuntimeErrors() throws {
        let captured = LockedState<HookAPI?>(nil)
        let loaded = ExtensionLoader.load(InlineExtension(name: "billing") { [record] api in
            captured.withLock { $0 = api }
            do {
                try api.appendUsage(record)
                Issue.record("Usage was accepted during extension loading.")
            } catch {
                #expect(error.localizedDescription == "Extension runtime not initialized. Action methods cannot be called during extension loading.")
            }
        }, cwd: FileManager.default.temporaryDirectory.path, eventBus: createEventBus())
        let hook = try #require(loaded.hook)
        hook.dispose()
        let api = try #require(captured.withLock { $0 })
        do {
            try api.appendUsage(record)
            Issue.record("Usage was accepted after session disposal.")
        } catch HookAPIError.inactive(let path) {
            #expect(path == "<inline:billing>")
        }
    }
}
