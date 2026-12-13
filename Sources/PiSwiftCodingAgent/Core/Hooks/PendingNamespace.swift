import Foundation
import PiSwiftAI

/// A namespace whose tools are still coming. All readers share the same result.
public struct PendingNamespace: Sendable {
    public let namespace: ToolNamespace
    /// Completes after tool registration or throws the connection error.
    public let ready: Task<Void, any Error>
    let completion: NamespaceCompletion
    let owner: UUID
}

/// A task has no synchronous result query. Keep its outcome for discovery and
/// let each script stop observing it without cancelling the shared task.
final class NamespaceCompletion: Sendable {
    private struct State: Sendable {
        var result: Result<Void, any Error>?
        var observers: [UUID: AsyncStream<Void>.Continuation] = [:]
    }
    private let state = LockedState(State())

    var result: Result<Void, any Error>? { state.withLock { $0.result } }

    func observe(_ id: UUID, _ observer: AsyncStream<Void>.Continuation) {
        let settled = state.withLock { state in
            if state.result != nil { return true }
            state.observers[id] = observer
            return false
        }
        if settled { observer.yield() }
    }

    func remove(_ id: UUID) {
        state.withLock { $0.observers.removeValue(forKey: id) }
    }

    func settle(_ result: Result<Void, any Error>) {
        let observers = state.withLock { state in
            state.result = result
            defer { state.observers.removeAll() }
            return state.observers.values
        }
        for observer in observers { observer.yield() }
    }
}

/// One ordered map per extension load. Replacement keeps the first position.
final class PendingNamespaceRegistry: Sendable {
    private let entries = LockedState<[PendingNamespace]>([])

    func snapshot() -> [PendingNamespace] { entries.withLock { $0 } }

    func remove(owner: UUID) {
        entries.withLock { $0.removeAll { $0.owner == owner } }
    }

    func register(_ namespace: ToolNamespace, ready: Task<Void, any Error>, owner: UUID) {
        let completion = NamespaceCompletion()
        entries.withLock { entries in
            let shared = Task { [weak self] in
                let result = await ready.result
                self?.entries.withLock { $0.removeAll { $0.completion === completion } }
                completion.settle(result)
                try result.get()
            }
            let entry = PendingNamespace(namespace: namespace, ready: shared, completion: completion, owner: owner)
            if let index = entries.firstIndex(where: { $0.namespace.name.utf8.elementsEqual(namespace.name.utf8) }) {
                entries[index] = entry
            } else {
                entries.append(entry)
            }
        }
    }
}
