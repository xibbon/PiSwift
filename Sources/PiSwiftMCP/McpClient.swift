import Foundation
import PiSwiftAI

// MARK: - MCP Protocol Client

/// Handles server-initiated MCP requests. Hosts can implement sampling,
/// elicitation, roots, and other interactive methods without a terminal UI.
public typealias McpServerRequestHandler = @Sendable (
    _ method: String,
    _ parameters: AnyCodable?
) async throws -> AnyCodable?

public typealias McpServerNotificationHandler = @Sendable (
    _ method: String,
    _ parameters: AnyCodable?
) async -> Void

public struct McpClientCapabilities: Sendable {
    public var sampling: Bool
    public var elicitation: Bool
    public var roots: Bool
    public var extensions: [String: [String: AnyCodable]]?

    public init(
        sampling: Bool = false,
        elicitation: Bool = false,
        roots: Bool = false,
        extensions: [String: [String: AnyCodable]]? = nil
    ) {
        self.sampling = sampling
        self.elicitation = elicitation
        self.roots = roots
        self.extensions = extensions
    }

    var value: [String: Any] {
        var capabilities: [String: Any] = [:]
        if sampling { capabilities["sampling"] = [String: Any]() }
        if elicitation { capabilities["elicitation"] = ["form": [String: Any]()] }
        if roots { capabilities["roots"] = [String: Any]() }
        if let extensions { capabilities["extensions"] = extensions.mapValues { $0.mapValues(\.value) } }
        return capabilities
    }
}

public typealias McpProgressHandler = @Sendable (McpProgressNotification) async -> Void
public typealias McpRootsProvider = @Sendable () async -> [McpRoot]

private struct McpToolHeaderMismatch: Error {}

private struct PreparedRequest: Sendable {
    let id: JsonRpcId
    let data: Data
    let transport: any McpTransport
}

private enum PendingResponse: Sendable {
    case request(CheckedContinuation<McpRequestReply, any Error>)
    case subscription(McpPendingSubscription)

    func resume(with result: Result<McpRequestReply, any Error>) {
        switch self {
        case .request(let continuation): continuation.resume(with: result)
        case .subscription(let subscription): subscription.finish(result.map { _ in () })
        }
    }
}

private struct PendingRequest: Sendable {
    var response: PendingResponse
    let dispatchSignal: CancellationToken
    let stateless: Bool
    let method: String
    let timeoutMs: Int?
    let legacyTimeout: Bool
    let onProgress: McpProgressHandler?
    var timer: Task<Void, Never>?
    var stopObserving: (@Sendable () -> Void)?
}

public actor McpClient {
    public nonisolated let connectionID: UUID
    private var transport: (any McpTransport)?
    private var nextId: Int = 1
    private var pendingRequests: [JsonRpcId: PendingRequest] = [:]
    private var receiveTask: Task<Void, Never>?
    private var serverCapabilities: AnyCodable?
    private var serverInfo: AnyCodable?
    private var instructions: String?
    private struct ListedTool {
        let name: String
        let definition: Result<(tool: McpTool, headers: [McpToolHeaderBinding]), McpHeaderAnnotationError>
    }

    private var toolCache: [String: (outputSchema: AnyCodable?, headers: [McpToolHeaderBinding])] = [:]
    private let onError: (@Sendable (String) async -> Void)?
    private var negotiatedVersion: String?
    private var isClosed = false
    private var roots: [McpRoot]?
    private let rootsProvider: McpRootsProvider?
    private let requestedProtocolVersion: McpProtocolVersion
    private let protocolMode: McpProtocolMode
    private let logLevel: McpLoggingLevel?
    @TaskLocal static var defaultOpeningTimeoutMs = 30_000
    private let openingTimeoutMs: Int
    private let usesLegacyOpeningTimeoutError: Bool
    private var stateless = false
    private var incomingTasks: [JsonRpcId: Task<Void, Never>] = [:]
    private let clientInfo: McpImplementation
    private let requestTimeoutMs: Int?
    private let serverRequestHandler: McpServerRequestHandler?
    private var requestHandlers: [String: McpRequestHandler] = [:]
    private let serverNotificationHandler: McpServerNotificationHandler?
    private let connectionClosedHandler: (@Sendable () async -> Void)?
    private var capabilities: McpClientCapabilities

    public init(
        connectionID: UUID = UUID(),
        requestTimeoutMs: Int? = nil,
        serverRequestHandler: McpServerRequestHandler? = nil,
        serverNotificationHandler: McpServerNotificationHandler? = nil,
        connectionClosedHandler: (@Sendable () async -> Void)? = nil,
        capabilities: McpClientCapabilities = McpClientCapabilities(),
        roots: [McpRoot]? = nil,
        clientInfo: McpImplementation = McpImplementation(name: "pi", version: "1.0.0"),
        protocolVersion: McpProtocolVersion = .v2025_11_25,
        rootsProvider: McpRootsProvider? = nil,
        protocolMode: McpProtocolMode = .auto,
        logLevel: McpLoggingLevel? = nil,
        connectTimeoutMs: Int? = nil,
        onError: (@Sendable (String) async -> Void)? = nil
    ) {
        self.onError = onError
        self.connectionID = connectionID
        let positiveRequestTimeout = requestTimeoutMs.flatMap { $0 > 0 ? $0 : nil }
        self.requestTimeoutMs = positiveRequestTimeout
        self.openingTimeoutMs = connectTimeoutMs.flatMap { $0 > 0 ? $0 : nil }
            ?? positiveRequestTimeout ?? Self.defaultOpeningTimeoutMs
        self.usesLegacyOpeningTimeoutError = connectTimeoutMs == nil
        self.serverRequestHandler = serverRequestHandler
        self.serverNotificationHandler = serverNotificationHandler
        self.connectionClosedHandler = connectionClosedHandler
        self.capabilities = capabilities
        self.roots = roots
        self.clientInfo = clientInfo
        self.requestedProtocolVersion = protocolVersion
        self.protocolMode = protocolMode
        self.logLevel = logLevel
        self.rootsProvider = rootsProvider
    }

    // MARK: - Connection

    public func connect(transport: any McpTransport) async throws {
        guard self.transport == nil, !isClosed else {
            throw McpError.connectionFailed("MCP client is already connected or closed")
        }
        self.transport = transport
        if roots != nil || rootsProvider != nil { capabilities.roots = true }

        do {
            try await transport.start()
            guard !isClosed else { throw McpError.connectionClosed }

            receiveTask = Task { [weak self] in
                await self?.receiveLoop()
            }

            let result = try await openConnection(transport)
            guard !isClosed else { throw McpError.connectionClosed }
            negotiatedVersion = result.version
            serverCapabilities = result.capabilities
            serverInfo = result.serverInfo
            instructions = result.instructions
        } catch {
            await close()
            throw error
        }
    }

    private var clientIdentity: [String: String] {
        var identity = ["name": clientInfo.name, "version": clientInfo.version]
        identity["title"] = clientInfo.title
        return identity
    }

    private func openConnection(_ transport: any McpTransport) async throws -> McpConnectionResult {
        if protocolMode == .stateless20260728 {
            return try await discover(transport, timeoutMs: openingTimeoutMs)
        }
        let result: McpConnectionResult
        do {
            let params = AnyCodable([
                "protocolVersion": requestedProtocolVersion.rawValue,
                "capabilities": capabilities.value,
                "clientInfo": clientIdentity,
            ] as [String: Any])
            let value = try await openingRequest("initialize", params: params, timeoutMs: openingTimeoutMs)
            result = try McpConnectionResult.initialize(value)
        } catch {
            guard protocolMode == .auto, let rejection = McpInitializeRejection(error) else { throw error }
            let timeout = rejection == .stateless ? openingTimeoutMs : min(openingTimeoutMs, 10_000)
            do {
                return try await discover(transport, timeoutMs: timeout)
            } catch let discoveryError {
                throw rejection.failure(rejection: error, discovery: discoveryError)
            }
        }
        await transport.setProtocolVersion(result.version)
        try await notify("notifications/initialized")
        return result
    }

    private func discover(_ transport: any McpTransport, timeoutMs: Int) async throws -> McpConnectionResult {
        stateless = true
        await transport.setProtocolVersion(STATELESS_PROTOCOL_VERSION)
        let value = try await openingRequest("server/discover", params: nil, timeoutMs: timeoutMs)
        return try McpConnectionResult.discover(value)
    }

    private func openingRequest(_ method: String, params: AnyCodable?, timeoutMs: Int) async throws -> AnyCodable? {
        try await sendRequest(method, params: params, options: .init(timeoutMs: timeoutMs),
                              useLegacyTimeoutError: usesLegacyOpeningTimeoutError, allowConnecting: true).result
    }

    // MARK: - MCP Operations

    /// Send a request with object parameters. On the stateless revision, return its final result.
    public func request(
        _ method: String, params: AnyCodable? = nil, options: McpRequestOptions = .init()
    ) async throws -> AnyCodable? {
        try await requestReply(method, params: params, options: options).result
    }

    /// Check that the connected server answers a request.
    public func ping() async throws {
        try await ping(options: .init())
    }

    public func ping(options: McpRequestOptions) async throws {
        _ = try await request(stateless ? "server/discover" : "ping", options: options)
    }

    public func listTools(cursor: String? = nil) async throws -> (tools: [McpTool], nextCursor: String?) {
        try await listTools(cursor: cursor, options: .init())
    }

    public func listTools(cursor: String? = nil, options: McpRequestOptions) async throws -> (tools: [McpTool], nextCursor: String?) {
        let page = try await toolPage(cursor: cursor, options: options)
        guard stateless else { return (page.entries.compactMap { try? $0.definition.get().tool }, page.nextCursor) }
        let fullList = cursor == nil && page.nextCursor == nil
        return (await cacheTools(page.entries, replacing: fullList), page.nextCursor)
    }

    private func toolPage(cursor: String?, options: McpRequestOptions) async throws -> (entries: [ListedTool], nextCursor: String?) {
        let params = cursor.map { AnyCodable(["cursor": $0]) }
        let reply = try await requestReply("tools/list", params: params, options: options)
        guard let dict = reply.result?.value as? [String: Any] else { return ([], nil) }
        guard let rows = dict["tools"] as? [[String: Any]] else {
            throw McpError.protocolError("Invalid MCP tools/list result")
        }
        let checks = stateless && transport?.sendsHeaders == true ? try mcpListedToolHeaders(in: reply.data) : nil
        if let checks, checks.count != rows.count { throw McpError.protocolError("Invalid MCP tools/list result") }
        let entries = try rows.enumerated().map { index, row in
            guard let name = row["name"] as? String, row["inputSchema"] is [String: Any] else {
                throw McpError.protocolError("Invalid entry in MCP tools/list result")
            }
            switch checks?[index] ?? .success([]) {
            case .failure(let error): return ListedTool(name: name, definition: .failure(error))
            case .success(let headers):
                let tool = try decodeObject(McpTool.self, from: row)
                return ListedTool(name: name, definition: .success((tool, headers)))
            }
        }
        return (entries, try listCursor(dict["nextCursor"]))
    }

    private func cacheTools(_ entries: [ListedTool], replacing: Bool) async -> [McpTool] {
        // A page replaces only its named entries. A full refresh replaces the snapshot.
        var cache = replacing ? [:] : toolCache
        if !replacing {
            for entry in entries { cache.removeValue(forKey: entry.name) }
        }
        var tools: [McpTool] = []
        var diagnostics: [String] = []
        for entry in entries {
            switch entry.definition {
            case .success(let (tool, headers)):
                let schema = tool.outputSchema ?? cache[tool.name]?.outputSchema
                let bindings = headers.isEmpty ? cache[tool.name]?.headers ?? [] : headers
                if schema != nil || !bindings.isEmpty { cache[tool.name] = (schema, bindings) }
                tools.append(tool)
            case .failure(let error):
                diagnostics.append("Excluded MCP tool \"\(entry.name)\": \(error.reason)")
            }
        }
        toolCache = cache
        for diagnostic in diagnostics { await onError?(diagnostic) }
        return tools
    }

    private func listCursor(_ value: Any?) throws -> String? {
        guard let value, !(value is NSNull) else { return nil }
        guard let cursor = value as? String else { throw McpError.protocolError("Invalid MCP list cursor") }
        return cursor.isEmpty ? nil : cursor
    }

    public func listAllTools() async throws -> [McpTool] {
        try await listAllTools(options: .init())
    }

    public func listAllTools(options: McpRequestOptions) async throws -> [McpTool] {
        var entries: [ListedTool] = []
        var cursor: String?
        var seen = Set<String>()
        repeat {
            let page = try await toolPage(cursor: cursor, options: options)
            entries.append(contentsOf: page.entries)
            if let next = page.nextCursor, !seen.insert(next).inserted {
                throw McpError.protocolError("MCP tools/list returned duplicate cursor: \(next)")
            }
            cursor = page.nextCursor
            if seen.count >= 1_000 { throw McpError.protocolError("MCP tools/list exceeded 1000 pages") }
        } while cursor != nil
        return await cacheTools(entries, replacing: true)
    }

    public func callTool(
        name: String,
        arguments: [String: AnyCodable] = [:],
        signal: CancellationToken? = nil,
        timeoutMs: Int? = nil,
        onProgress: McpProgressHandler? = nil
    ) async throws -> McpToolResult {
        try await callTool(name: name, arguments: arguments,
                           options: .init(signal: signal, timeoutMs: timeoutMs, onProgress: onProgress))
    }

    public func callTool(
        name: String, arguments: [String: AnyCodable] = [:], options: McpRequestOptions
    ) async throws -> McpToolResult {
        let params = AnyCodable(["name": name, "arguments": arguments.mapValues(\.value)] as [String: Any])
        func call(detectHeaderMismatch: Bool) async throws -> AnyCodable? {
            var attempt = options
            if let bindings = toolCache[name]?.headers, !bindings.isEmpty {
                let headers = mcpToolParamHeaders(bindings, arguments: arguments.mapValues(\.value))
                // HTTP field names are case-insensitive. Values derived from the body take precedence.
                let derivedNames = Set(headers.keys.map { $0.lowercased() })
                attempt.headers = options.headers.filter { !derivedNames.contains($0.key.lowercased()) }
                attempt.headers.merge(headers) { _, derived in derived }
            }
            return try await requestReply("tools/call", params: params, options: attempt,
                                          detectHeaderMismatch: detectHeaderMismatch).result
        }
        let result: AnyCodable?
        do {
            result = try await call(detectHeaderMismatch: true)
        } catch is McpToolHeaderMismatch {
            _ = try await listAllTools(options: .init(signal: options.signal))
            result = try await call(detectHeaderMismatch: false)
        }
        guard let dict = result?.value as? [String: Any] else {
            throw McpError.protocolError("Invalid MCP tools/call result")
        }

        let isError = dict["isError"] as? Bool ?? false
        guard dict["content"] == nil || dict["content"] is [[String: Any]] else {
            throw McpError.protocolError("Invalid MCP tools/call result")
        }
        let content = try (dict["content"] as? [[String: Any]] ?? []).map {
            try decodeObject(McpContent.self, from: $0)
        }
        let structuredContent = dict["structuredContent"].map { AnyCodable($0) }
        if let outputSchema = toolCache[name]?.outputSchema, let structuredContent {
            try validateStructuredContent(structuredContent, against: outputSchema)
        }
        return McpToolResult(
            content: content,
            isError: isError,
            structuredContent: structuredContent,
            rawResult: result,
            meta: dict["_meta"].map(AnyCodable.init)
        )
    }

    public func listResources(cursor: String? = nil) async throws -> (resources: [McpResource], nextCursor: String?) {
        try await listResources(cursor: cursor, options: .init())
    }

    public func listResources(
        cursor: String? = nil, options: McpRequestOptions
    ) async throws -> (resources: [McpResource], nextCursor: String?) {
        let params = cursor.map { AnyCodable(["cursor": $0]) }
        let result = try await request("resources/list", params: params, options: options)
        guard let dict = result?.value as? [String: Any] else {
            return ([], nil)
        }

        guard let resourcesArray = dict["resources"] as? [[String: Any]] else {
            throw McpError.protocolError("Invalid MCP resources/list result")
        }
        let resources = try resourcesArray.map { item -> McpResource in
            guard let uri = item["uri"] as? String else {
                throw McpError.protocolError("Invalid entry in MCP resources/list result")
            }
            var item = item
            item["name"] = item["name"] ?? uri
            return try decodeObject(McpResource.self, from: item)
        }

        let nextCursor = try listCursor(dict["nextCursor"])
        return (resources, nextCursor)
    }

    public func listAllResources() async throws -> [McpResource] {
        try await listAllResources(options: .init())
    }

    public func listAllResources(options: McpRequestOptions) async throws -> [McpResource] {
        var all: [McpResource] = []
        var cursor: String? = nil
        var seen = Set<String>()
        repeat {
            let page = try await listResources(cursor: cursor, options: options)
            all.append(contentsOf: page.resources)
            if let next = page.nextCursor, !seen.insert(next).inserted {
                throw McpError.protocolError("MCP resources/list returned duplicate cursor: \(next)")
            }
            cursor = page.nextCursor
            if seen.count >= 1_000 { throw McpError.protocolError("MCP resources/list exceeded 1000 pages") }
        } while cursor != nil
        return all
    }

    public func listResourceTemplates(cursor: String? = nil) async throws -> (resourceTemplates: [McpResourceTemplate], nextCursor: String?) {
        try await listResourceTemplates(cursor: cursor, options: .init())
    }

    public func listResourceTemplates(
        cursor: String? = nil, options: McpRequestOptions
    ) async throws -> (resourceTemplates: [McpResourceTemplate], nextCursor: String?) {
        let params = cursor.map { AnyCodable(["cursor": $0]) }
        let result = try await request("resources/templates/list", params: params, options: options)
        guard let dict = result?.value as? [String: Any],
              let values = dict["resourceTemplates"] as? [[String: Any]] else {
            throw McpError.protocolError("Invalid MCP resources/templates/list result")
        }
        let templates = try values.map { item -> McpResourceTemplate in
            guard let uri = item["uriTemplate"] as? String else {
                throw McpError.protocolError("Invalid entry in MCP resources/templates/list result")
            }
            var item = item
            item["name"] = item["name"] ?? uri
            return try decodeObject(McpResourceTemplate.self, from: item)
        }
        return (templates, try listCursor(dict["nextCursor"]))
    }

    public func listAllResourceTemplates() async throws -> [McpResourceTemplate] {
        try await listAllResourceTemplates(options: .init())
    }

    public func listAllResourceTemplates(options: McpRequestOptions) async throws -> [McpResourceTemplate] {
        var all: [McpResourceTemplate] = []
        var cursor: String?
        var seen = Set<String>()
        repeat {
            let page = try await listResourceTemplates(cursor: cursor, options: options)
            all.append(contentsOf: page.resourceTemplates)
            if let next = page.nextCursor, !seen.insert(next).inserted {
                throw McpError.protocolError("MCP resources/templates/list returned duplicate cursor: \(next)")
            }
            cursor = page.nextCursor
            if seen.count >= 1_000 { throw McpError.protocolError("MCP resources/templates/list exceeded 1000 pages") }
        } while cursor != nil
        return all
    }

    public func listPrompts(cursor: String? = nil) async throws -> (prompts: [McpPrompt], nextCursor: String?) {
        try await listPrompts(cursor: cursor, options: .init())
    }

    public func listPrompts(
        cursor: String? = nil, options: McpRequestOptions
    ) async throws -> (prompts: [McpPrompt], nextCursor: String?) {
        let params = cursor.map { AnyCodable(["cursor": $0]) }
        let result = try await request("prompts/list", params: params, options: options)
        guard let dictionary = result?.value as? [String: Any] else { return ([], nil) }
        let prompts = (dictionary["prompts"] as? [[String: Any]] ?? []).compactMap { value -> McpPrompt? in
            guard let name = value["name"] as? String else { return nil }
            let arguments = (value["arguments"] as? [[String: Any]])?.compactMap { argument -> McpPromptArgument? in
                guard let name = argument["name"] as? String else { return nil }
                return McpPromptArgument(
                    name: name,
                    title: argument["title"] as? String,
                    description: argument["description"] as? String,
                    required: argument["required"] as? Bool
                )
            }
            return McpPrompt(
                name: name,
                title: value["title"] as? String,
                description: value["description"] as? String,
                arguments: arguments
            )
        }
        return (prompts, try listCursor(dictionary["nextCursor"]))
    }

    public func listAllPrompts() async throws -> [McpPrompt] {
        try await listAllPrompts(options: .init())
    }

    public func listAllPrompts(options: McpRequestOptions) async throws -> [McpPrompt] {
        var prompts: [McpPrompt] = []
        var cursor: String?
        repeat {
            let page = try await listPrompts(cursor: cursor, options: options)
            prompts.append(contentsOf: page.prompts)
            cursor = page.nextCursor
        } while cursor != nil
        return prompts
    }

    public func getPrompt(
        name: String,
        arguments: [String: String] = [:],
        signal: CancellationToken? = nil
    ) async throws -> McpPromptResult {
        try await getPrompt(name: name, arguments: arguments, options: .init(signal: signal))
    }

    public func getPrompt(
        name: String,
        arguments: [String: String] = [:],
        options: McpRequestOptions
    ) async throws -> McpPromptResult {
        let result = try await request("prompts/get", params: AnyCodable([
            "name": name,
            "arguments": arguments,
        ] as [String: Any]), options: options)
        guard let dictionary = result?.value as? [String: Any] else { return McpPromptResult(messages: []) }
        let messages = (dictionary["messages"] as? [[String: Any]] ?? []).map { message in
            let contentValue = message["content"]
            let content: [McpContent]
            if let contentValue = contentValue as? [String: Any] {
                content = [parsePromptContent(contentValue)]
            } else if let contentValue = contentValue as? [[String: Any]] {
                content = contentValue.map(parsePromptContent)
            } else {
                content = []
            }
            return McpPromptMessage(role: message["role"] as? String ?? "user", content: content)
        }
        return McpPromptResult(description: dictionary["description"] as? String, messages: messages)
    }

    public func readResource(
        uri: String,
        signal: CancellationToken? = nil
    ) async throws -> [McpResourceContent] {
        try await readResource(uri: uri, options: .init(signal: signal))
    }

    public func readResource(uri: String, options: McpRequestOptions) async throws -> [McpResourceContent] {
        let result = try await request("resources/read", params: AnyCodable(["uri": uri]), options: options)
        guard let dict = result?.value as? [String: Any],
              let contentsArray = dict["contents"] as? [[String: Any]] else {
            throw McpError.protocolError("Invalid MCP resources/read result")
        }
        return try contentsArray.map { contents in
            guard contents["uri"] is String,
                  contents["text"] is String || contents["blob"] is String else {
                throw McpError.protocolError("Invalid contents in MCP resources/read result")
            }
            return try decodeObject(McpResourceContent.self, from: contents)
        }
    }

    /// The instructions that the server supplied when the connection opened.
    public func serverInstructions() -> String? { instructions }
    public func negotiatedProtocolVersion() -> String? { negotiatedVersion }
    public func serverImplementation() -> AnyCodable? { serverInfo }
    public func advertisedServerCapabilities() -> AnyCodable? { serverCapabilities }

    /// Open a stateless subscription and wait for the server to accept a filter.
    public func listen(_ filter: McpSubscriptionFilter, signal: CancellationToken? = nil) async throws -> McpSubscription {
        guard stateless else {
            throw McpError.protocolError("subscriptions/listen needs a server on the stateless revision")
        }
        let method = "subscriptions/listen"
        let options = McpRequestOptions(signal: signal)
        let request = try prepareRequest(method, params: AnyCodable(["notifications": filter.fields]), options: options,
                                         cancellationError: McpPendingSubscription.endedBeforeAcknowledgement)
        let completion = McpSubscriptionCompletion()
        let id = request.id
        let close: @Sendable () async -> Void = { [weak self] in
            await self?.cancelPendingRequest(id: id, error: McpError.aborted, reason: "Aborted")
        }
        let accepted = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<McpSubscriptionFilter, any Error>) in
                if Task.isCancelled || signal?.isCancelled == true {
                    continuation.resume(throwing: McpPendingSubscription.endedBeforeAcknowledgement)
                    return
                }
                let subscription = McpPendingSubscription(acknowledgement: continuation, completion: completion)
                startRequest(request, method: method, options: options, response: .subscription(subscription), timeoutMs: nil)
            }
        } onCancel: {
            Task { await close() }
        }
        return McpSubscription(notifications: accepted, completion: completion, closeSubscription: close)
    }

    /// Whether setup completed and the receive loop has not closed the transport.
    public func isConnected() -> Bool { transport != nil && !isClosed && negotiatedVersion != nil }

    public func setRoots(_ roots: [McpRoot]) async throws {
        self.roots = roots
        if transport != nil {
            try await notify("notifications/roots/list_changed")
        }
    }

    /// Answer this method on either revision. Pass nil to remove the method override.
    public func setRequestHandler(_ method: String, handler: McpRequestHandler?) {
        requestHandlers[method] = handler
    }

    public func notify(_ method: String, params: AnyCodable? = nil) async throws {
        guard let transport, !isClosed else { throw McpError.transportClosed }
        try await transport.send(JsonRpc.encodeNotificationToLine(JsonRpcNotification(method: method, params: params)))
    }

    /// Returns whether the initialized server advertised a capability. The
    /// adapter uses this before optional MCP methods such as resources/list.
    public func supportsServerCapability(_ name: String) -> Bool {
        guard let values = serverCapabilities?.value as? [String: Any] else { return false }
        return values[name] != nil && !(values[name] is NSNull)
    }

    public func close() async {
        await close(with: .transportClosed)
    }

    private func close(with error: McpError) async {
        guard !isClosed else { return }
        isClosed = true
        receiveTask?.cancel()
        receiveTask = nil
        for id in Array(pendingRequests.keys) {
            failPendingRequest(id: id, error: error)
        }
        if let transport {
            await transport.close()
        }
        transport = nil
        for (_, task) in incomingTasks { task.cancel() }
        incomingTasks.removeAll()
        await connectionClosedHandler?()
    }

    // MARK: - Internals

    private func requestReply(
        _ method: String, params: AnyCodable?, options: McpRequestOptions, detectHeaderMismatch: Bool = false
    ) async throws -> McpRequestReply {
        guard stateless else { return try await sendRequest(method, params: params, options: options) }
        let maxRounds = 16
        var attemptParams = params
        for round in 1...maxRounds {
            let reply: McpRequestReply
            do {
                reply = try await sendRequest(method, params: attemptParams, options: options)
            } catch where detectHeaderMismatch && mcpRPCCode(error) == -32020 {
                // A handler can throw the same code. Only a failed send triggers a tool-list refresh.
                throw McpToolHeaderMismatch()
            }
            guard let result = try reply.continuation(for: method) else { return reply }
            if round == maxRounds { break }
            let signal = options.signal ?? CancellationToken()
            let answer = try await withTaskCancellationHandler {
                try await answerResult(result, method: method, options: options, signal: signal)
            } onCancel: {
                if options.signal == nil { signal.cancel() }
            }
            var object = params?.value as? [String: Any] ?? [:]
            for (key, value) in answer { object[key] = value.value }
            attemptParams = AnyCodable(object)
        }
        throw McpError.protocolError("MCP \(method) still asks for input after \(maxRounds) rounds")
    }

    private func answerResult(
        _ result: McpResultContinuation, method: String, options: McpRequestOptions, signal: CancellationToken
    ) async throws -> [String: AnyCodable] {
        switch result {
        case .extended(let type, let value):
            guard let handler = options.onExtensionResult else {
                throw McpError.rpcError(code: -32600, message: "Unsupported MCP \(method) result type: \(type)")
            }
            return ["requestState": AnyCodable(try await handler(value, signal))]
        case .input(let requests, let state):
            guard ["tools/call", "resources/read", "prompts/get"].contains(method) else {
                throw McpError.protocolError("MCP \(method) result asks for input, which it may not")
            }
            var responses: [String: AnyCodable] = [:]
            for request in requests {
                guard let handler = handler(for: request.method) else {
                    throw McpError.protocolError("MCP server asked for input this client does not provide: \(request.method)")
                }
                let value = try await handler(request.params, signal)
                responses[request.key] = mcpInputResponse(value)
            }
            var answer = ["inputResponses": AnyCodable(responses)]
            answer["requestState"] = state.map(AnyCodable.init)
            return answer
        }
    }

    private func sendRequest(
        _ method: String,
        params: AnyCodable?,
        options: McpRequestOptions,
        useLegacyTimeoutError: Bool = false,
        allowConnecting: Bool = false
    ) async throws -> McpRequestReply {
        let request = try prepareRequest(method, params: params, options: options, allowConnecting: allowConnecting)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: McpError.aborted)
                    return
                }
                startRequest(request, method: method, options: options, response: .request(continuation),
                             timeoutMs: options.timeoutMs ?? requestTimeoutMs ?? 30_000,
                             legacyTimeout: options.timeoutMs == nil || useLegacyTimeoutError)
            }
        } onCancel: {
            Task { await self.cancelPendingRequest(id: request.id, error: McpError.aborted, reason: "Aborted") }
        }
    }

    private func prepareRequest(
        _ method: String, params: AnyCodable?, options: McpRequestOptions, allowConnecting: Bool = false,
        cancellationError: any Error = CancellationError()
    ) throws -> PreparedRequest {
        guard let transport, !isClosed else { throw McpError.transportClosed }
        // A legacy caller can send a second request while initialize is pending.
        if !allowConnecting, negotiatedVersion == nil, stateless || protocolMode == .stateless20260728 {
            throw McpError.connectionFailed("MCP client is connecting")
        }
        if Task.isCancelled || options.signal?.isCancelled == true { throw cancellationError }
        let id = JsonRpcId.integer(nextId)
        nextId += 1
        var requestParams = params
        if stateless || options.onProgress != nil {
            var object = params?.value as? [String: Any] ?? [:]
            var meta = object["_meta"] as? [String: Any] ?? [:]
            if stateless {
                meta["io.modelcontextprotocol/protocolVersion"] = STATELESS_PROTOCOL_VERSION
                meta["io.modelcontextprotocol/clientInfo"] = clientIdentity
                meta["io.modelcontextprotocol/clientCapabilities"] = capabilities.value
                if let level = options.logLevel ?? logLevel { meta["io.modelcontextprotocol/logLevel"] = level.rawValue }
            }
            if options.onProgress != nil { meta["progressToken"] = nextId - 1 }
            object["_meta"] = meta
            requestParams = AnyCodable(object)
        }
        let data = try JsonRpc.encodeToLine(JsonRpcRequest(id: id, method: method, params: requestParams))
        return PreparedRequest(id: id, data: data, transport: transport)
    }

    private func startRequest(
        _ request: PreparedRequest, method: String, options: McpRequestOptions, response: PendingResponse,
        timeoutMs: Int?, legacyTimeout: Bool = false
    ) {
        let id = request.id
        let dispatchSignal = CancellationToken()
        guard !isClosed else {
            response.resume(with: .failure(McpError.transportClosed))
            return
        }
        pendingRequests[id] = PendingRequest(
            response: response, dispatchSignal: dispatchSignal, stateless: stateless,
            method: method, timeoutMs: timeoutMs, legacyTimeout: legacyTimeout, onProgress: options.onProgress
        )
        armTimeout(id)
        if let signal = options.signal {
            pendingRequests[id]?.stopObserving = signal.onCancel { [weak self] in
                Task { await self?.cancelPendingRequest(id: id, error: CancellationError(), reason: "Aborted") }
            }
        }
        let sendOptions = McpTransportSendOptions(signal: dispatchSignal, headers: options.headers)
        Task { [weak self] in
            do { try await request.transport.send(request.data, options: sendOptions) }
            catch { await self?.failPendingRequest(id: id, error: error) }
        }
    }

    private func armTimeout(_ id: JsonRpcId) {
        guard var entry = pendingRequests[id] else { return }
        entry.timer?.cancel()
        if let timeout = entry.timeoutMs, timeout > 0 {
            entry.timer = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(timeout)) }
                catch { return }
                await self?.timeoutPendingRequest(id)
            }
        }
        pendingRequests[id] = entry
    }

    private func timeoutPendingRequest(_ id: JsonRpcId) async {
        guard let entry = pendingRequests[id] else { return }
        let error: McpError = entry.legacyTimeout ? .timeout : .requestTimeout(entry.timeoutMs ?? 0)
        await cancelPendingRequest(id: id, error: error, reason: "Request timed out")
    }

    private func takePendingRequest(_ id: JsonRpcId) -> PendingRequest? {
        guard let entry = pendingRequests.removeValue(forKey: id) else { return nil }
        entry.dispatchSignal.cancel()
        entry.timer?.cancel()
        entry.stopObserving?()
        return entry
    }

    private func failPendingRequest(id: JsonRpcId, error: any Error) {
        takePendingRequest(id)?.response.resume(with: .failure(error))
    }

    private func cancelPendingRequest(id: JsonRpcId, error: any Error, reason: String) async {
        guard let entry = takePendingRequest(id) else { return }
        switch entry.response {
        case .request(let continuation):
            continuation.resume(throwing: error)
            if entry.method != "initialize" { await sendCancellation(id, reason: reason) }
        case .subscription(let subscription):
            subscription.finish(.success(()))
            // The caller can close even if the peer has stopped reading its pipe.
            Task { await sendCancellation(id, reason: reason) }
        }
    }

    private func sendCancellation(_ id: JsonRpcId, reason: String) async {
        try? await notify("notifications/cancelled", params: AnyCodable(["requestId": idValue(id), "reason": reason]))
    }

    private func idValue(_ id: JsonRpcId) -> Any {
        switch id {
        case .integer(let value): value
        case .number(let value): value
        case .string(let value): value
        }
    }

    private func receiveLoop() async {
        while !Task.isCancelled {
            do {
                guard let transport else { break }
                let data = try await transport.receive()
                await handleMessage(data)
            } catch is CancellationError {
                break
            } catch {
                break
            }
        }
        if !Task.isCancelled {
            await close(with: .connectionClosed)
        }
    }

    private func handleMessage(_ data: Data) async {
        do {
            switch try JsonRpc.decodeIncoming(data) {
            case .response(let response):
                guard let id = response.id?.normalizedOwnRequestID,
                      let entry = takePendingRequest(id) else { return }
                if let error = response.error {
                    if entry.stateless, let data = error.data {
                        entry.response.resume(with: .failure(McpRPCResponseError(
                            code: Double(error.code), message: error.message, data: data)))
                    } else {
                        entry.response.resume(with: .failure(McpError.rpcError(code: error.code, message: error.message)))
                    }
                } else {
                    entry.response.resume(with: .success(McpRequestReply(result: response.result, data: data)))
                }
            case .request(let request):
                incomingTasks[request.id] = Task { [weak self] in
                    let signal = CancellationToken()
                    await withTaskCancellationHandler {
                        await self?.respondToServerRequest(request, signal: signal)
                    } onCancel: {
                        signal.cancel()
                    }
                    await self?.removeIncomingTask(request.id)
                }
            case .notification(let notification):
                if notification.method == "notifications/progress" {
                    handleProgress(notification.params)
                } else if notification.method == "notifications/cancelled",
                          let params = notification.params?.value as? [String: Any],
                          let id = JsonRpcId(wireValue: params["requestId"]) {
                    incomingTasks[id]?.cancel()
                    let ownID = id.normalizedOwnRequestID
                    if case .subscription(let subscription) = pendingRequests[ownID]?.response {
                        _ = takePendingRequest(ownID)
                        subscription.finish(.success(()))
                    }
                } else if notification.method == "notifications/subscriptions/acknowledged" {
                    acknowledgeSubscription(notification.params)
                }
                await serverNotificationHandler?(notification.method, notification.params)
            }
        } catch {
            // The tagged client accepts numeric error codes outside the legacy Int range.
            if let response = mcpStatelessResponseError(in: data) {
                let id = response.id.normalizedOwnRequestID
                if let entry = pendingRequests[id], entry.stateless || entry.method == "initialize" {
                    failPendingRequest(id: id, error: response.error)
                }
            }
        }
    }

    private func removeIncomingTask(_ id: JsonRpcId) {
        incomingTasks.removeValue(forKey: id)
    }

    private func acknowledgeSubscription(_ value: AnyCodable?) {
        guard let params = value?.value as? [String: Any], let meta = params["_meta"] as? [String: Any],
              let id = JsonRpcId(wireValue: meta["io.modelcontextprotocol/subscriptionId"])?.normalizedOwnRequestID,
              case .subscription(var subscription) = pendingRequests[id]?.response,
              let acknowledgement = subscription.acknowledgement else { return }
        subscription.acknowledgement = nil
        pendingRequests[id]?.response = .subscription(subscription)
        acknowledgement.resume(returning: McpSubscriptionFilter(accepted: params["notifications"]))
    }

    private func handleProgress(_ value: AnyCodable?) {
        guard let value,
              let data = try? JSONEncoder().encode(value),
              let progress = try? JSONDecoder().decode(McpProgressNotification.self, from: data),
              let entry = pendingRequests[progress.progressToken.normalizedOwnRequestID] else { return }
        armTimeout(progress.progressToken.normalizedOwnRequestID)
        if let onProgress = entry.onProgress {
            Task { await onProgress(progress) }
        }
    }

    private func handler(for method: String) -> McpRequestHandler? {
        if let handler = requestHandlers[method] { return handler }
        if method == "ping" { return { _, _ in AnyCodable([String: Any]()) } }
        if method == "roots/list", roots != nil || rootsProvider != nil {
            return { [roots, rootsProvider] _, _ in
                let roots = await rootsProvider?() ?? roots ?? []
                let values: [[String: Any]] = roots.map { root in
                    var value: [String: Any] = ["uri": root.uri]
                    if let name = root.name { value["name"] = name }
                    return value
                }
                return AnyCodable(["roots": values])
            }
        }
        guard let serverRequestHandler else { return nil }
        return { params, _ in try await serverRequestHandler(method, params) }
    }

    private func respondToServerRequest(_ request: JsonRpcServerRequest, signal: CancellationToken) async {
        guard let transport else { return }
        var response: JsonRpcServerResponse
        do {
            guard let handler = handler(for: request.method) else {
                throw McpError.protocolError("No host handler for MCP request \"\(request.method)\"")
            }
            let registered = requestHandlers[request.method] != nil
            let result = try await handler(request.params, signal)
            response = JsonRpcServerResponse(
                id: request.id,
                result: registered ? mcpInputResponse(result) : result,
                error: nil
            )
        } catch let error as McpError {
            response = JsonRpcServerResponse(
                id: request.id,
                result: nil,
                error: JsonRpcError(code: -32601, message: error.description)
            )
        } catch {
            response = JsonRpcServerResponse(
                id: request.id,
                result: nil,
                error: JsonRpcError(code: -32603, message: String(describing: error))
            )
        }
        do {
            try await transport.send(JsonRpc.encodeServerResponseToLine(response))
        } catch {
            // Transport shutdown also closes the pending client requests.
        }
    }

    private func parseResourceContent(_ value: Any?) -> McpResourceContent? {
        guard let dict = value as? [String: Any], let uri = dict["uri"] as? String else { return nil }
        return McpResourceContent(uri: uri, text: dict["text"] as? String, blob: dict["blob"] as? String, mimeType: dict["mimeType"] as? String)
    }

    private func decodeObject<T: Decodable>(_ type: T.Type, from object: [String: Any]) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(type, from: data)
    }

    private func validateStructuredContent(_ content: AnyCodable, against schema: AnyCodable) throws {
        guard let schemaValue = schema.value as? [String: Any] else { return }
        let result = JSONSchemaValidator.shared.validate(
            content.value,
            against: schemaValue,
            path: "structuredContent",
            coerceTypes: false
        )
        guard !result.isValid else { return }
        let details = result.errors.map { $0.errorDescription ?? "invalid value" }.joined(separator: "; ")
        throw McpError.protocolError("Structured content does not match the tool's output schema: \(details)")
    }

    private func parsePromptContent(_ value: [String: Any]) -> McpContent {
        McpContent(
            type: value["type"] as? String ?? "text",
            text: value["text"] as? String,
            data: value["data"] as? String,
            mimeType: value["mimeType"] as? String,
            resource: parseResourceContent(value["resource"]),
            uri: value["uri"] as? String,
            name: value["name"] as? String
        )
    }
}

extension McpError: LocalizedError {
    public var errorDescription: String? { description }

    var description: String {
        switch self {
        case .connectionFailed(let message), .protocolError(let message), .initializationFailed(let message):
            return message
        case .rpcError(_, let message):
            return message
        case .timeout:
            return "MCP request timed out"
        case .transportClosed:
            return "MCP transport is closed"
        case .connectionClosed:
            return "MCP connection closed"
        case .requestTimeout(let timeoutMs):
            return "MCP request timed out after \(timeoutMs)ms"
        case .aborted:
            return "MCP request aborted"
        }
    }
}
