import CoreFoundation
import Foundation
import PiSwiftAI

/// The notifications to request, or the notifications a server accepted.
public struct McpSubscriptionFilter: Sendable, Equatable {
    public var toolsListChanged: Bool?
    public var promptsListChanged: Bool?
    public var resourcesListChanged: Bool?
    public var resourceSubscriptions: [String]?

    public init(
        toolsListChanged: Bool? = nil,
        promptsListChanged: Bool? = nil,
        resourcesListChanged: Bool? = nil,
        resourceSubscriptions: [String]? = nil
    ) {
        self.toolsListChanged = toolsListChanged
        self.promptsListChanged = promptsListChanged
        self.resourcesListChanged = resourcesListChanged
        self.resourceSubscriptions = resourceSubscriptions
    }

    init(accepted value: Any?) {
        let fields = value as? [String: Any] ?? [:]
        func flag(_ name: String) -> Bool? {
            guard let number = fields[name] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue
        }
        self.init(toolsListChanged: flag("toolsListChanged"), promptsListChanged: flag("promptsListChanged"),
                  resourcesListChanged: flag("resourcesListChanged"), resourceSubscriptions: fields["resourceSubscriptions"] as? [String])
    }

    var fields: [String: Any] {
        var result: [String: Any] = [:]
        result["toolsListChanged"] = toolsListChanged
        result["promptsListChanged"] = promptsListChanged
        result["resourcesListChanged"] = resourcesListChanged
        result["resourceSubscriptions"] = resourceSubscriptions
        return result
    }
}

/// A subscription that the server acknowledged.
public struct McpSubscription: Sendable {
    public let notifications: McpSubscriptionFilter
    let completion: McpSubscriptionCompletion
    let closeSubscription: @Sendable () async -> Void

    /// Wait for the subscription to end. A connection or stream failure throws.
    public var closed: Void {
        get async throws { try await completion.wait() }
    }

    /// End this subscription and release its response stream.
    public func close() async { await closeSubscription() }
}

/// Keep the outcome for callers that start waiting after the stream ends.
final class McpSubscriptionCompletion: Sendable {
    private struct State: Sendable {
        var result: Result<Void, any Error>?
        var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    }

    private let state = LockedState(State())

    func finish(_ result: Result<Void, any Error>) {
        let waiters = state.withLock { state in
            state.result = result
            let waiters = state.waiters
            state.waiters.removeAll()
            return waiters
        }
        for waiter in waiters.values { waiter.resume(with: result) }
    }

    func wait() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = state.withLock { state -> Result<Void, any Error>? in
                    if let result = state.result { return result }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    state.waiters[id] = continuation
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
            waiter?.resume(throwing: CancellationError())
        }
    }
}

struct McpPendingSubscription: Sendable {
    static let endedBeforeAcknowledgement = McpError.protocolError(
        "MCP subscription ended before the server acknowledged it"
    )

    var acknowledgement: CheckedContinuation<McpSubscriptionFilter, any Error>?
    let completion: McpSubscriptionCompletion

    func finish(_ result: Result<Void, any Error>) {
        switch result {
        case .success: acknowledgement?.resume(throwing: Self.endedBeforeAcknowledgement)
        case .failure(let error): acknowledgement?.resume(throwing: error)
        }
        completion.finish(result)
    }
}
