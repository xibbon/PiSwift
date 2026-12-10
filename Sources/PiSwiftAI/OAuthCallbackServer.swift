import Foundation

struct OAuthCallbackFailure: Error, LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

enum OAuthCallbackOrManual<Value: Sendable>: Sendable {
    case callback(Value)
    case manual(String)
}

extension URLComponents {
    /// OAuth uses HTML form query values. A raw plus is a space, but %2B is a plus.
    func oauthQueryValue(_ name: String) -> String? {
        var form = self
        form.percentEncodedQuery = percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
        guard let item = form.queryItems?.first(where: { $0.name == name }) else { return nil }
        return item.value ?? ""
    }
}

#if canImport(Network)
import Network

extension URLComponents {
    /// Keep the registered origin when the request uses an absolute URL.
    init?(oauthRequestTarget target: Substring, redirectURI: String) {
        guard !target.isEmpty, !target.utf8.contains(where: { $0 <= 0x20 || $0 == 0x7f }),
              let base = URL(string: redirectURI),
              let url = URL(string: String(target), relativeTo: base),
              let parsed = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        // Foundation also accepts an empty HTTP host, invalid IP literals, and out-of-range ports.
        if let scheme = parsed.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            guard let host = parsed.host, !host.isEmpty else { return nil }
            if host.hasPrefix("[") {
                guard host.hasSuffix("]"), IPv6Address(String(host.dropFirst().dropLast())) != nil else { return nil }
            }
            if parsed.rangeOfPort != nil {
                guard let port = parsed.port, UInt16(exactly: port) != nil else { return nil }
            }
        }
        self.init(url: base, resolvingAgainstBaseURL: false)
        percentEncodedPath = parsed.percentEncodedPath
        percentEncodedQuery = parsed.percentEncodedQuery
    }
}

public enum OAuthCallbackMode: Sendable, Equatable {
    case standard
    // pi-mono v0.99.1 uses a distinct handler for ChatGPT. It keeps waiting
    // after invalid state, code, or client_id callbacks and has no 409 rule.
    case chatGPT
}

public actor OAuthCallbackServer<Value: Sendable> {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "pi.oauth.callback")
    private let providerName: String
    private let path: String
    private let state: String?
    private let redirectHost: String
    private let mode: OAuthCallbackMode
    private let badRequestMessage: String
    private let complete: @Sendable (URLComponents, String) async throws -> Value
    private var claimed = false
    private var settled: Result<Value?, Error>?
    private var waiters: [UUID: CheckedContinuation<Value?, Error>] = [:]
    private var timeoutTask: Task<Void, Never>?
    private var removeCancellationHandler: (@Sendable () -> Void)?
    private var connections: [NWConnection] = []
    private var closed = false
    private var boundPort: UInt16?

    private init(
        listener: NWListener, providerName: String, path: String, state: String?,
        redirectHost: String, mode: OAuthCallbackMode, badRequestMessage: String,
        complete: @escaping @Sendable (URLComponents, String) async throws -> Value
    ) {
        self.listener = listener
        self.providerName = providerName
        self.path = path
        self.state = state
        self.redirectHost = redirectHost
        self.mode = mode
        self.badRequestMessage = badRequestMessage
        self.complete = complete
    }

    public static func start(
        providerName: String, host: String = "127.0.0.1", port: UInt16,
        path: String, redirectHost: String? = nil, state: String? = nil,
        mode: OAuthCallbackMode = .standard, signal: CancellationToken? = nil,
        timeoutMs: Int? = nil,
        complete: @escaping @Sendable (URLComponents) async throws -> Value
    ) async throws -> OAuthCallbackServer<Value> {
        try await start(
            providerName: providerName, host: host, port: port, path: path, redirectHost: redirectHost,
            state: state, mode: mode, signal: signal, timeoutMs: timeoutMs
        ) { components, _ in try await complete(components) }
    }

    /// Pass the registered redirect URI to exchanges that require the assigned loopback port.
    package static func start(
        providerName: String, host: String, port: UInt16, path: String,
        redirectHost: String? = nil, state: String?, mode: OAuthCallbackMode = .standard,
        signal: CancellationToken?, timeoutMs: Int?, badRequestMessage: String = "Bad request.",
        complete: @escaping @Sendable (URLComponents, String) async throws -> Value
    ) async throws -> OAuthCallbackServer<Value> {
        try Task.checkCancellation()
        if signal?.isCancelled == true { throw OAuthCallbackFailure(message: "Login cancelled") }
        let nwPort = NWEndpoint.Port(rawValue: port) ?? .any
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: nwPort)
        // A fixed port is already specified by requiredLocalEndpoint. Passing it
        // again as `on:` causes NWError 22 on macOS.
        let listener = port == 0
            ? try NWListener(using: parameters, on: nwPort)
            : try NWListener(using: parameters)
        let server = OAuthCallbackServer(
            listener: listener, providerName: providerName, path: path, state: state,
            redirectHost: redirectHost ?? host, mode: mode, badRequestMessage: badRequestMessage, complete: complete
        )
        try await server.startListener()
        if let signal {
            let remove = signal.onCancel { Task { await server.abort() } }
            await server.setCancellationHandler(remove)
        }
        if let timeoutMs {
            await server.startTimeout(milliseconds: timeoutMs)
        }
        return server
    }

    public func redirectUri() -> String {
        let host = redirectHost.contains(":") ? "[\(redirectHost)]" : redirectHost
        return "http://\(host):\(boundPort ?? 0)\(path)"
    }

    public func wait() async throws -> Value? {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if let settled {
                    continuation.resume(with: settled)
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    @discardableResult func cancel() -> Bool {
        guard !claimed, settled == nil else { return false }
        finish(.success(nil))
        return true
    }

    public func close() {
        closed = true
        finish(.failure(OAuthCallbackFailure(message: "OAuth callback server closed")))
        listener.cancel()
        for connection in connections { connection.cancel() }
        connections.removeAll()
    }

    private func abort() { finish(.failure(OAuthCallbackFailure(message: "Login cancelled"))) }
    private func listenerFailed(_ error: Error) { finish(.failure(error)) }

    private func setCancellationHandler(_ remove: @escaping @Sendable () -> Void) {
        guard settled == nil else { remove(); return }
        removeCancellationHandler = remove
    }

    private func startTimeout(milliseconds: Int) {
        guard settled == nil else { return }
        timeoutTask = Task {
            try? await Task.sleep(for: .milliseconds(milliseconds))
            if !Task.isCancelled { finish(.failure(OAuthCallbackFailure(message: "\(providerName) sign-in timed out"))) }
        }
    }

    private func finish(_ result: Result<Value?, Error>) {
        guard settled == nil else { return }
        settled = result
        timeoutTask?.cancel()
        removeCancellationHandler?()
        removeCancellationHandler = nil
        for waiter in waiters.values { waiter.resume(with: result) }
        waiters.removeAll()
    }

    private func startListener() async throws {
        let listener = self.listener
        do {
            try await withTaskCancellationHandler {
                try await waitForListener()
                try Task.checkCancellation()
            } onCancel: {
                listener.cancel()
            }
            guard let boundPort, boundPort != 0 else {
                throw OAuthCallbackFailure(message: "OAuth callback server did not bind to TCP")
            }
        } catch {
            listener.cancel()
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    private func waitForListener() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
                return
            }
            let resumed = LockedState(false)
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard let self else { return }
                    Task {
                        await self.setBoundPort()
                        if resumed.withLock({ value in if value { return false }; value = true; return true }) {
                            continuation.resume()
                        }
                    }
                case .failed(let error):
                    if resumed.withLock({ value in if value { return false }; value = true; return true }) {
                        continuation.resume(throwing: error)
                    } else {
                        Task { await self?.listenerFailed(error) }
                    }
                case .cancelled:
                    if resumed.withLock({ value in if value { return false }; value = true; return true }) {
                        continuation.resume(throwing: OAuthCallbackFailure(message: "OAuth callback server closed"))
                    }
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                Task { await self.handle(connection) }
            }
            listener.start(queue: queue)
        }
    }

    private func setBoundPort() { boundPort = listener.port?.rawValue }

    private final class ConnectionState: Sendable {
        let buffer = LockedState(Data())
    }

    func handle(_ connection: NWConnection) {
        // The listener can accept a connection before close() and deliver it to this actor later.
        guard !closed else {
            connection.cancel()
            return
        }
        connections.append(connection)
        connection.start(queue: queue)
        receive(connection, state: ConnectionState())
    }

    private func receive(_ connection: NWConnection, state: ConnectionState) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, _ in
            var requestLine: String?
            state.buffer.withLock { buffer in
                if let data { buffer.append(data) }
                if let range = buffer.range(of: Data("\r\n".utf8)) {
                    requestLine = String(data: buffer[..<range.lowerBound], encoding: .utf8) ?? ""
                }
            }
            if let requestLine {
                Task { await self?.process(requestLine, connection: connection) }
            } else if isComplete {
                connection.cancel()
            } else {
                Task { await self?.receive(connection, state: state) }
            }
        }
    }

    private func process(_ line: String, connection: NWConnection) async {
        let parts = line.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let components = URLComponents(oauthRequestTarget: parts[1], redirectURI: redirectUri()) else {
            await send(connection, status: .badRequest, html: OAuthPage.error(badRequestMessage))
            return
        }
        if components.path != path || (mode == .standard && parts[0] != "GET") {
            await send(connection, status: .notFound, html: OAuthPage.error("Callback route not found."))
            return
        }
        let parameter: (String) -> String? = { name in components.queryItems?.first { $0.name == name }?.value }
        if mode == .standard {
            if let state, parameter("state") != state {
                await send(connection, status: .badRequest, html: OAuthPage.error("State mismatch."))
                return
            }
            if claimed || settled != nil {
                await send(connection, status: .conflict, html: OAuthPage.error("This sign-in has already been handled."))
                return
            }
            if let error = components.oauthQueryValue("error"), !error.isEmpty {
                let detail = components.oauthQueryValue("error_description") ?? error
                claimed = true
                await send(connection, status: .badRequest, html: OAuthPage.error("\(providerName) authorization failed.", details: detail))
                finish(.failure(OAuthCallbackFailure(message: "\(providerName) authorization failed: \(detail)")))
                return
            }
            guard let code = parameter("code"), !code.isEmpty else {
                await send(connection, status: .badRequest, html: OAuthPage.error("Missing authorization code."))
                return
            }
            claimed = true
            do {
                let value = try await complete(components, redirectUri())
                await send(connection, status: .ok, html: OAuthPage.success("Signed in to \(providerName). You may now close this page."))
                finish(.success(value))
            } catch {
                await send(connection, status: .badGateway, html: OAuthPage.error("\(providerName) sign-in failed.", details: error.localizedDescription))
                finish(.failure(error))
            }
        } else {
            if let error = parameter("error"), !error.isEmpty {
                claimed = true
                await send(connection, status: .badRequest, html: OAuthPage.error("ChatGPT was not connected.", details: "Error: \(error)"))
                finish(.failure(OAuthCallbackFailure(message: "ChatGPT authorization failed: \(error)")))
                return
            }
            do {
                let value = try await complete(components, redirectUri())
                claimed = true
                await send(connection, status: .ok, html: OAuthPage.success("ChatGPT authentication completed. You can close this window."))
                finish(.success(value))
            } catch {
                // Upstream keeps the listener and wait alive after an invalid callback.
                await send(connection, status: .badRequest, html: OAuthPage.error(error.localizedDescription))
            }
        }
    }

    private enum Status: String {
        case ok = "200 OK"
        case badRequest = "400 Bad Request"
        case notFound = "404 Not Found"
        case conflict = "409 Conflict"
        case badGateway = "502 Bad Gateway"
    }

    private func send(_ connection: NWConnection, status: Status, html: String) async {
        let body = Data(html.utf8)
        var headerLines = [
            "HTTP/1.1 \(status.rawValue)",
            "Content-Type: text/html; charset=utf-8",
            "Content-Length: \(body.count)",
        ]
        if mode == .standard { headerLines.append("Cache-Control: no-store") }
        headerLines.append(contentsOf: ["Connection: close", "", ""])
        let header = headerLines.joined(separator: "\r\n")
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { _ in
                connection.cancel()
                continuation.resume()
            })
        }
    }
}

/// Store a result if cancellation occurs before the continuation is installed.
final class OAuthCallbackRace<Value: Sendable>: Sendable {
    private struct State {
        var result: Result<Value, Error>?
        var continuation: CheckedContinuation<Value, Error>?
        var tasks: [Task<Void, Never>] = []
    }

    private let state = LockedState(State())

    func install(_ continuation: CheckedContinuation<Value, Error>) {
        let result = state.withLock { state -> Result<Value, Error>? in
            if let result = state.result { return result }
            state.continuation = continuation
            return nil
        }
        if let result { continuation.resume(with: result) }
    }

    func add(_ task: Task<Void, Never>) {
        let cancel = state.withLock { state in
            if state.result != nil { return true }
            state.tasks.append(task)
            return false
        }
        if cancel { task.cancel() }
    }

    func finish(_ result: Result<Value, Error>) {
        let completion = state.withLock { state -> (CheckedContinuation<Value, Error>?, [Task<Void, Never>]) in
            guard state.result == nil else { return (nil, []) }
            state.result = result
            let completion = (state.continuation, state.tasks)
            state.continuation = nil
            state.tasks.removeAll()
            return completion
        }
        for task in completion.1 { task.cancel() }
        completion.0?.resume(with: result)
    }
}

/// A continuation race. The callback server and prompt can both finish first.
func waitForCallbackOrManualInput<Value: Sendable>(
    callbacks: OAuthLoginCallbacks, callback: OAuthCallbackServer<Value>?, prompt: OAuthPrompt
) async throws -> OAuthCallbackOrManual<Value> {
    try await waitForCallbackOrManualInput(callback: callback) {
        if let manual = callbacks.onManualCodeInput { return try await manual() ?? "" }
        return try await callbacks.onPrompt(prompt)
    }
}

func waitForCallbackOrManualInput<Value: Sendable>(
    callback: OAuthCallbackServer<Value>?,
    manualInput: @escaping @Sendable () async throws -> String
) async throws -> OAuthCallbackOrManual<Value> {
    try Task.checkCancellation()
    guard let callback else {
        return .manual(try await manualInput())
    }
    let race = OAuthCallbackRace<OAuthCallbackOrManual<Value>>()
    let manualFailure = LockedState<String?>(nil)
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            race.install(continuation)
            race.add(Task {
                do {
                    try Task.checkCancellation()
                    let input = try await manualInput()
                    if await callback.cancel() { race.finish(.success(.manual(input))) }
                } catch {
                    manualFailure.withLock { $0 = error.localizedDescription }
                    if await callback.cancel() { race.finish(.failure(error)) }
                }
            })
            race.add(Task {
                do {
                    if let value = try await callback.wait() {
                        if let message = manualFailure.withLock({ $0 }) {
                            race.finish(.failure(OAuthCallbackFailure(message: message)))
                        } else {
                            race.finish(.success(.callback(value)))
                        }
                    }
                } catch {
                    race.finish(.failure(error))
                }
            })
        }
    } onCancel: {
        race.finish(.failure(CancellationError()))
    }
}
#endif
