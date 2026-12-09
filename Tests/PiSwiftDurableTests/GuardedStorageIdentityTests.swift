import PiSwiftChord
import Testing
@testable import PiSwiftDurable

@Suite("PiSwiftDurableTests.GuardedStorageIdentity", .timeLimit(.minutes(2)))
struct GuardedStorageIdentityTests {
    // v1.8.0 session-tables.test.ts:370. Exercise both Session storage paths.
    @Test(arguments: [false, true])
    func invalidReadsStopBeforeStorage(readOnly: Bool) async throws {
        let backend = MemoryStorage()
        let session = try await Session.openWithDocumentRetention(storage: backend, now: { 0 },
            documentRetentionMs: { nil }, readOnly: readOnly, context: .background)
        // Every read from this backend now throws its closed error.
        try await backend.close(context: .background)
        let storage = session.storage
        let nul = "nul.\0"
        let suffix = #""nul.\u0000" contains a lone surrogate or NUL"#
        await #expect(throws: StorageRequestError("Task kind \(suffix)")) {
            _ = try await storage.scanTasks(.init(kind: nul), limit: 10, cursor: nil, context: .background)
        }
        await #expect(throws: StorageRequestError("Request ID must not be empty")) {
            _ = try await storage.submissionByRequest(rootConversationID, requestId: "", context: .background)
        }
        await #expect(throws: StorageRequestError("Request ID \(suffix)")) {
            _ = try await storage.submissionByRequest(rootConversationID, requestId: nul, context: .background)
        }
        await #expect(throws: StorageRequestError("Document kind \(suffix)")) {
            _ = try await storage.scanDocuments(.init(scope: .session(), at: .current, kind: nul),
                limit: 10, cursor: nil, context: .background)
        }
        await #expect(throws: StorageRequestError("Document kind \(suffix)")) {
            _ = try await storage.findDocument(.init(kind: nul, scope: .session(), key: ""),
                at: .current, context: .background)
        }
        await #expect(throws: StorageRequestError("Document key must not be empty")) {
            _ = try await storage.findDocument(.init(kind: "k", scope: .session(), key: ""),
                at: .current, context: .background)
        }
        await #expect(throws: StorageRequestError("Document key \(suffix)")) {
            _ = try await storage.findDocument(.init(kind: "k", scope: .session(), key: nul),
                at: .current, context: .background)
        }
        #expect(session.failure == nil)
        try await session.close(context: .background)
    }

    @Test func validReadsAndWritesSucceedAfterARefusedRead() async throws {
        let h = try await openTestSession()
        let conversation = try await createConversation(h.session)
        let storage = h.session.storage
        let reads = await h.storage.findDocumentReadCount
        await #expect(throws: StorageRequestError("Document key must not be empty")) {
            _ = try await storage.findDocument(.init(kind: "", scope: .session(), key: ""),
                at: .current, context: .background)
        }
        #expect(await h.storage.findDocumentReadCount == reads)
        for kind in [nil, ""] as [String?] {
            let tasks = try await storage.scanTasks(.init(kind: kind), limit: 10, cursor: nil, context: .background)
            let documents = try await storage.scanDocuments(.init(scope: .session(), at: .current, kind: kind),
                limit: 10, cursor: nil, context: .background)
            #expect(tasks.items.isEmpty)
            #expect(documents.items.isEmpty)
        }
        #expect(try await storage.findDocument(.init(kind: "", scope: .session()), at: .current, context: .background) == nil)
        #expect(await h.storage.findDocumentReadCount == reads + 1)
        let request = "\"pair.😀"
        let created = try await h.session.commit({ tx in
            try await tx.createSubmission(.input(conversationId: conversation, requestId: request))
        }, context: .background)
        let found = try await h.session.commit({ tx in
            try await tx.submissionByRequest(conversation, requestId: request)
        }, context: .background)
        #expect(found?.id == created.id)
        #expect(h.session.failure == nil)
        try await h.session.close(context: .background)
    }

    @Test func cancellationAndSessionFailureTakePrecedence() async throws {
        let h = try await openTestSession()
        let storage = h.session.storage
        let cancelled = ChordContext.background.withCancel()
        let reason = SessionError.message("Cancelled by caller")
        cancelled.cancel(reason)
        let address = DocumentAddress(kind: "test", scope: .session(), key: "")
        await #expect(throws: reason) {
            _ = try await storage.findDocument(address, at: .current, context: cancelled.context)
        }
        #expect(await h.storage.findDocumentReadCount == 0)
        #expect(h.session.failure == nil)
        let cause = HarnessStorageFailure()
        h.session.fail(cause)
        await expectSessionFailure(cause) {
            try await storage.findDocument(address, at: .current, context: cancelled.context)
        }
        #expect(await h.storage.findDocumentReadCount == 0)
        try await h.session.close(context: .background)
    }
}
