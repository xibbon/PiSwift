import Foundation
import PiSwiftAI

private func mutationQueueKey(_ path: String) throws -> [UInt8] {
    let lexical = lexicalAbsolutePath(path)
    do throws(POSIXError) {
        return Array(try existingRealPath(lexical).utf8)
    } catch where error.code == .ENOENT || error.code == .ENOTDIR {
        return Array(lexical.utf8)
    }
}

/// Serializes write operations per file path while allowing different files
/// to be written in parallel. Each file's operations chain sequentially
/// via a `Task` dictionary.
public actor FileMutationQueue {
    public static let shared = FileMutationQueue()

    /// Each entry is (generation, task). The generation counter disambiguates tasks for cleanup.
    private var pending: [[UInt8]: (gen: UInt64, task: Task<Void, Never>)] = [:]
    private var generation: UInt64 = 0

    public func withFileLock<T: Sendable>(_ path: String, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let key = try mutationQueueKey(path)
        let previous = pending[key]?.task
        let result = LockedState<Result<T, any Error>?>(nil)

        let task = Task<Void, Never> {
            // Wait for the previous operation on this path to finish.
            _ = await previous?.value

            do {
                let value = try await operation()
                result.withLock { $0 = .success(value) }
            } catch {
                result.withLock { $0 = .failure(error) }
            }
        }

        generation &+= 1
        let gen = generation
        pending[key] = (gen, task)
        _ = await task.value

        // Clean up if this is still the latest task for this path.
        if pending[key]?.gen == gen {
            pending[key] = nil
        }

        guard let outcome = result.withLock({ $0 }) else {
            preconditionFailure("File mutation completed without a result")
        }
        return try outcome.get()
    }
}
