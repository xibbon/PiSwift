import PiSwiftChord
import PiSwiftDurable
import Synchronization

extension CommitResult {
    var isRefused: Bool { if case .refused = self { true } else { false } }
    var refusal: (any Error & Sendable)? {
        if case .refused(stored: _, error: let error) = self { error } else { nil }
    }
}

// Direct storage tests still need a one-batch sequence. Production storage
// exposes only the batch commit API.
extension DurableStorage {
    func commitOne(_ writes: [StorageWrite], context: ChordContext) async throws -> Seq {
        let sequence = Mutex<Seq?>(nil)
        let result = try await commit([writes], receive: { _, value in sequence.withLock { $0 = value } }, context: context)
        if case .refused(stored: _, error: let refused) = result { throw refused }
        guard let value = sequence.withLock({ $0 }) else {
            throw DurableStorageError.commitSequenceDoesNotIncrease(0)
        }
        return value
    }
}
