import Testing
import PiSwiftAI
import PiSwiftChord
@testable import PiSwiftDurable

private enum DV1Refusal: Error, Sendable { case rejected }
private struct DV1TaskResult: Codable, Sendable { let states: [SignalState<JSONValue>] }

@Suite struct DV1PublicShapeTests {
    // v1.7.0 types.ts:1355–1361; storage-conformance.ts tagged outcomes.
    @Test func commitResultCasesAndBridge() {
        let stored: CommitResult = .stored(2)
        let refused: CommitResult = .refused(stored: 1, error: DV1Refusal.rejected)
        #expect(stored.stored == 2)
        #expect(refused.stored == 1)
        if case .stored(2) = stored {} else { Issue.record("Expected stored case") }
        if case .refused(stored: 1, error: DV1Refusal.rejected) = refused {} else { Issue.record("Expected refused case") }
        let oldStored = CommitResult(stored: 2, refused: nil)
        let oldRefused = CommitResult(stored: 1, refused: DV1Refusal.rejected)
        if case .stored(2) = oldStored {} else { Issue.record("Stored bridge changed case") }
        if case .refused(stored: 1, error: DV1Refusal.rejected) = oldRefused {} else { Issue.record("Refused bridge changed case") }
    }

    // v1.7.0 signals.ts:231–249 and harness-signals.test.ts:144, 177, 207, 226, 242, 465, 578.
    @Test func signalStateTaggedEncodingAndOldResultDecode() throws {
        let value: SignalState<JSONValue> = .value(["text": "yes"])
        let expired: SignalState<JSONValue> = .expired
        #expect(try JSONValue(encoding: value) == ["kind": "value", "value": ["text": "yes"]])
        #expect(try JSONValue(encoding: expired) == ["kind": "expired"])
        for json: JSONValue in [["kind": "value", "value": ["text": "yes"]], ["value": ["text": "yes"]]] {
            guard case .value(let decoded) = try json.decode(SignalState<JSONValue>.self) else {
                Issue.record("Expected signal value"); continue
            }
            #expect(decoded == ["text": "yes"])
        }
        for json: JSONValue in [["kind": "expired"], ["expired": true]] {
            guard case .expired = try json.decode(SignalState<JSONValue>.self) else {
                Issue.record("Expected expired signal"); continue
            }
        }
        let oldTaskResult: JSONValue = ["states": [["value": ["text": "yes"]], ["expired": true]]]
        let loaded = try oldTaskResult.decode(DV1TaskResult.self)
        #expect(loaded.states.count == 2)
        if case .value(let first) = loaded.states[0] { #expect(first == ["text": "yes"]) }
        else { Issue.record("Old task result lost its signal value") }
        if case .expired = loaded.states[1] {} else { Issue.record("Old task result lost expiry") }
    }

    // v1.7.0 harness/usage.ts:43–56: image output adds; the existing cost flag survives.
    @Test func usageDocumentRoundTripAndAccumulation() throws {
        let providerJSON: JSONValue = ["models": ["p/m": [
            "input": 1, "output": 2, "cacheRead": 0, "cacheWrite": 0,
            "imageOutput": 1, "totalTokens": 3,
            "cost": ["input": 0, "output": 1, "cacheRead": 0, "cacheWrite": 0,
                     "total": 1, "totalFromProvider": true]
        ]], "tools": [:]]
        var state = try providerJSON.decode(UsageState.self)
        #expect(state.models["p/m"]?.imageOutput == 1)
        #expect(state.models["p/m"]?.cost.totalFromProvider == true)
        addUsageState(sum: &state, state: UsageState(models: ["p/m": Usage(
            input: 4, output: 5, cacheRead: 0, cacheWrite: 0, imageOutput: 3,
            totalTokens: 9, cost: UsageCost(output: 2, total: 2, totalFromProvider: false))]))
        #expect(state.models["p/m"]?.imageOutput == 4)
        #expect(state.models["p/m"]?.cost.totalFromProvider == true)
        let written = try JSONValue(encoding: state)
        #expect(written["models"]?["p/m"]?["imageOutput"] == 4)
        #expect(written["models"]?["p/m"]?["cost"]?["totalFromProvider"] == true)
        let reopened = try written.decode(UsageState.self)
        #expect(reopened.models["p/m"]?.imageOutput == 4)
        #expect(reopened.models["p/m"]?.cost.totalFromProvider == true)
    }
}
