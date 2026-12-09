import Foundation
import PiSwiftAI
import PiSwiftMCP

public enum McpConnectionState: String, Sendable {
    case connecting, connected, disconnected, needsAuth = "needs-auth", failed, closed
}

public enum McpRuntimeError: Error, LocalizedError, Sendable {
    case invalidConfig(String)
    case connectionFailed(String)
    case signedOut(String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfig(let text), .connectionFailed(let text), .signedOut(let text): text
        }
    }
}

public typealias McpTransportFactory = @Sendable (
    _ entry: McpServerEntry, _ cwd: URL, _ authProvider: (any McpAuthProvider)?
) throws -> any McpTransport

struct McpRuntimeClock: Sendable {
    let now: @Sendable () -> Duration
    let sleep: @Sendable (Duration) async throws -> Void

    static let continuous: Self = {
        let start = ContinuousClock.now
        return Self(now: { start.duration(to: .now) }, sleep: { try await Task.sleep(for: $0) })
    }()
}

private func resolveMcpSecret(_ value: String, context: String) throws -> String {
    do { return try resolveConfigValueOrThrow(value, description: context) }
    catch { throw McpRuntimeError.invalidConfig(error.localizedDescription) }
}

func resolvedMcpOAuthSettings(_ entry: McpServerEntry) throws -> McpOAuthConfig {
    var settings = entry.config.oauth ?? McpOAuthConfig()
    if let secret = settings.clientSecret {
        settings.clientSecret = try resolveMcpSecret(secret, context: "MCP server \"\(entry.name)\" oauth.clientSecret")
    }
    return settings
}

private func expandMcpHome(_ value: String) -> String {
    if value == "~" { return NSHomeDirectory() }
    if value.hasPrefix("~/") { return NSHomeDirectory() + String(value.dropFirst()) }
    return value
}

public func createDefaultMcpTransport(entry: McpServerEntry, cwd: URL,
                                      authProvider: (any McpAuthProvider)?) throws -> any McpTransport {
    let config = entry.config
    if let rawURL = config.url, config.isHTTP, let url = URL(string: rawURL) {
        var headers: [String: String] = [:]
        for (name, value) in config.headers ?? [:] {
            headers[name] = try resolveMcpSecret(value, context: "MCP server \"\(entry.name)\" header \"\(name)\"")
        }
        return StreamableHTTPTransport(url: url, headers: headers, authProvider: authProvider)
    }
    guard let command = config.command, config.isStdio else {
        throw McpRuntimeError.invalidConfig("MCP server \"\(entry.name)\" needs a command or URL")
    }
    #if os(iOS)
    throw McpRuntimeError.invalidConfig("MCP server \"\(entry.name)\": stdio transport is unavailable on iOS")
    #else
    var environment: [String: String] = [:]
    for (name, value) in config.env ?? [:] {
        environment[name] = try resolveMcpSecret(value, context: "MCP server \"\(entry.name)\" env \"\(name)\"")
    }
    let directory = URL(fileURLWithPath: expandMcpHome(config.cwd ?? "."), relativeTo: cwd).standardizedFileURL
    return StdioTransport(command: expandMcpHome(command), args: (config.args ?? []).map(expandMcpHome),
                          env: environment, cwd: directory.path)
    #endif
}

private struct McpProviderAuth: McpAuthProvider {
    let provider: String
    let providerToken: (@Sendable (String) async -> String?)?

    func token() async throws -> String? { await providerToken?(provider) }
    func onUnauthorized(challenge: String?, serverURL: URL, rejectedToken: String?) async throws {
        // The bearer provider has no MCP refresh flow. End the request on the challenge.
        throw McpOAuthError.authorizationRequired
    }
}

public actor McpServerConnection {
    public nonisolated let entry: McpServerEntry
    public nonisolated let cwd: URL
    public nonisolated let timeoutMs: Int
    public nonisolated var name: String { entry.name }
    private let transportFactory: McpTransportFactory
    private let clientMetadataDocumentURL: URL?
    private let credentials: McpOAuthCredentialStore
    private let log: McpServerLog?
    private let onTools: (@Sendable (McpServerConnection) async -> Void)?
    private let onChange: (@Sendable (McpServerConnection) async -> Void)?
    private(set) var client: McpClient?
    private var inFlightRequests: [ObjectIdentifier: Int] = [:]
    private var retiredClients: [ObjectIdentifier: McpClient] = [:]
    private var transport: (any McpTransport)?
    private var opening: Task<McpClient, any Error>?
    private var connectingClient: McpClient?
    private var closedDuringSetup = false
    private var closingConnectingClient: Task<Void, Never>?
    private var closed = false
    private var stderrTail: String?
    private var watch: Task<Void, Never>?
    private var clock = McpRuntimeClock.continuous
    private var authProvider: (any McpAuthProvider)?
    private let providerToken: (@Sendable (String) async -> String?)?

    public private(set) var state: McpConnectionState = .connecting
    public private(set) var error: String?
    public private(set) var tools: [McpTool] = []
    public private(set) var hasResources = false
    /// Resource lists are fetched on demand and are no longer cached.
    @available(*, deprecated, message: "Use hasResources or allResources() instead. This cache is always empty.")
    public var resources: [McpResource] { [] }
    @available(*, deprecated, message: "Use hasResources or allResourceTemplates() instead. This cache is always empty.")
    public var resourceTemplates: [McpResourceTemplate] { [] }
    public private(set) var instructions: String?
    public private(set) var challenge: McpOAuthChallenge?

    public init(entry: McpServerEntry, cwd: URL, createTransport: @escaping McpTransportFactory = createDefaultMcpTransport,
                credentials: McpOAuthCredentialStore, log: McpServerLog? = nil,
                clientMetadataDocumentURL: URL? = nil,
                providerToken: (@Sendable (String) async -> String?)? = nil,
                onTools: (@Sendable (McpServerConnection) async -> Void)? = nil,
                onChange: (@Sendable (McpServerConnection) async -> Void)? = nil) {
        self.entry = entry
        self.cwd = cwd
        self.timeoutMs = Int(entry.config.timeoutSeconds * 1000)
        self.transportFactory = createTransport
        self.clientMetadataDocumentURL = clientMetadataDocumentURL
        self.credentials = credentials
        self.providerToken = providerToken
        self.log = log
        self.onTools = onTools
        self.onChange = onChange
    }

    public var oauthURL: URL? {
        guard entry.config.auth == nil, let raw = entry.config.url,
              !(entry.config.headers ?? [:]).keys.contains(where: { $0.caseInsensitiveCompare("authorization") == .orderedSame }) else { return nil }
        return URL(string: raw)
    }

    func setClock(_ clock: McpRuntimeClock) {
        self.clock = clock
    }

    /// Resolve the client secret on each call, with the same expansion as connections.
    public nonisolated func oauthSettings() throws -> McpOAuthConfig {
        try resolvedMcpOAuthSettings(entry)
    }

    /// Call after successful sign-in, before reconnecting. A failed sign-in keeps its challenge.
    public func clearOAuthChallenge() async {
        challenge = nil
        await changed()
    }

    private var signInRequiredMessage: String {
        let command = entry.config.auth.map { "/login \($0.provider)" } ?? "/mcp"
        return "MCP server \"\(entry.name)\" requires sign-in. Run \(command) to sign in."
    }

    private func needsSignIn(_ error: any Error) -> Bool {
        if case McpOAuthError.authorizationRequired = error { return true }
        return authProvider != nil && error is McpAuthRequiredError
    }

    private func changed() async { await onChange?(self) }

    public func connect() async throws {
        _ = try await getClient()
    }

    private func getClient() async throws -> McpClient {
        if closed { throw McpRuntimeError.connectionFailed("MCP server \"\(entry.name)\" is shut down") }
        while let client {
            let connected = await client.isConnected()
            if closed { throw McpRuntimeError.connectionFailed("MCP server \"\(entry.name)\" is shut down") }
            guard self.client === client else { continue }
            if connected { return client }
            detachClient()
        }
        if let opening { return try await opening.value }
        let task = Task {
            defer { opening = nil }
            return try await open()
        }
        opening = task
        return try await task.value
    }

    private func open() async throws -> McpClient {
        guard !closed else { throw await connectFailed(McpRuntimeError.connectionFailed("shut down while connecting")) }
        state = .connecting
        await changed()
        let httpDelays: [Duration] = entry.config.url == nil ? [] : [.milliseconds(250), .seconds(1)]
        var httpRetries = 0
        var stdioRejection: McpInitializeRejectedError?
        while true {
            stderrTail = nil
            let mode = stdioRejection == nil ? (entry.config.protocolMode ?? .auto) : .stateless20260728
            let budget = stdioRejection == nil ? timeoutMs : min(10_000, timeoutMs)
            do { return try await connectOnce(mode: mode, openingTimeoutMs: budget) }
            catch {
                if !closed, stdioRejection == nil, entry.config.protocolMode == nil, entry.config.url == nil,
                   let rejected = error as? McpInitializeRejectedError, !isMcpTimeout(rejected.discoverError) {
                    stdioRejection = rejected
                    continue
                }
                let reported = stdioRejection as (any Error)? ?? error
                guard !closed, httpRetries < httpDelays.count, isTransient(error) else {
                    throw await connectFailed(reported)
                }
                let delay = httpDelays[httpRetries]
                httpRetries += 1
                try? await clock.sleep(delay)
                if closed { throw await connectFailed(reported) }
            }
        }
    }

    private func connectFailed(_ error: any Error) async -> McpRuntimeError {
        if needsSignIn(error), !closed {
            state = .needsAuth
            self.error = nil
            await changed()
            return .connectionFailed(signInRequiredMessage)
        }
        state = closed ? .closed : .failed
        let message = (error as? McpHTTPError)?.message ?? error.localizedDescription
        let tail = stderrTail.map { "\n\($0)" } ?? ""
        let detail = message + tail
        self.error = detail
        await changed()
        return .connectionFailed("MCP server \"\(entry.name)\" failed to connect: \(detail)")
    }

    private func closeConnectingClient() async {
        guard let connectingClient else { return }
        let closing: Task<Void, Never>
        if let current = closingConnectingClient { closing = current }
        else {
            closing = Task { await connectingClient.close() }
            closingConnectingClient = closing
        }
        await closing.value
    }

    private func connectOnce(mode: McpProtocolMode, openingTimeoutMs: Int) async throws -> McpClient {
        guard !closed else { throw McpRuntimeError.connectionFailed("shut down while connecting") }
        let identifier = UUID()
        let root = McpRoot(uri: cwd.absoluteString, name: cwd.lastPathComponent)
        let newClient = McpClient(connectionID: identifier, requestTimeoutMs: timeoutMs,
            serverNotificationHandler: { [weak self] method, parameters in
                guard let self else { return }
                await self.notification(method, parameters: parameters, clientID: identifier)
            }, connectionClosedHandler: { [weak self] in
                guard let self else { return }
                await self.didClose(clientID: identifier)
            }, roots: [root], clientInfo: McpImplementation(name: "pi", version: VERSION),
            protocolMode: mode, logLevel: log == nil ? nil : .info, connectTimeoutMs: openingTimeoutMs)
        connectingClient = newClient
        closedDuringSetup = false
        defer {
            connectingClient = nil
            closingConnectingClient = nil
        }
        var newTransport: (any McpTransport)?
        do {
            let auth: (any McpAuthProvider)?
            if let url = oauthURL {
                auth = McpServerAuthProvider(name: entry.name, serverURL: url, credentials: credentials,
                    settings: { [entry] in try resolvedMcpOAuthSettings(entry) },
                    clientMetadataDocumentURL: clientMetadataDocumentURL)
            } else if let provider = entry.config.auth?.provider {
                auth = McpProviderAuth(provider: provider, providerToken: providerToken)
            } else { auth = nil }
            authProvider = auth
            newTransport = try transportFactory(entry, cwd, auth)
            try await newClient.connect(transport: newTransport!)
            let hasTools = await newClient.supportsServerCapability("tools")
            let resourceCapability = await newClient.supportsServerCapability("resources")
            let listedTools = hasTools ? try await newClient.listAllTools() : []
            let serverInstructions = await newClient.serverInstructions()?.trimmingCharacters(in: .whitespacesAndNewlines)
            let stateless = await newClient.negotiatedProtocolVersion() == STATELESS_PROTOCOL_VERSION
            let capabilities = await newClient.advertisedServerCapabilities()?.value as? [String: Any]
            let toolCapabilities = capabilities?["tools"] as? [String: Any]
            let followChanges = stateless && toolCapabilities?["listChanged"] as? Bool == true
            let connected = await newClient.isConnected()
            // Do not suspend between this check, client publication, and the state change.
            if closed { throw McpRuntimeError.connectionFailed("shut down while connecting") }
            if !connected || closedDuringSetup { throw McpRuntimeError.connectionFailed("connection closed during setup") }
            client = newClient
            transport = newTransport
            tools = listedTools
            hasResources = resourceCapability
            instructions = serverInstructions?.isEmpty == false ? serverInstructions : nil
            state = .connected
            self.error = nil
            await onTools?(self)
            await changed()
            if followChanges, isCurrent(newClient) {
                watch = Task { await watchToolChanges(newClient) }
            }
            return newClient
        } catch {
            if let oauth = authProvider as? McpServerAuthProvider { challenge = await oauth.challenge }
            await closeConnectingClient()
            stderrTail = await lastStderr(newTransport)
            throw error
        }
    }

    private func notification(_ method: String, parameters: AnyCodable?, clientID: UUID) async {
        if method == "notifications/message", let log {
            await log.write(server: entry.name, params: parameters ?? AnyCodable(NSNull()))
        } else if method == "notifications/tools/list_changed" {
            // The client awaits notification handlers on its receive loop. A list request
            // must run in a separate task so that loop can receive its response.
            guard let client, client.connectionID == clientID else { return }
            Task { await refreshTools(for: client) }
        }
    }

    private func didClose(clientID: UUID) async {
        if connectingClient?.connectionID == clientID { closedDuringSetup = true }
        guard client?.connectionID == clientID, !closed else { return }
        let tail = await lastStderr(transport)
        guard client?.connectionID == clientID, !closed else { return }
        detachClient()
        state = .disconnected
        error = tail.map { "Connection closed\n\($0)" } ?? "Connection closed"
        await changed()
    }

    private func isCurrent(_ candidate: McpClient) -> Bool {
        !closed && state == .connected && client === candidate
    }

    private func watchToolChanges(_ client: McpClient) async {
        let delays: [Duration] = [.seconds(1), .seconds(5), .seconds(30)]
        var ends = 0
        while await client.isConnected(), isCurrent(client), !Task.isCancelled {
            let openedAt = clock.now()
            do {
                let subscription = try await client.listen(.init(toolsListChanged: true))
                guard subscription.notifications.toolsListChanged == true, isCurrent(client), !Task.isCancelled else {
                    await subscription.close()
                    return
                }
                if ends > 0 { Task { await refreshTools(for: client) } }
                // Task cancellation wakes the wait. Close its dispatch even if the
                // old client must stay alive to finish other in-flight calls.
                _ = try? await subscription.closed
                await subscription.close()
            } catch {
                // An open failure counts as a stream end.
            }
            ends = clock.now() - openedAt > .seconds(30) ? 1 : ends + 1
            guard isCurrent(client), !Task.isCancelled, ends <= delays.count else { return }
            do { try await clock.sleep(delays[ends - 1]) }
            catch { return }
        }
    }

    private func detachClient() {
        watch?.cancel()
        watch = nil
        client = nil
        transport = nil
    }

    func refreshTools(for client: McpClient,
                      list: @Sendable (McpClient) async throws -> [McpTool] = { try await $0.listAllTools() }) async {
        guard isCurrent(client) else { return }
        do {
            let latest = try await list(client)
            guard isCurrent(client) else { return }
            tools = latest
            await onTools?(self)
        } catch {
            guard isCurrent(client) else { return }
            self.error = "Failed to refresh tools: \(error.localizedDescription)"
        }
        await changed()
    }

    private func acquireClientForRequest() async throws -> McpClient {
        while true {
            let current = try await getClient()
            // A request can retire the client while getClient() is suspended.
            guard client === current else { continue }
            inFlightRequests[ObjectIdentifier(current), default: 0] += 1
            return current
        }
    }

    private func finishRequest(on current: McpClient, expired: Bool = false) async {
        let id = ObjectIdentifier(current)
        if expired, client === current {
            detachClient()
            retiredClients[id] = current
        }
        inFlightRequests[id, default: 0] -= 1
        guard inFlightRequests[id] == 0 else { return }
        inFlightRequests[id] = nil
        if let retired = retiredClients.removeValue(forKey: id) {
            await retired.close()
        }
    }

    private func withClient<T: Sendable>(readOnly: Bool = false,
        _ body: @Sendable (McpClient) async throws -> T) async throws -> T {
        for attempt in 0..<2 {
            let current = try await acquireClientForRequest()
            do {
                let result = try await body(current)
                await finishRequest(on: current)
                return result
            } catch {
                await finishRequest(on: current, expired: error is McpSessionExpiredError)
                if error is McpSessionExpiredError, attempt == 0 {
                    continue
                }
                if readOnly, attempt == 0, isTransient(error) {
                    try await Task.sleep(nanoseconds: 250_000_000)
                    continue
                }
                if needsSignIn(error) {
                    // Keep the challenge of this request (for example an insufficient-scope 403), so the
                    // next sign-in asks for the union of scopes (tag runtime.ts:209 stores each challenge).
                    if let oauth = authProvider as? McpServerAuthProvider { challenge = await oauth.challenge }
                    if client === current { detachClient(); await current.close() }
                    state = .needsAuth
                    self.error = nil
                    await changed()
                    throw McpRuntimeError.connectionFailed(signInRequiredMessage)
                }
                throw error
            }
        }
        throw McpRuntimeError.connectionFailed("MCP request failed")
    }

    public func callTool(name: String, arguments: [String: AnyCodable], signal: CancellationToken? = nil,
                         timeoutMs: Int? = nil, onProgress: McpProgressHandler? = nil) async throws -> McpToolResult {
        try await withClient { try await $0.callTool(name: name, arguments: arguments, signal: signal,
                                                      timeoutMs: timeoutMs, onProgress: onProgress) }
    }

    public func resourcesPage(cursor: String? = nil) async throws -> (resources: [McpResource], nextCursor: String?) {
        try await withClient(readOnly: true) { try await $0.listResources(cursor: cursor) }
    }
    public func resourceTemplatesPage(cursor: String? = nil) async throws -> (resourceTemplates: [McpResourceTemplate], nextCursor: String?) {
        do { return try await withClient(readOnly: true) { try await $0.listResourceTemplates(cursor: cursor) } }
        catch McpError.rpcError(let code, _) where code == -32601 { return ([], nil) }
        catch let error as McpRPCResponseError where error.code == -32601 { return ([], nil) }
    }
    public func allResources() async throws -> [McpResource] { try await withClient(readOnly: true) { try await $0.listAllResources() } }
    public func allResourceTemplates() async throws -> [McpResourceTemplate] {
        do { return try await withClient(readOnly: true) { try await $0.listAllResourceTemplates() } }
        catch McpError.rpcError(let code, _) where code == -32601 { return [] }
        catch let error as McpRPCResponseError where error.code == -32601 { return [] }
    }
    public func readResource(_ uri: String, signal: CancellationToken? = nil) async throws -> [McpResourceContent] {
        try await withClient(readOnly: true) { try await $0.readResource(uri: uri, signal: signal) }
    }

    public func reconnect() async throws {
        if let opening { _ = try? await opening.value }
        if let client { detachClient(); await client.close() }
        _ = try await getClient()
    }

    public func signOut() async {
        if let opening { _ = try? await opening.value }
        if let client { detachClient(); await client.close() }
        if !closed { state = .needsAuth; await changed() }
    }

    /// Return after all server transports close, including a client that is still connecting.
    public func close() async {
        closed = true
        state = .closed
        let opening = self.opening
        watch?.cancel()
        await changed()
        // Close from a separate task before cancellation. Transport shutdown can await sleeps.
        await closeConnectingClient()
        opening?.cancel()
        if let opening { _ = await opening.result }
        if let client { detachClient(); await client.close() }
        let retired = retiredClients.values
        retiredClients.removeAll()
        for client in retired { await client.close() }
        // A refresh can rotate the token. Wait until its response is saved before shutdown returns.
        await (authProvider as? McpServerAuthProvider)?.settled()
    }
}

private func lastStderr(_ transport: (any McpTransport)?) async -> String? {
    let stderr: String
    if let pipe = transport as? PipeTransport {
        stderr = await pipe.stderr
    } else {
        #if os(macOS)
        guard let stdio = transport as? StdioTransport else { return nil }
        stderr = await stdio.stderr
        #else
        return nil
        #endif
    }
    let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : sliceTail(trimmed, 2_000)
}

private func isMcpTimeout(_ error: any Error) -> Bool {
    switch error as? McpError {
    case .timeout, .requestTimeout: true
    default: false
    }
}

private func isTransient(_ error: any Error) -> Bool {
    if let http = error as? McpHTTPError {
        return http.status == 408 || http.status == 429 || (http.status >= 500 && http.status != 501)
    }
    return error is URLError
}
