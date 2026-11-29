import Testing
import PiSwiftAI
import PiSwiftChord
@testable import PiSwiftDurable
import PiSwiftDurableTesting

@Suite struct DV2TaggedSlotTests {
    @Test("slot origin controls argument, entry, and summary updates even for stale task input")
    func mismatchedInputs() async throws {
        let opened = try await openChat(setup: HarnessChatSetup())
        let entry = try EntryID(31)
        let summary = NestedToolSummary(isError: false, durationMs: 4)
        let modelInput = ToolTaskInput.model(assistant: try EntryID(1), callId: "model")
        let nestedInput = ToolTaskInput.nested(parent: try TaskID(11), parentCallId: "model", key: "stale",
            call: ToolCall(id: "nested", name: "echo", arguments: [:]))
        let snapshots = try await opened.root.commit({ tx -> [JSONValue] in
            let live = try await tx.doc(LiveDoc, conversationId: opened.root.id)
            try live.set("tools", [["callId": "model", "name": "echo", "taskId": 11, "status": "running"]])
            try live.set("nestedTools", [["callId": "nested", "name": "echo", "parentCallId": "model",
                                          "parentTaskId": 11, "taskId": 12, "arguments": ["text": "old"], "status": "running"]])
            let model = try #require(try findSlot(live: live, taskId: TaskID(11)))
            let nested = try #require(try findSlot(live: live, taskId: TaskID(12)))
            guard case .model = model.kind, case .nested = nested.kind else {
                Issue.record("Wrong slot tags"); return []
            }
            try updateNestedSlotArguments(model, ["text": "wrong"])
            try finishToolSlot(model, kind: nestedInput.slotKind, summary: summary)
            try finishToolSlot(nested, kind: modelInput.slotKind, entry: entry)
            let stale = try live.snapshot()
            try updateNestedSlotArguments(nested, ["text": "final"])
            try finishToolSlot(model, kind: modelInput.slotKind, entry: entry)
            try finishToolSlot(nested, kind: nestedInput.slotKind, summary: summary)
            return [stale, try live.snapshot()]
        }, context: .background)
        let stale = try #require(snapshots.first?.objectValue)
        let oldModel = try #require(stale["tools"]?.arrayValue?.first?.objectValue)
        let oldNested = try #require(stale["nestedTools"]?.arrayValue?.first?.objectValue)
        #expect(oldModel["status"] == "running" && oldModel["summary"] == nil && oldModel["arguments"] == nil)
        #expect(oldNested["status"] == "running" && oldNested["entry"] == nil && oldNested["arguments"] == ["text": "old"])
        let finished = try #require(snapshots.last?.objectValue)
        let newModel = try #require(finished["tools"]?.arrayValue?.first?.objectValue)
        let newNested = try #require(finished["nestedTools"]?.arrayValue?.first?.objectValue)
        #expect(newModel["status"] == "done" && newModel["entry"] == .number(31) && newModel["summary"] == nil)
        #expect(newNested["status"] == "done" && newNested["summary"] != nil && newNested["entry"] == nil)
        #expect(newNested["arguments"] == ["text": "final"])
        try await opened.harness.close(context: .background)
    }
}
