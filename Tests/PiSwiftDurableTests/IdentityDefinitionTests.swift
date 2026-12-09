import PiSwiftChord
import PiSwiftDurable
import Testing

@Suite struct IdentityDefinitionTests {
    private struct Checkpoint: TaskCheckpoint {
        enum Phase: String, Codable { case work }
        var phase = Phase.work
    }

    // v1.8.0 session-tables.test.ts:333. Definitions fail before task registration.
    @Test func taskKindsFailAtConstructionWithJSONQuotedText() {
        let name = "\"/\n\\😀\0"
        let error = DurableValueError.invalidIdentity(#"Task kind "\"/\n\\😀\u0000" contains a lone surrogate or NUL"#)
        #expect(throws: error) {
            try TaskKind<Int, Int>(name: name, version: 1, initial: { $0 })
        }
        #expect(throws: error) {
            try defineTask(TaskDefinition<Int, Checkpoint, Int, NoTaskHooks>(
                name: name, version: 1, initial: { _ in Checkpoint() },
                phase: { _, _, _ in }, abort: { _, _, _ in }))
        }
    }

    @Test func documentKindsFailBeforeInvalidVersions() {
        let error = DurableValueError.invalidIdentity(#"Document kind "nul.\u0000" contains a lone surrogate or NUL"#)
        #expect(throws: error) {
            try SessionDocToken<JSONObject>(kind: "nul.\0", version: 0,
                initial: { [:] }, checkpointWhen: { _, _, _ in false })
        }
        #expect(throws: error) {
            try SessionDocFamilyToken<JSONObject, Int>(kind: "nul.\0", version: 0,
                initial: { _ in [:] }, checkpointWhen: { _, _, _ in false })
        }
    }

    @Test(arguments: ["", " ", "\"é", "\"e\u{301}", "😀"])
    func validKindsKeepTheirScalars(_ name: String) throws {
        let task = try TaskKind<Int, Int>(name: name, version: 1, initial: { $0 })
        let document = try SessionDocToken<JSONObject>(kind: name, version: 1,
            initial: { [:] }, checkpointWhen: { _, _, _ in false })
        #expect(task.name.utf8.elementsEqual(name.utf8))
        #expect(document.definition.kind.utf8.elementsEqual(name.utf8))
    }
}
