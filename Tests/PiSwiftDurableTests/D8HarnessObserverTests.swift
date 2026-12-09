import PiSwiftChord
import PiSwiftDurable
import PiSwiftDurableTesting
import Synchronization
import Testing

private struct ObserverNotes: Codable, Sendable {
    final class Body: Codable, Sendable {
        let text: String
        init(_ text: String) { self.text = text }
    }
    let body: Body
}

private final class FirstViewEntries: Sendable {
    private let entries: Mutex<[EntryRecord]>
    init(_ entries: [EntryRecord]) { self.entries = Mutex(entries) }

    // A mutable borrow of a shared array copies its buffer. After publication
    // this probe must be the only remaining owner of the first window's buffer.
    func isSoleOwner() -> Bool {
        entries.withLock { entries in
            guard !entries.isEmpty else { return false }
            let original = entries.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
            return entries.withUnsafeMutableBufferPointer { UInt(bitPattern: $0.baseAddress) == original }
        }
    }
}

private struct ObserverLifetimeProbes {
    let detach: [@Sendable () -> Void]
    let entries: FirstViewEntries
    let graph: SessionObserverWeak<TaskGraph>
    let body: SessionObserverWeak<ObserverNotes.Body>
    let signals: [SessionObserverWeak<AbortSignal>]
}

private func attachLifetimeProbes(harness: Harness, root: Conversation, notes: SessionDocToken<ObserverNotes>,
                                  advances: SessionTestLog<String>) async throws -> ObserverLifetimeProbes {
    let signals = (0..<3).map { _ in AbortController().signal }
    func observer<Value>(_ name: String) -> Observer<Value> {
        Observer(advance: { call, _ in
            if case .value(_, _, false) = call { advances.append(name) }
        }, end: { _ in })
    }
    let view = try await harness.observeConversation(root.id, observer: observer("view"),
                                                      context: .background.withAbortSignal(signals[0]))
    let graph = try await harness.observeTaskGraph(observer("graph"), context: .background.withAbortSignal(signals[1]))
    let doc = try #require(try await harness.observeDoc(notes, observer: observer("document"),
                                                       context: .background.withAbortSignal(signals[2])))
    #expect(view.value.entries.last?.kind == "note")
    #expect(doc.value.body.text == "first")
    return ObserverLifetimeProbes(detach: [view.detach, graph.detach, doc.detach],
                                 entries: FirstViewEntries(view.value.entries), graph: SessionObserverWeak(graph.value),
                                 body: SessionObserverWeak(doc.value.body), signals: signals.map(SessionObserverWeak.init))
}

@Suite(.timeLimit(.minutes(1))) struct D8HarnessObserverTests {
    enum Backend: CaseIterable { case memory, sqlite }

    // v1.8.0 harness-observers.test.ts:295
    @Test func storedDetachReleasesFirstValuesAndAttachmentContexts() async throws {
        let notes = try SessionDocToken<ObserverNotes>(kind: "test.observers.first-values", version: 1,
            initial: { ObserverNotes(body: .init("first")) }, checkpointWhen: { _, _, _ in true })
        let missingTask = try TaskKind<Int, HarnessTaskCheckpoint>(name: "test.observers.first-values.missing",
            version: 1, initial: { _ in HarnessTaskCheckpoint() })
        let harness = try await openTasks(tasks: []).harness
        let root = try await harness.root(context: .background)
        try await root.commit({ tx in
            _ = try await tx.doc(notes)
            _ = try await tx.appendEntry(root.id, value: .init(kind: "note"))
        }, context: .background)
        let advances = SessionTestLog<String>()
        let probes = try await attachLifetimeProbes(harness: harness, root: root, notes: notes, advances: advances)
        #expect(probes.graph.value != nil)
        #expect(probes.body.value != nil)
        try await root.commit({ tx in
            try await tx.doc(notes).set("body", ["text": "second"])
            _ = try await tx.appendEntry(root.id, value: .init(kind: "note"))
            _ = try await tx.createTask(missingTask, input: 0, options: .init(ownership: .conversation()))
        }, context: .background)
        #expect(advances.values.sorted() == ["document", "graph", "view"])
        #expect(probes.entries.isSoleOwner())
        #expect(probes.graph.value == nil)
        #expect(probes.body.value == nil)
        for signal in probes.signals { #expect(signal.value == nil) }
        for detach in probes.detach { detach() }
        try await harness.close(context: .background)
    }

    // v1.8.0 harness-observers.test.ts:356
    @Test(arguments: Backend.allCases)
    func absentConversationRejectsBeforeScanning(_ backend: Backend) async throws {
        let base: any DurableStorage = switch backend {
        case .memory: MemoryStorage()
        case .sqlite: try await SqliteStorage.open(path: ":memory:")
        }
        let storage = H6CountingStorage(base)
        let harness = try await openTasks(storage: storage, tasks: []).harness
        let scans = storage.rangeScans
        let id = try ConversationID(12345)
        let observer = Observer<ConversationView>(advance: { _, _ in }, end: { _ in })
        await #expect(throws: SessionError.message("Conversation 12345 does not exist")) {
            _ = try await harness.observeConversation(id, observer: observer, context: .background)
        }
        #expect(storage.rangeScans == scans)
        let root = try await harness.root(context: .background)
        #expect(root.id != id)
        try await harness.close(context: .background)
    }

    // v1.8.0 harness-observers.test.ts:371
    @Test func lastDetachDuringWindowScanReadsTheNewConfiguration() async throws {
        let base = ControlledStorage()
        let storage = H6CountingStorage(base)
        let harness = try await openTasks(storage: storage, tasks: []).harness
        let root = try await harness.root(context: .background)
        try await root.configure(change: .init(thinkingLevel: .set(.low)), context: .background)
        let old = try await harness.observeConversation(root.id, observer: Observer(
            advance: { _, _ in }, end: { _ in }), context: .background)
        #expect(old.value.docs["pi.agent"]?["thinkingLevel"] == "low")

        let write = await base.holdCommits()
        let committing = settled {
            try await root.configure(change: .init(thinkingLevel: .set(.high)), context: .background)
        }
        await write.waitUntilEntered()
        let scan = SessionTestGate()
        storage.holdNextRange(scan)
        defer { scan.release() }
        let levels = SessionTestLog<JSONValue?>()
        let reading = Task {
            try await harness.observeConversation(root.id, observer: Observer(advance: { call, _ in
                if case .value(let value, _, false) = call {
                    levels.append(value.docs["pi.agent"]?["thinkingLevel"])
                }
            }, end: { _ in }), context: .background)
        }
        await storage.scanStarted.wait()
        old.detach()
        await write.release()
        try await eventually { committing.isSettled }
        try await committing.waitForSettlement().get()
        scan.release()
        let reader = try await reading.value
        _ = try await failureNote(root)
        #expect(reader.value.docs["pi.agent"]?["thinkingLevel"] == "high")
        #expect(levels.values == ["high"])
        reader.detach()
        try await harness.close(context: .background)
    }
}
