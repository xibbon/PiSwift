import Foundation
import Synchronization
import PiSwiftChord
import PiSwiftDurable

/// Error reports from concurrent handlers.
public final class HarnessReports: Sendable {
    private struct Report: Sendable { let error: any Error; let info: ReportInfo? }
    private let state = Mutex<[Report]>([])
    /// Creates an empty collection of concurrent handler reports.
    public init() {}
    /// The error reports recorded so far.
    public var values: [any Error] { state.withLock { $0.map(\.error) } }
    /// The number of values currently recorded.
    public var count: Int { state.withLock { $0.count } }
    /// Records one error report for later test inspection.
    public func append(_ error: any Error) { state.withLock { $0.append(Report(error: error, info: nil)) } }
    /// Records the tagged report and its original error.
    public func appendReport(_ report: PiSwiftDurable.Report) {
        state.withLock { $0.append(Report(error: report.error, info: report.info)) }
    }
    /// The typed information supplied with reports, in delivery order.
    public var infos: [ReportInfo] { state.withLock { $0.compactMap(\.info) } }
    /// Records the original error and its typed information together.
    public func append(_ error: any Error, _ info: ReportInfo) { state.withLock { $0.append(Report(error: error, info: info)) } }
}
/// An opened test harness with its registry and captured error reports.
public struct OpenHarnessResult: Sendable {
    /// The opened harness returned by test setup.
    public let harness: Harness
    /// The installed extension and task definitions used by this harness.
    public let registry: Registry
    /// Errors captured from concurrent test handlers.
    public let reports: HarnessReports
}
/// Opens a test harness with fake models and captured error reports.
public func openHarness(storage: any DurableStorage = MemoryStorage(), registry: Registry = Registry(),
                        settings: HarnessSettingsProvider? = nil,
                        clock: any DurableClock = SystemDurableClock(),
                        context: ChordContext = .background) async throws -> OpenHarnessResult {
    let reports = HarnessReports()
    let harness = try await Harness.open(storage: storage,
        options: HarnessOptions(models: FakeDurableModels(), registry: registry, settings: settings,
                                clock: clock, onReport: { reports.append($0, $1) }), context: context)
    return OpenHarnessResult(harness: harness, registry: registry, reports: reports)
}
/// Installs application tasks and opens a test harness with fake models.
public func openTasks(storage: any DurableStorage = MemoryStorage(), tasks: [AnyTaskDefinition],
                      registry: Registry = Registry(), now: (@Sendable () -> Int64)? = nil,
                      settings: HarnessSettingsProvider? = nil,
                      clock: any DurableClock = SystemDurableClock(),
                      context: ChordContext = .background) async throws -> OpenHarnessResult {
    if !tasks.isEmpty { try registry.install(Extension(name: "tasks", tasks: tasks)) }
    let reports = HarnessReports()
    let harness = try await Harness.open(storage: storage,
        options: HarnessOptions(models: FakeDurableModels(), registry: registry, settings: settings,
                                clock: clock, now: now, onReport: { reports.append($0, $1) }), context: context)
    return OpenHarnessResult(harness: harness, registry: registry, reports: reports)
}
/// Creates a completed terminal task state with a JSON-encoded result.
public func completed<Result: Codable & Sendable>(_ result: Result) throws -> TaskState {
    .terminal(outcome: .completed(result: try JSONValue(encoding: result)))
}
/// Creates an aborted terminal task state with the supplied reason.
public func abortedWith(_ reason: String) -> TaskState { .terminal(outcome: .aborted(reason: reason)) }
/// A test condition did not complete before its deadline.
public struct TestDeadlineError: Error, Sendable, CustomStringConvertible {
    public let description: String

    /// Creates the error for an expired test condition deadline.
    public init() { description = "Test deadline expired" }

    fileprivate init(waits: [String]) {
        description = waits.isEmpty ? "Test deadline expired" :
            "waits under way when the case failed:\n" + waits.joined(separator: "\n")
    }
}

private final class PendingWaits: Sendable {
    @TaskLocal static var current: PendingWaits?
    private let waits = Mutex<[UUID: String]>([:])
    let finished = Mutex(false)

    func register(_ name: String) -> UUID {
        let id = UUID()
        waits.withLock { $0[id] = name }
        return id
    }

    func remove(_ id: UUID) { _ = waits.withLock { $0.removeValue(forKey: id) } }
    var snapshot: [String] { waits.withLock { $0.values.sorted() } }
}

/// Run one case with a deadline. Report the waits before cancellation can remove them.
package func withDurableHangGuard(
    waitForDeadline: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(120)) },
    report: @escaping @Sendable (TestDeadlineError) -> Void,
    operation: @escaping @Sendable () async throws -> Void
) async throws {
    let waits = PendingWaits()
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
            try await PendingWaits.$current.withValue(waits) {
                do { try await operation() }
                catch {
                    let pending = waits.snapshot
                    if !Task.isCancelled && !pending.isEmpty {
                        report(TestDeadlineError(waits: pending))
                    }
                    throw error
                }
            }
        }
        group.addTask {
            try await waitForDeadline()
            let error = TestDeadlineError(waits: waits.snapshot)
            report(error)
            throw error
        }
        defer {
            group.cancelAll()
            waits.finished.withLock { $0 = true }
        }
        try await group.next()
    }
}
/// Recheck until the condition is true or the deadline expires. No fixed delay controls correctness.
public func eventually(timeout: Duration = .seconds(5),
                       fileID: String = #fileID, line: Int = #line,
                       _ check: @escaping @Sendable () async throws -> Bool) async throws {
    try await pollCondition(timeout: timeout, name: "eventually (\(fileID):\(line))", check)
}

/// Keep the original function type for clients that store a reference to eventually(timeout:_:).
@_disfavoredOverload
public func eventually(timeout: Duration = .seconds(5),
                       _ check: @escaping @Sendable () async throws -> Bool) async throws {
    try await pollCondition(timeout: timeout, name: "eventually (function reference)", check)
}

/// A harness poll uses the case deadline when present. Other callers keep the five-second bound.
package func pollHarnessCondition(fileID: String, line: Int,
                                  _ check: @Sendable () async throws -> Bool) async throws {
    let timeout: Duration? = PendingWaits.current == nil ? .seconds(5) : nil
    try await pollCondition(timeout: timeout, name: "harnessEventually (\(fileID):\(line))", check)
}

private func pollCondition(timeout: Duration?, name: String,
                           _ check: @Sendable () async throws -> Bool) async throws {
    let deadline = timeout.map { ContinuousClock.now.advanced(by: $0) }
    let waits = PendingWaits.current
    let id = waits?.register(name)
    defer { if let id { waits?.remove(id) } }
    while true {
        try Task.checkCancellation()
        if waits?.finished.withLock({ $0 }) == true { throw CancellationError() }
        if try await check() { return }
        if let deadline, ContinuousClock.now >= deadline {
            throw TestDeadlineError(waits: waits?.snapshot ?? [name])
        }
        await Task.yield()
    }
}
/// An observer of completion, including a failed operation.
public final class SettledObserver<Value: Sendable>: Sendable {
    private struct State {
        var result: Result<Value, any Error>?
        var waiters: [CheckedContinuation<Result<Value, any Error>, Never>] = []
    }
    private let state = Mutex(State())
    /// Starts the operation and records either its value or error.
    public init(_ operation: @escaping @Sendable () async throws -> Value) {
        Task { [self] in
            let result: Result<Value, any Error>
            do { result = .success(try await operation()) } catch { result = .failure(error) }
            let waiters = state.withLock { state in
                state.result = result
                let waiters = state.waiters
                state.waiters.removeAll()
                return waiters
            }
            for waiter in waiters { waiter.resume(returning: result) }
        }
    }
    /// Whether the observed operation has completed, including failure.
    public var isSettled: Bool { state.withLock { $0.result != nil } }
    /// The completed operation result, including failure when present.
    public var result: Result<Value, any Error>? { state.withLock { $0.result } }
    /// Wait for the same operation observed by `isSettled`, without polling.
    public func waitForSettlement() async -> Result<Value, any Error> {
        await withCheckedContinuation { continuation in
            let ready: Result<Value, any Error>? = state.withLock { state in
                if let result = state.result { return result }
                state.waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}
/// Starts a test operation and returns an observer of its completion.
public func settled<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value) -> SettledObserver<Value> {
    SettledObserver(operation)
}
/// Registry reader with a count of active subscriptions.
public final class CountingRegistryReader: RegistryReader, Sendable {
    private let registry: any RegistryReader
    private let count = Mutex(0)
    /// Wraps a registry reader with an active-listener counter.
    public init(_ registry: any RegistryReader) { self.registry = registry }
    /// The number of registry listeners that have not been removed.
    public var subscriptionCount: Int { count.withLock { $0 } }
    /// Returns the current immutable registry snapshot.
    public func snapshot() -> RegistrySnapshot { registry.snapshot() }
    /// Adds a registry-publication listener, counts it, and returns an idempotent removal closure.
    public func subscribe(_ listener: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        count.withLock { $0 += 1 }
        let remove = registry.subscribe(listener)
        let active = Mutex(true)
        return { [self] in
            let shouldRemove = active.withLock { value in let wasActive = value; value = false; return wasActive }
            if shouldRemove { count.withLock { $0 -= 1 }; remove() }
        }
    }
}
/// Wraps a registry reader and counts its active subscriptions.
public func countingReader(_ registry: any RegistryReader) -> CountingRegistryReader { CountingRegistryReader(registry) }
