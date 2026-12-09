import Testing
import PiSwiftChord
@testable import PiSwiftDurable

// v1.8.0 session-tables.test.ts:333–368.
@Suite struct TransactionIdentityTests {
    @Test(arguments: ["", "nul.\0"])
    func requestIDIsCheckedBeforeConversationLookup(_ requestID: String) async throws {
        let harness = try await openTestSession()
        let missing = try ConversationID(999)
        let message = requestID.isEmpty ? "Request ID must not be empty"
            : #"Request ID "nul.\u0000" contains a lone surrogate or NUL"#
        let reads = await harness.storage.conversationReadCount
        let creates: [SubmissionCreate] = [
            .input(conversationId: missing, requestId: requestID),
            .write(conversationId: missing, requestId: requestID),
            .continue(conversationId: missing, requestId: requestID)
        ]
        for create in creates {
            await #expect(throws: DurableValueError.invalidIdentity(message)) {
                _ = try await harness.session.commit({ try await $0.createSubmission(create) }, context: .background)
            }
        }
        await #expect(throws: StorageRequestError(message)) {
            _ = try await harness.session.commit({ tx in
                try await tx.submissionByRequest(missing, requestId: requestID)
            }, context: .background)
        }
        #expect(await harness.storage.conversationReadCount == reads)
        #expect(await harness.storage.mintCount == 0)
        #expect(await harness.storage.commits.isEmpty)
        #expect(harness.session.failure == nil)
        let conversation = try await createConversation(harness.session)
        let unknown = try await harness.session.commit({ tx in
            try await tx.submissionByRequest(conversation, requestId: "known")
        }, context: .background)
        #expect(unknown == nil)
    }

    @Test func admissionReusesTheExactRequestID() async throws {
        let harness = try await openTestSession()
        let conversation = try await createConversation(harness.session)
        let requestID = "\"request.😀"
        let record = try await harness.session.commit({ tx in
            try await tx.createSubmission(.input(conversationId: conversation, requestId: requestID))
        }, context: .background)
        let commits = await harness.storage.commits.count
        let mints = await harness.storage.mintCount
        let id = try await harness.session.commit({ tx in
            try await admitSubmission(tx: tx, conversationId: conversation,
                                      draft: .input(content: .text("again"), requestId: requestID),
                                      now: 1_000, queueModes: resolveSettings())
        }, context: .background)
        #expect(id == record.id)
        #expect(await harness.storage.commits.count == commits)
        #expect(await harness.storage.mintCount == mints)
        let omitted = try await harness.session.commit({ tx in
            try await tx.createSubmission(.write(conversationId: conversation))
        }, context: .background)
        #expect(omitted.requestId == nil)
    }

    @Test(arguments: ["", "nul.\0"])
    func familyKeyIsCheckedBeforeAccess(_ key: String) async throws {
        let harness = try await openTestSession()
        let session = harness.session
        let sessionDoc = try SessionDocFamilyToken<JSONObject, JSONValue>(
            kind: "cache", version: 1, initial: { ["seed": $0] }, checkpointWhen: { _, _, _ in false })
        let latest = try ConversationDocFamilyToken<JSONObject, String>(
            kind: "latest", version: 1, fork: .initial, initial: { ["key": .string($0)] }, checkpointWhen: { _, _, _ in false })
        let history = try RewindableConversationDocFamilyToken<JSONObject, String>(
            kind: "history", version: 1, fork: .asOf, initial: { ["key": .string($0)] }, checkpointWhen: { _, _, _ in false })
        let task = try TaskDocFamilyToken<JSONObject, String>(
            kind: "task", version: 1, initial: { ["key": .string($0)] }, checkpointWhen: { _, _, _ in false })
        let conversation = try ConversationID(42)
        let taskID = try TaskID(43)
        let missingEntry = try EntryID(44)
        let observer = Observer<JSONObject>(advance: { _, _ in }, end: { _ in })
        let expected = DurableValueError.invalidIdentity(key.isEmpty ? "Document key must not be empty"
            : #"Document key "nul.\u0000" contains a lone surrogate or NUL"#)
        let finds = await harness.storage.findDocumentReadCount
        let reads = await harness.storage.entryReadCount

        await #expect(throws: expected) {
            _ = try await session.commit({ tx in
                try await tx.doc(sessionDoc, key: key, seed: .number(.infinity))
            }, context: .background)
        }
        await #expect(throws: expected) {
            try await session.commit({ tx in try await tx.retireDoc(task, taskId: taskID, key: key) }, context: .background)
        }
        await #expect(throws: expected) {
            _ = try await session.snapshot(latest, conversationId: conversation, key: key, context: .background)
        }
        await #expect(throws: expected) {
            _ = try await session.snapshotAsOf(history, conversationId: conversation, key: key, at: missingEntry, context: .background)
        }
        await #expect(throws: expected) {
            _ = try await session.watchDoc(sessionDoc, key: key, context: .background)
        }
        await #expect(throws: expected) {
            _ = try await session.documentState(history, conversationId: conversation, key: key, context: .background)
        }
        await #expect(throws: expected) {
            _ = try await session.observeDoc(task, taskId: taskID, key: key, observer: observer, context: .background)
        }
        #expect(await harness.storage.findDocumentReadCount == finds)
        #expect(await harness.storage.entryReadCount == reads)
        #expect(await harness.storage.mintCount == 0)
        #expect(await harness.storage.commits.isEmpty)
        #expect(session.failure == nil)

        try await session.close(context: .background)
        await #expect(throws: SessionError.closed) {
            _ = try await session.snapshot(sessionDoc, key: key, context: .background)
        }
    }

    @Test func familyStoresTheReplacementCharacterAndEmoji() async throws {
        let harness = try await openTestSession()
        let family = try SessionDocFamilyToken<JSONObject, String>(
            kind: "\"quoted", version: 1, initial: { ["seed": .string($0)] }, checkpointWhen: { _, _, _ in false })
        for key in ["cut.\u{fffd}", "pair.😀"] {
            _ = try await harness.session.commit({ tx in try await tx.doc(family, key: key, seed: key) }, context: .background)
            let writes = try #require(await harness.storage.commits.last)
            guard case .documentCreate(let created, _, _) = writes.first else {
                Issue.record("Expected a document creation")
                return
            }
            #expect(created.key == key)
            let found = try await harness.session.readOnLine {
                try await harness.session.storage.findDocument(
                    DocumentAddress(kind: "\"quoted", scope: .session(), key: key), at: .current, context: .background)
            }
            #expect(found?.key == key)
            #expect(try await harness.session.snapshot(family, key: key, context: .background)?["seed"] == .string(key))
        }
        #expect(await harness.storage.commits.count == 2)
    }

    @Test func readerAndTransactionRejectAnInvalidKeyAlreadyInMemory() async throws {
        let harness = try await openTestSession()
        let family = try RewindableConversationDocFamilyToken<JSONObject, String>(
            kind: "old", version: 1, fork: .asOf, initial: { ["seed": .string($0)] }, checkpointWhen: { _, _, _ in false })
        let conversation = try ConversationID(1)
        let address = DocumentAddress(kind: "old", scope: .conversation(conversationId: conversation), key: "")
        let record = try DocumentRecord(id: DocumentID(2), kind: address.kind, scope: address.scope,
                                       createdAt: Seq(1), key: "", history: .rewindable, fork: .asOf)
        let loaded = try LoadedDocument(address: address, record: record, storedVersion: 1, valueVersion: 1,
                                        deltasSinceBase: 0, tracker: Delta.track(.object(["cached": true])))
        harness.session.installDocument(loaded)
        #expect(harness.session.cachedDocument(address) === loaded)
        let reader = documentReader(session: harness.session, storage: harness.session.storage)
        let error = DurableValueError.invalidIdentity("Document key must not be empty")
        await #expect(throws: error) {
            _ = try await reader.snapshot(family, conversationId: conversation, key: "", context: .background)
        }
        await #expect(throws: error) {
            _ = try await reader.snapshotAsOf(family, conversationId: conversation, key: "", at: EntryID(1), context: .background)
        }

        let copy = ForkDocumentCopy(record: family.definition.create(address, id: record.id),
                                    source: DocumentCopySource(id: try DocumentID(3), at: .current))
        await #expect(throws: error) {
            _ = try await harness.session.commit({ tx in
                tx.documents.stageForkCopies([copy])
                return try await tx.doc(family, conversationId: conversation, key: "", seed: "")
            }, context: .background)
        }
        await #expect(throws: error) {
            try await harness.session.commit({ tx in
                tx.documents.stageForkCopies([copy])
                try await tx.retireDoc(family, conversationId: conversation, key: "")
            }, context: .background)
        }
        #expect(await harness.storage.documentReadCount == 0)
        #expect(await harness.storage.mintCount == 0)
        #expect(await harness.storage.commits.isEmpty)
    }
}
