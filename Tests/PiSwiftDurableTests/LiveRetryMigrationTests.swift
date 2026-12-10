import Testing
import PiSwiftChord
@testable import PiSwiftDurable

@Suite struct LiveRetryMigrationTests {
    private func seed(_ value: JSONObject, version: Int, session: Session) async throws -> ConversationID {
        let token = try ConversationDocToken<JSONObject>(kind: "pi.live", version: version, fork: .initial,
            initial: { value }, checkpointWhen: { _, _, _ in false })
        let id = try await createConversation(session)
        _ = try await session.commit({ tx in try await tx.doc(token, conversationId: id) }, context: .background)
        return id
    }

    private func stored(_ harness: SessionTestHarness, id: ConversationID) async throws -> StoredDocument {
        let address = DocumentAddress(kind: "pi.live", scope: .conversation(conversationId: id))
        let record = try #require(try await harness.storage.findDocument(address, at: .current, context: .background))
        return try #require(try await harness.storage.document(record.id, at: .current, context: .background))
    }

    // v1.9.0 harness-compaction.test.ts:2648, “gives a version 3 pending retry its start `from` as its `at`”.
    @Test func givesVersion3PendingRetriesTheirDeadlineAsStart() async throws {
        let old = #"{"run":{"taskId":9,"inputs":[4],"turns":1},"generation":{"attempt":2,"retry":{"at":61000,"error":"overloaded"}},"compactions":[{"taskId":7,"trigger":"manual","blocking":false,"attempt":1,"retry":{"at":5000,"error":"busy"}},{"taskId":8,"trigger":"threshold","blocking":false,"attempt":1}]}"#
        let expected = #"{"run":{"taskId":9,"inputs":[4],"turns":1},"generation":{"attempt":2,"retry":{"from":61000,"at":61000,"error":"overloaded"}},"compactions":[{"taskId":7,"trigger":"manual","blocking":false,"attempt":1,"retry":{"from":5000,"at":5000,"error":"busy"}},{"taskId":8,"trigger":"threshold","blocking":false,"attempt":1}]}"#
        let harness = try await openTestSession()
        let id = try await seed(#require(try JSONValue(jsonText: old).objectValue), version: 3, session: harness.session)
        let read = try #require(try await harness.session.snapshot(LiveDoc, conversationId: id, context: .background))
        #expect(try JSONValue(encoding: read).jsonText() == expected)

        let before = try await stored(harness, id: id)
        #expect(before.version == 3)
        #expect(try before.value.jsonText() == old)
        _ = try await harness.session.commit({ tx in try await tx.doc(LiveDoc, conversationId: id) }, context: .background)
        let after = try await stored(harness, id: id)
        #expect(after.version == 4)
        #expect(after.deltasSinceBase == 0)
        #expect(try after.value.jsonText() == expected)

        let idleId = try await seed(["generation": ["attempt": 1]], version: 3, session: harness.session)
        let idle = try #require(try await harness.session.snapshot(LiveDoc, conversationId: idleId, context: .background))
        #expect(try JSONValue(encoding: idle).jsonText() == #"{"generation":{"attempt":1}}"#)
        try await harness.session.close(context: .background)
    }

    // v1.9.0 harness-compaction.test.ts:2558, “reads a version 1 value with each compaction's `reason` as
    // `trigger`, and stores it migrated on its next write”.
    @Test func version1CompactionTriggersAreStoredOnNextWrite() async throws {
        let old: JSONObject = ["run": ["taskId": 9, "inputs": [4]],
            "compactions": [["taskId": 7, "reason": "threshold", "blocking": true, "attempt": 2]],
            "compactionFailure": ["taskId": 5, "reason": "manual", "error": "no model"]]
        let expected = #"{"run":{"taskId":9,"inputs":[4],"turns":0},"compactions":[{"taskId":7,"trigger":"threshold","blocking":true,"attempt":2}],"compactionFailure":{"taskId":5,"trigger":"manual","error":"no model"}}"#
        let harness = try await openTestSession()
        let id = try await seed(old, version: 1, session: harness.session)
        let read = try #require(try await harness.session.snapshot(LiveDoc, conversationId: id, context: .background))
        #expect(try JSONValue(encoding: read).jsonText() == expected)
        let before = try await stored(harness, id: id)
        #expect(before.version == 1)
        #expect(try before.value.jsonText() == old.jsonText())
        try await harness.session.commit({ tx in
            let draft = try await tx.doc(LiveDoc, conversationId: id)
            try #require(try draft.child("compactions")?.child(0)).set("attempt", 3)
        }, context: .background)
        let after = try await stored(harness, id: id)
        #expect(after.version == 4)
        #expect(after.value["compactions"]?[0]?["attempt"] == 3)
        #expect(after.value["compactions"]?[0]?["trigger"] == "threshold")
        #expect(after.value["compactionFailure"]?["trigger"] == "manual")
        try await harness.session.close(context: .background)
    }

    @Test func migrationPreservesMemberOrderAndAZeroStartOnASecondPass() throws {
        let old = #"{"extra":1,"generation":{"x":0,"retry":{"at":8,"more":false,"from":0,"error":"busy"}},"compactions":[{"reason":"manual","retry":{"error":"retry","at":7,"extra":true},"other":2},{}],"compactionFailure":{"reason":"threshold","retry":{"at":1}}}"#
        let expected = #"{"extra":1,"generation":{"x":0,"retry":{"from":0,"at":8,"more":false,"error":"busy"}},"compactions":[{"trigger":"manual","retry":{"from":7,"error":"retry","at":7,"extra":true},"other":2},{}],"compactionFailure":{"trigger":"threshold","retry":{"at":1}}}"#
        let result = migrateLiveState(try #require(try JSONValue(jsonText: old).objectValue))
        #expect(try result.jsonText() == expected)
        #expect(try migrateLiveState(result).jsonText() == expected)
        #expect(try migrateLiveState([:]).jsonText() == "{}")
    }

    @Test func rawRetryDecodersUseTheDeadlineOnlyWhenTheStartIsAbsent() throws {
        let old: JSONValue = ["at": 77, "error": "busy"]
        let current: JSONValue = ["from": 0, "at": 77, "error": "busy"]
        for (fields, from) in [(old, Int64(77)), (current, 0)] {
            let expected = LiveRetry(from: from, at: 77, error: "busy")
            let generation: JSONValue = ["attempt": 1, "retry": fields]
            let status: JSONValue = ["taskId": 1, "trigger": "manual", "blocking": false, "attempt": 1, "retry": fields]
            #expect(try generation.decode(LiveGeneration.self).retry == expected)
            #expect(try status.decode(CompactionStatus.self).retry == expected)
        }
        #expect(LiveRetry(at: 77, error: "busy") == LiveRetry(from: 77, at: 77, error: "busy"))
    }

    @Test func liveReaderRejectsVersion5WithTheDowngradeDiagnostic() async throws {
        let harness = try await openTestSession()
        let id = try await seed([:], version: 5, session: harness.session)
        let record = try await stored(harness, id: id).record
        let error = DocumentDefinitionError("Document \(record.id.rawValue) (pi.live) has newer version 5 than 4")
        await #expect(throws: error) {
            _ = try await harness.session.snapshot(LiveDoc, conversationId: id, context: .background)
        }
        try await harness.session.close(context: .background)
    }
}
