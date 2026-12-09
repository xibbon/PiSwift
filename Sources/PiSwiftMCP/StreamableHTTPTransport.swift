import Foundation
import PiSwiftAI
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct McpHTTPReconnectOptions: Sendable {
    public var initialDelay: Duration
    public var maxDelay: Duration
    public var maxRetries: Int

    public init(initialDelay: Duration = .seconds(1), maxDelay: Duration = .seconds(30), maxRetries: Int = 5) {
        self.initialDelay = initialDelay
        self.maxDelay = maxDelay
        self.maxRetries = maxRetries
    }
}

/// MCP Streamable HTTP with optional GET notifications and event-ID resume.
public actor StreamableHTTPTransport: McpSessionAwareTransport {
    public nonisolated let sendsHeaders = true
    private let url: URL
    private let headers: [String: String]
    private let session: URLSession
    private let authProvider: (any McpAuthProvider)?
    private let maxMessageBytes: Int
    private let openGetStream: Bool
    private let reconnect: McpHTTPReconnectOptions
    private var protocolVersion: String?
    private var sessionIdentifier: String?
    private var lastToken: String?
    private var closed = false
    private var messages: [Data] = []
    private var waiters: [CheckedContinuation<Data, any Error>] = []
    private var getTask: Task<Void, Never>?
    private var responseTasks: [UUID: Task<Void, Never>] = [:]
    private var sendTasks: [UUID: Task<Void, any Error>] = [:]
    // Counts input bytes inspected and complete lines decoded by the SSE
    // scanner. This supports a deterministic linear-work regression check.
    private(set) var sseScannedByteCount = 0

    public init(
        url: URL,
        headers: [String: String] = [:],
        debug: Bool = false,
        session: URLSession = .shared,
        authProvider: (any McpAuthProvider)? = nil,
        openGetStream: Bool = true,
        maxMessageBytes: Int = mcpDefaultMaxMessageBytes,
        reconnect: McpHTTPReconnectOptions = .init()
    ) {
        self.url = url
        self.headers = headers
        self.session = session
        self.authProvider = authProvider
        self.openGetStream = openGetStream
        self.maxMessageBytes = maxMessageBytes
        self.reconnect = reconnect
        _ = debug
    }

    public var sessionID: String? { sessionIdentifier }
    public func hasSessionIdentifier() -> Bool { sessionIdentifier != nil }
    private var isStateless: Bool { protocolVersion == STATELESS_PROTOCOL_VERSION }

    public func setProtocolVersion(_ version: String) async {
        protocolVersion = version
        if isStateless {
            sessionIdentifier = nil
            getTask?.cancel()
            getTask = nil
        }
    }

    public func send(_ data: Data) async throws {
        try await send(data, options: .init())
    }

    public func send(_ data: Data, options: McpTransportSendOptions) async throws {
        guard !closed else { throw McpError.transportClosed }
        guard data.count <= maxMessageBytes else { throw McpTransportError.messageTooLarge(limit: maxMessageBytes) }
        // Z4 / #10249: match upstream's shared abort controller for each POST,
        // including the wait for headers and the JSON response body.
        let taskID = UUID()
        let task = Task { try await self.performSend(data, options: options) }
        sendTasks[taskID] = task
        defer { sendTasks[taskID] = nil }
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard !closed else { throw McpError.transportClosed }
        } catch {
            if closed { throw McpError.transportClosed }
            throw error
        }
    }

    private func performSend(_ data: Data, options: McpTransportSendOptions) async throws {
        try checkOpen()
        let info = try JSONDecoder().decode(McpOutgoingMessageInfo.self, from: data)
        if isStateless, info.id == nil, info.method == "notifications/cancelled" { return }
        let statelessRequest = isStateless && info.isRequest
        let (bytes, response) = try await authorizedRequest(
            method: "POST", accept: "application/json, text/event-stream", body: data,
            options: options, statelessRequest: statelessRequest ? info : nil
        )
        try await withTaskCancellationHandler {
            try await handleSendResponse(bytes, response: response, info: info,
                                         statelessRequest: statelessRequest, options: options)
        } onCancel: {
            bytes.task.cancel()
        }
    }

    private func handleSendResponse(
        _ bytes: URLSession.AsyncBytes,
        response: HTTPURLResponse,
        info: McpOutgoingMessageInfo,
        statelessRequest: Bool,
        options: McpTransportSendOptions
    ) async throws {
        let signal = statelessRequest ? options.signal : nil
        let stopObserving = signal?.onCancel { bytes.task.cancel() }
        var streamOwnsResponse = false
        defer {
            if !streamOwnsResponse {
                stopObserving?()
                bytes.task.cancel()
            }
        }
        try checkOpen()
        if signal?.isCancelled == true { throw McpError.aborted }
        if statelessRequest, let id = info.id, (400..<500).contains(response.statusCode), response.statusCode != 401 {
            let body = await errorBody(bytes)
            try checkOpen()
            if signal?.isCancelled == true { throw McpError.aborted }
            guard let error = mcpHTTPResponseError(in: body) else {
                throw Self.httpError(status: response.statusCode, body: body, stateless: true)
            }
            enqueue(try JSONEncoder().encode(McpStatelessErrorResponse(id: id, error: error)))
            return
        }
        try await check(response: response, bytes: bytes)
        try checkOpen()
        captureSession(response)

        if info.id == nil || (isStateless && info.method == nil) {
            // Notifications and client responses have no reply. The server may
            // acknowledge them with an empty 202 body.
            if info.method == "notifications/initialized" { startGetStreamIfNeeded() }
            return
        }
        if response.statusCode == 202 || response.statusCode == 204 {
            throw McpHTTPError(status: response.statusCode, body: "", message: "MCP server accepted request \(info.method ?? "") without a response")
        }
        let type = Self.contentType(response)
        if type == "application/json" {
            let body = try await readJSONBody(bytes)
            try checkOpen()
            if signal?.isCancelled == true { throw McpError.aborted }
            try enqueueJSON(body)
            return
        }
        if type == "text/event-stream" {
            let taskID = UUID()
            let requestID = info.id
            responseTasks[taskID] = Task { [weak self] in
                defer { stopObserving?() }
                await self?.consumeResponseStream(bytes, requestID: requestID, options: options)
                await self?.removeResponseTask(taskID)
            }
            streamOwnsResponse = true
            return
        }
        throw McpTransportError.invalidResponse("Unsupported MCP response content type: \(type ?? "missing")")
    }

    public func receive() async throws -> Data {
        if !messages.isEmpty { return messages.removeFirst() }
        guard !closed else { throw McpError.transportClosed }
        return try await withCheckedThrowingContinuation { waiters.append($0) }
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        for task in sendTasks.values { task.cancel() }
        sendTasks.removeAll()
        getTask?.cancel()
        for task in responseTasks.values { task.cancel() }
        responseTasks.removeAll()
        for waiter in waiters { waiter.resume(throwing: McpError.transportClosed) }
        waiters.removeAll()
        guard sessionIdentifier != nil else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 1
        applyFixedHeaders(to: &request, token: lastToken)
        let deletionRequest = request
        // Bound the full DELETE, including a response that continues to send data.
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [session] in
                // Session expiry on the server is sufficient when DELETE fails.
                _ = try? await session.data(for: deletionRequest)
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(1))
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    private func removeResponseTask(_ id: UUID) { responseTasks[id] = nil }

    private func checkOpen() throws {
        guard !closed else { throw McpError.transportClosed }
        try Task.checkCancellation()
    }

    private func enqueue(_ data: Data) {
        if waiters.isEmpty { messages.append(data) }
        else { waiters.removeFirst().resume(returning: data) }
    }

    private func enqueueJSON(_ data: Data) throws {
        guard data.count <= maxMessageBytes else { throw McpTransportError.messageTooLarge(limit: maxMessageBytes) }
        let object = try JSONSerialization.jsonObject(with: data)
        if let array = object as? [Any] {
            // Embedded input handlers run in member order, including in batch replies.
            if isStateless {
                let batch = try OrderedJSON.parse(String(decoding: data, as: UTF8.self), allowDuplicateKeys: true)
                guard case .array(let messages) = batch else {
                    throw McpError.protocolError("Invalid MCP batch response")
                }
                for message in messages { enqueue(Data(message.serialized().utf8)) }
                return
            }
            for item in array {
                let itemData = try JSONSerialization.data(withJSONObject: item)
                enqueue(itemData)
            }
        } else {
            enqueue(data)
        }
    }

    private func applyFixedHeaders(
        to request: inout URLRequest, token: String?, accept: String? = nil, lastEventID: String? = nil,
        extra: [String: String] = [:], statelessRequest: McpOutgoingMessageInfo? = nil
    ) {
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        if let accept { request.setValue(accept, forHTTPHeaderField: "Accept") }
        if let statelessRequest {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for (key, value) in extra { request.setValue(value, forHTTPHeaderField: key) }
            for (key, value) in statelessRequest.standardHeaders { request.setValue(value, forHTTPHeaderField: key) }
        }
        if let sessionIdentifier { request.setValue(sessionIdentifier, forHTTPHeaderField: "Mcp-Session-Id") }
        if let protocolVersion { request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version") }
        if let lastEventID { request.setValue(lastEventID, forHTTPHeaderField: "Last-Event-ID") }
        if let token, !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    }

    private func authorizedRequest(
        method: String, accept: String, body: Data? = nil, lastEventID: String? = nil,
        options: McpTransportSendOptions = .init(), statelessRequest: McpOutgoingMessageInfo? = nil
    ) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        for attempt in 0...1 {
            try checkOpen()
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.httpBody = body
            if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            let token = try await authProvider?.token()
            lastToken = token
            applyFixedHeaders(to: &request, token: token, accept: accept, lastEventID: lastEventID,
                              extra: options.headers, statelessRequest: statelessRequest)
            try checkOpen()
            guard options.signal?.isCancelled != true else { throw McpError.aborted }
            // Cancel only this fetch. Another caller can still need the token refresh.
            let signal = statelessRequest == nil ? nil : options.signal
            let (bytes, response) = try await fetch(request, signal: signal)
            do { try checkOpen() }
            catch { bytes.task.cancel(); throw error }
            guard let response = response as? HTTPURLResponse else {
                bytes.task.cancel()
                throw McpTransportError.invalidResponse("Non-HTTP response")
            }
            let challenge = response.value(forHTTPHeaderField: "WWW-Authenticate")
            let needsAuth = response.statusCode == 401 || (response.statusCode == 403 &&
                Self.requiresScope(challenge: challenge, stateless: isStateless))
            if attempt == 0, needsAuth, let authProvider {
                // Upstream discards the rejected response before the next fetch.
                defer { bytes.task.cancel() }
                try await withTaskCancellationHandler {
                    try await authProvider.onUnauthorized(challenge: challenge, serverURL: url, rejectedToken: token)
                } onCancel: {
                    bytes.task.cancel()
                }
                continue
            }
            return (bytes, response)
        }
        throw McpTransportError.invalidResponse("Authorization retry did not return a response")
    }

    private static func requiresScope(challenge: String?, stateless: Bool) -> Bool {
        guard let challenge else { return false }
        if stateless {
            return challenge.range(of: #"(?:^|[\s,])error="?insufficient_scope"?"#,
                                   options: [.regularExpression, .caseInsensitive]) != nil
        }
        return challenge.range(of: "insufficient_scope", options: .caseInsensitive) != nil
    }

    private func fetch(_ request: URLRequest, signal: CancellationToken?) async throws -> (URLSession.AsyncBytes, URLResponse) {
        guard let signal else { return try await session.bytes(for: request) }
        let fetchTask = Task { [session] in
            try Task.checkCancellation()
            return try await session.bytes(for: request)
        }
        let stopObserving = signal.onCancel { fetchTask.cancel() }
        defer { stopObserving() }
        do {
            return try await withTaskCancellationHandler {
                try await fetchTask.value
            } onCancel: {
                fetchTask.cancel()
            }
        } catch {
            if signal.isCancelled { throw McpError.aborted }
            throw error
        }
    }

    private func check(response: HTTPURLResponse, bytes: URLSession.AsyncBytes) async throws {
        guard !(200..<300).contains(response.statusCode) else { return }
        let body = await errorBody(bytes)
        try checkOpen()
        if response.statusCode == 401 {
            throw McpAuthRequiredError(status: 401, body: body, wwwAuthenticate: response.value(forHTTPHeaderField: "WWW-Authenticate"))
        }
        if response.statusCode == 404, sessionIdentifier != nil { throw McpSessionExpiredError(body: body) }
        throw Self.httpError(status: response.statusCode, body: body, stateless: isStateless)
    }

    // ECMAScript WhiteSpace and LineTerminator, used by String.trim().
    private static let errorWhitespace = CharacterSet(charactersIn:
        "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D}\u{0020}\u{00A0}\u{1680}" +
        "\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}"
    ).union(CharacterSet(charactersIn: "\u{2000}"..."\u{200A}"))

    private static func httpError(status: Int, body: String, stateless: Bool) -> McpHTTPError {
        let snippet: String
        if stateless {
            let text = body.trimmingCharacters(in: errorWhitespace)
            snippet = text.utf16.count > 500 ? String(decoding: text.utf16.prefix(497), as: UTF16.self) + "..." : text
        } else {
            snippet = String(body.prefix(500))
        }
        let message = "MCP HTTP request failed with status \(status)\(snippet.isEmpty ? "" : ": \(snippet)")"
        return McpHTTPError(status: status, body: body, message: message)
    }

    private func captureSession(_ response: HTTPURLResponse) {
        guard !isStateless else { return }
        if let identifier = response.value(forHTTPHeaderField: "Mcp-Session-Id"), !identifier.isEmpty {
            sessionIdentifier = identifier
        }
    }

    private func readJSONBody(_ bytes: URLSession.AsyncBytes) async throws -> Data {
        var body = Data()
        for try await byte in bytes {
            guard body.count < maxMessageBytes else {
                bytes.task.cancel()
                throw McpTransportError.invalidResponse("MCP JSON response exceeds \(maxMessageBytes) bytes")
            }
            body.append(byte)
        }
        return body
    }

    private func errorBody(_ bytes: URLSession.AsyncBytes) async -> String {
        let data = try? await withTaskCancellationHandler {
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count == 8 * 1024 {
                    bytes.task.cancel()
                    break
                }
            }
            return body
        } onCancel: {
            bytes.task.cancel()
        }
        return String(decoding: data ?? Data(), as: UTF8.self)
    }

    private func startGetStreamIfNeeded() {
        guard !isStateless, openGetStream, getTask == nil, !closed else { return }
        getTask = Task { [weak self] in await self?.runGetStream() }
    }

    private func runGetStream() async {
        var cursor = SSECursor()
        var attempts = 0
        while !closed, !Task.isCancelled {
            do {
                let (bytes, response) = try await authorizedRequest(method: "GET", accept: "text/event-stream", lastEventID: cursor.lastEventID)
                defer { bytes.task.cancel() }
                if response.statusCode == 405 { return }
                try await check(response: response, bytes: bytes)
                try checkOpen()
                guard Self.contentType(response) == "text/event-stream" else {
                    throw McpTransportError.invalidResponse("Unsupported MCP GET response content type")
                }
                captureSession(response)
                let started = ContinuousClock.now
                _ = try await consumeSSE(bytes, cursor: &cursor, responseID: nil)
                if cursor.received || ContinuousClock.now - started > reconnect.maxDelay { attempts = 0 }
            } catch {
                if closed || Task.isCancelled { return }
                guard Self.isRetryable(error) else { return }
            }
            cursor.received = false
            guard attempts < reconnect.maxRetries else { return }
            let delay = reconnectDelay(attempt: attempts, serverDelay: cursor.retry)
            attempts += 1
            try? await Task.sleep(for: delay)
        }
    }

    private func consumeResponseStream(_ initialBytes: URLSession.AsyncBytes, requestID: JsonRpcId?,
                                       options: McpTransportSendOptions) async {
        defer { initialBytes.task.cancel() }
        var cursor = SSECursor()
        var bytes: URLSession.AsyncBytes? = initialBytes
        var attempts = 0
        var failure: (any Error)?
        while !closed, !Task.isCancelled {
            if let current = bytes {
                defer { current.task.cancel() }
                do {
                    let answered = try await consumeSSE(current, cursor: &cursor, responseID: requestID)
                    if answered { return }
                    failure = nil
                } catch {
                    failure = error
                    if !Self.isRetryable(error) { break }
                }
            }
            guard !isStateless, options.signal?.isCancelled != true,
                  let lastID = cursor.lastEventID, attempts < reconnect.maxRetries else { break }
            if cursor.received { attempts = 0 }
            cursor.received = false
            let delay = reconnectDelay(attempt: attempts, serverDelay: cursor.retry)
            attempts += 1
            do {
                try await Task.sleep(for: delay)
                guard !isStateless else { break }
                let (next, response) = try await authorizedRequest(method: "GET", accept: "text/event-stream",
                                                                   lastEventID: lastID, options: options)
                if response.statusCode == 405 { next.task.cancel(); break }
                do {
                    try await check(response: response, bytes: next)
                    try checkOpen()
                }
                catch { next.task.cancel(); throw error }
                bytes = next
            } catch {
                failure = error
                guard Self.isRetryable(error) else { break }
                bytes = nil
            }
        }
        guard !closed, !Task.isCancelled, options.signal?.isCancelled != true, let requestID else { return }
        let reason = failure.map { String(describing: $0) } ?? "stream ended without a response"
        let message: [String: Any] = [
            "jsonrpc": "2.0", "id": Self.idValue(requestID),
            "error": ["code": -32603, "message": "MCP response stream failed: \(reason)"]
        ]
        if let data = try? JSONSerialization.data(withJSONObject: message) { enqueue(data) }
    }

    private func consumeSSE(_ bytes: URLSession.AsyncBytes, cursor: inout SSECursor, responseID: JsonRpcId?) async throws -> Bool {
        try await withTaskCancellationHandler {
            try checkOpen()
            do {
                return try await consumeSSEBytes(bytes, cursor: &cursor, responseID: responseID)
            } catch {
                // Releasing AsyncBytes alone can leave an HTTP response open.
                bytes.task.cancel()
                throw error
            }
        } onCancel: {
            bytes.task.cancel()
        }
    }

    private func consumeSSEBytes(_ bytes: URLSession.AsyncBytes, cursor: inout SSECursor, responseID: JsonRpcId?) async throws -> Bool {
        var event = SSEEvent()
        var eventBytes = 0
        var rawLine = Data()
        var skipLeadingLF = false
        func processLine(_ rawLine: Data) throws -> Bool {
            if closed || Task.isCancelled { return false }
            sseScannedByteCount += rawLine.count
            let line = String(decoding: rawLine, as: UTF8.self)
            if line.isEmpty {
                if try dispatch(event, cursor: &cursor, responseID: responseID) { return true }
                event = SSEEvent()
                eventBytes = 0
                return false
            }
            if line.hasPrefix(":") { return false }
            let split = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let field = String(split[0])
            var value = split.count > 1 ? String(split[1]) : ""
            if value.first == " " { value.removeFirst() }
            switch field {
            case "data":
                eventBytes += value.utf8.count + (event.dataLines.isEmpty ? 0 : 1)
                guard eventBytes <= maxMessageBytes else { throw sseLimitError() }
                event.dataLines.append(value)
            case "event": event.name = value
            case "id" where !value.contains("\0"):
                event.id = value
                cursor.lastEventID = value
            case "retry":
                if let milliseconds = UInt64(value) { cursor.retry = .milliseconds(milliseconds) }
            default: break
            }
            return false
        }
        for try await byte in bytes {
            sseScannedByteCount += 1
            if skipLeadingLF {
                skipLeadingLF = false
                if byte == UInt8(ascii: "\n") { continue }
            }
            if byte == UInt8(ascii: "\r") || byte == UInt8(ascii: "\n") {
                if try processLine(rawLine) { return true }
                rawLine.removeAll(keepingCapacity: true)
                if byte == UInt8(ascii: "\r") { skipLeadingLF = true }
            } else {
                rawLine.append(byte)
                guard rawLine.count <= maxMessageBytes else { throw sseLimitError() }
            }
        }
        if !rawLine.isEmpty, try processLine(rawLine) { return true }
        return try dispatch(event, cursor: &cursor, responseID: responseID)
    }

    private func sseLimitError() -> McpTransportError {
        .invalidResponse("MCP SSE event exceeds \(maxMessageBytes) bytes")
    }

    private func dispatch(_ event: SSEEvent, cursor: inout SSECursor, responseID: JsonRpcId?) throws -> Bool {
        guard !event.dataLines.isEmpty else { return false }
        cursor.received = true
        let payload = event.dataLines.joined(separator: "\n")
        guard !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              event.name == nil || event.name == "message" else { return false }
        guard let data = payload.data(using: .utf8) else { return false }
        let object = try JSONSerialization.jsonObject(with: data)
        guard let dictionary = object as? [String: Any] else { return false }
        enqueue(data)
        if let responseID,
           dictionary["method"] == nil,
           dictionary["result"] != nil || dictionary["error"] != nil,
           let id = try? JSONDecoder().decode(SSEMessageID.self, from: data).id {
            return id.normalizedOwnRequestID == responseID.normalizedOwnRequestID
        }
        return false
    }

    private func reconnectDelay(attempt: Int, serverDelay: Duration?) -> Duration {
        if let serverDelay { return serverDelay }
        let multiplier = 1 << min(attempt, 20)
        return min(reconnect.initialDelay * multiplier, reconnect.maxDelay)
    }

    private static func isRetryable(_ error: any Error) -> Bool {
        if let http = error as? McpHTTPError { return http.status == 408 || http.status == 429 || http.status >= 500 }
        if error is McpAuthRequiredError || error is McpSessionExpiredError || error is McpTransportError { return false }
        return error is URLError
    }

    private static func contentType(_ response: HTTPURLResponse) -> String? {
        response.value(forHTTPHeaderField: "Content-Type")?.split(separator: ";", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
    }

    private static func idValue(_ id: JsonRpcId) -> Any {
        switch id {
        case .integer(let value): value
        case .number(let value): value
        case .string(let value): value
        }
    }
}

struct McpOutgoingMessageInfo: Decodable {
    let id: JsonRpcId?
    let method: String?
    let name: String?

    var isRequest: Bool { id != nil && method != nil }

    var standardHeaders: [String: String] {
        guard let method else { return [:] }
        var headers = ["Mcp-Method": method]
        headers["Mcp-Name"] = name.map(mcpEncodedHeaderValue)
        return headers
    }

    private enum CodingKeys: CodingKey { case id, method, params }
    private enum ParamKeys: CodingKey { case name, uri }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(JsonRpcId.self, forKey: .id)
        method = try values.decodeIfPresent(String.self, forKey: .method)
        let key: ParamKeys
        switch method {
        case "tools/call", "prompts/get": key = .name
        case "resources/read": key = .uri
        default:
            name = nil
            return
        }
        let params = try? values.nestedContainer(keyedBy: ParamKeys.self, forKey: .params)
        name = try? params?.decode(String.self, forKey: key)
    }
}

private struct SSEMessageID: Decodable {
    let id: JsonRpcId?
}

private struct SSECursor {
    var lastEventID: String?
    var retry: Duration?
    var received = false
}

private struct SSEEvent {
    var name: String?
    var id: String?
    var dataLines: [String] = []
}
