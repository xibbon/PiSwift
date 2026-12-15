import Foundation
import CoreFoundation
import PiSwiftSchema
import PiSwiftTelemetry

/// Tool choice for the canonical `pi-messages` API.
public enum PiMessagesToolChoice: Sendable, Equatable {
    case auto
    case none
    case required
    case function(String)

    public init(_ choice: ToolChoice) {
        switch choice {
        case .auto: self = .auto
        case .none: self = .none
        }
    }

    func toOrderedJSON() -> OrderedJSON {
        switch self {
        case .auto: return .string("auto")
        case .none: return .string("none")
        case .required: return .string("required")
        case .function(let name):
            return .object([
                ("type", .string("function")),
                ("function", .object([("name", .string(name))])),
            ])
        }
    }
}

/// Options for the canonical `pi-messages` streaming API.
public struct PiMessagesOptions: ClientIdentityOptions {
    public var env: [String: String]?
    public var temperature: Double?
    public var maxTokens: Int?
    public var signal: CancellationToken?
    public var telemetry: (any TelemetrySpan)?
    public var identity: ClientIdentity?
    public var apiKey: String?
    public var httpClient: (any ProviderHTTPClient)?
    public var cacheRetention: CacheRetention?
    public var sessionId: String?
    public var headers: ProviderHeaders?
    public var onPayload: PayloadHandler?
    public var onResponse: ResponseHandler?
    public var onProviderStreamEvent: ProviderStreamEventHandler?
    public var timeoutMs: Int?
    public var maxRetries: Int?
    public var maxRetryDelayMs: Int?
    public var metadata: [String: AnyCodable]?
    public var reasoning: ThinkingLevel?
    public var toolChoice: PiMessagesToolChoice?
    /// Ask the backend for debug metadata (appends `?debug=1`).
    public var debug: Bool?

    public init(
        env: [String: String]? = nil,
        temperature: Double? = nil,
        maxTokens: Int? = nil,
        signal: CancellationToken? = nil,
        telemetry: (any TelemetrySpan)? = nil,
        identity: ClientIdentity? = nil,
        apiKey: String? = nil,
        httpClient: (any ProviderHTTPClient)? = nil,
        cacheRetention: CacheRetention? = nil,
        sessionId: String? = nil,
        headers: ProviderHeaders? = nil,
        onPayload: PayloadHandler? = nil,
        onResponse: ResponseHandler? = nil,
        onProviderStreamEvent: ProviderStreamEventHandler? = nil,
        timeoutMs: Int? = nil,
        maxRetries: Int? = nil,
        maxRetryDelayMs: Int? = nil,
        metadata: [String: AnyCodable]? = nil,
        reasoning: ThinkingLevel? = nil,
        toolChoice: PiMessagesToolChoice? = nil,
        debug: Bool? = nil
    ) {
        self.env = env
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.signal = signal
        self.telemetry = telemetry
        self.identity = identity
        self.apiKey = apiKey
        self.httpClient = httpClient
        self.cacheRetention = cacheRetention
        self.sessionId = sessionId
        self.headers = headers
        self.onPayload = onPayload
        self.onResponse = onResponse
        self.onProviderStreamEvent = onProviderStreamEvent
        self.timeoutMs = timeoutMs
        self.maxRetries = maxRetries
        self.maxRetryDelayMs = maxRetryDelayMs
        self.metadata = metadata
        self.reasoning = reasoning
        self.toolChoice = toolChoice
        self.debug = debug
    }

    init(_ options: StreamOptions) {
        self.init(
            env: options.env,
            temperature: options.temperature,
            maxTokens: options.maxTokens,
            signal: options.signal,
            telemetry: options.telemetry,
            identity: options.identity,
            apiKey: options.apiKey,
            httpClient: options.httpClient,
            cacheRetention: options.cacheRetention,
            sessionId: options.sessionId,
            headers: options.headers,
            onPayload: options.onPayload,
            onResponse: options.onResponse,
            onProviderStreamEvent: options.onProviderStreamEvent,
            timeoutMs: options.timeoutMs,
            maxRetries: options.maxRetries,
            maxRetryDelayMs: options.maxRetryDelayMs,
            metadata: options.metadata,
            debug: options.debug
        )
    }
}

/// Impact summary of a server-side message rewrite (e.g. a gateway policy).
public struct PiMessagesRewriteImpact: Sendable, Codable, Equatable {
    public var policyId: String
    public var policyVersion: Int
    public var changed: Bool
    public var tokenCountChange: Int
    public var messageCountChange: Int
    public var systemPromptChanged: Bool

    public init(
        policyId: String,
        policyVersion: Int,
        changed: Bool,
        tokenCountChange: Int,
        messageCountChange: Int,
        systemPromptChanged: Bool
    ) {
        self.policyId = policyId
        self.policyVersion = policyVersion
        self.changed = changed
        self.tokenCountChange = tokenCountChange
        self.messageCountChange = messageCountChange
        self.systemPromptChanged = systemPromptChanged
    }
}

/// Non-2xx HTTP error returned by a `pi-messages` backend, carrying structured diagnostic details.
public struct PiMessagesResponseError: Error, LocalizedError, Sendable {
    public let message: String
    public let code: String?
    public let diagnosticDetails: [String: AnyCodable]

    public var errorDescription: String? { message }

    public init(message: String, code: String? = nil, diagnosticDetails: [String: AnyCodable]) {
        self.message = message
        self.code = code
        self.diagnosticDetails = diagnosticDetails
    }
}

private struct PiMessagesFailure: Error, LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

private func piMessagesTruncateDiagnostic(_ value: String) -> String {
    let maxUnits = 8192
    let units = value.utf16
    guard units.count > maxUnits else { return value }
    return String(decoding: units.prefix(maxUnits), as: UTF16.self) + "…"
}

private func parsePiMessagesErrorObject(_ body: String) -> [String: Any]? {
    guard let data = body.data(using: .utf8),
          let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let errorObject = parsed["error"] as? [String: Any] else {
        return nil
    }
    return errorObject
}

private func createPiMessagesResponseError(
    model: Model,
    url: URL,
    statusCode: Int,
    body: String
) -> PiMessagesResponseError {
    let errorObject = parsePiMessagesErrorObject(body)
    let statusText = HTTPURLResponse.localizedString(forStatusCode: statusCode)
    let parsedMessage = errorObject?["message"] as? String
    let code = errorObject?["code"] as? String
    let suffix = parsedMessage ?? body
    let codeSuffix = code.map { " (\($0))" } ?? ""
    let message = "\(statusCode) \(statusText): \(suffix)\(codeSuffix)"

    var details: [String: AnyCodable] = [
        "version": AnyCodable(1),
        "provider": AnyCodable(model.provider),
        "model": AnyCodable(model.id),
        "url": AnyCodable(url.absoluteString),
        "status": AnyCodable(statusCode),
        "statusText": AnyCodable(statusText),
        "timestampMs": AnyCodable(Int64(Date().timeIntervalSince1970 * 1000)),
    ]
    if let errorObject {
        details["error"] = AnyCodable(errorObject)
    } else {
        details["body"] = AnyCodable(piMessagesTruncateDiagnostic(body))
    }
    return PiMessagesResponseError(message: message, code: code, diagnosticDetails: details)
}

private func piMessagesResolveCacheRetention(_ retention: CacheRetention?, env: [String: String]?) -> CacheRetention? {
    if let retention { return retention }
    return getProviderEnvValue("PI_CACHE_RETENTION", env: env) == "long" ? .long : nil
}

private func appendPiMessagesDiagnostic(_ message: inout AssistantMessage, _ diagnostic: AssistantMessageDiagnostic) {
    if message.diagnostics == nil {
        message.diagnostics = [diagnostic]
    } else {
        message.diagnostics?.append(diagnostic)
    }
}

private func appendRewriteDiagnostic(_ message: inout AssistantMessage, rewrite: [String: Any]?) {
    guard let rewrite else { return }
    appendPiMessagesDiagnostic(
        &message,
        AssistantMessageDiagnostic(
            type: "pi_messages_rewrite",
            details: rewrite.mapValues(AnyCodable.init)
        )
    )
}

private func describeInvalidContentIndex(_ raw: Any?) -> String {
    guard let raw else { return "null" }
    if let data = try? JSONSerialization.data(withJSONObject: raw, options: [.fragmentsAllowed]),
       let text = String(data: data, encoding: .utf8) {
        return text
    }
    return String(describing: raw)
}

private func validateContentIndex(
    _ raw: Any?,
    eventType: String,
    contentCount: Int
) throws -> Int {
    let limit = eventType.hasSuffix("_start") ? contentCount : contentCount - 1
    guard let number = raw as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID() else {
        throw PiMessagesFailure(message: "Invalid contentIndex \(describeInvalidContentIndex(raw)) in pi-messages \(eventType) event")
    }
    let doubleValue = number.doubleValue
    guard doubleValue.isFinite,
          doubleValue.rounded() == doubleValue,
          doubleValue >= 0,
          doubleValue <= Double(limit) else {
        throw PiMessagesFailure(message: "Invalid contentIndex \(describeInvalidContentIndex(raw)) in pi-messages \(eventType) event")
    }
    return Int(doubleValue)
}

private func piMessagesNumberJSON(_ value: Double) -> OrderedJSON {
    .number(javaScriptNumberText(value))
}

private func buildPiMessagesPayload(
    model: Model,
    context: TranscriptContext,
    options: PiMessagesOptions
) -> OrderedJSON {
    var optionEntries: [(String, OrderedJSON)] = []
    if let temperature = options.temperature {
        optionEntries.append(("temperature", piMessagesNumberJSON(temperature)))
    }
    if let maxTokens = options.maxTokens {
        optionEntries.append(("maxTokens", .number(String(maxTokens))))
    }
    if let reasoning = options.reasoning {
        optionEntries.append(("reasoning", .string(reasoning.rawValue)))
    }
    if let retention = piMessagesResolveCacheRetention(options.cacheRetention, env: options.env) {
        optionEntries.append(("cacheRetention", .string(retention.rawValue)))
    }
    if let sessionId = options.sessionId {
        optionEntries.append(("sessionId", .string(sessionId)))
    }
    if let toolChoice = options.toolChoice {
        optionEntries.append(("toolChoice", toolChoice.toOrderedJSON()))
    }
    return .object([
        ("model", .string(model.id)),
        ("context", transcriptContextToOrderedJSON(context)),
        ("options", .object(optionEntries)),
    ])
}

private struct PiMessagesEventConverter {
    var partial: AssistantMessage
    var toolArguments: [Int: ToolCallArgumentsStream] = [:]

    init(model: Model) {
        self.partial = AssistantMessage(
            content: [],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
            stopReason: .pending,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000)
        )
    }

    mutating func convert(_ event: [String: Any], ordered: OrderedJSON?) throws -> AssistantMessageEvent {
        guard let eventType = event["type"] as? String else {
            throw PiMessagesFailure(message: "Missing event type in pi-messages stream")
        }

        var contentIndex: Int?
        if event.keys.contains("contentIndex") {
            contentIndex = try validateContentIndex(
                event["contentIndex"],
                eventType: eventType,
                contentCount: partial.content.count
            )
        }

        switch eventType {
        case "start":
            return .start(partial: partial)

        case "text_start":
            let index = try contentIndex ?? validateContentIndex(nil, eventType: eventType, contentCount: partial.content.count)
            setBlock(.text(TextContent(text: "")), at: index)
            return .textStart(contentIndex: index, partial: partial)

        case "text_delta":
            let index = try contentIndex ?? validateContentIndex(nil, eventType: eventType, contentCount: partial.content.count)
            let delta = event["delta"] as? String ?? ""
            if case .text(var block) = partial.content[index] {
                block.text += delta
                partial.content[index] = .text(block)
            }
            return .textDelta(contentIndex: index, delta: delta, partial: partial)

        case "text_end":
            let index = try contentIndex ?? validateContentIndex(nil, eventType: eventType, contentCount: partial.content.count)
            let content = event["content"] as? String ?? ""
            let signature = event["contentSignature"] as? String
            if case .text(var block) = partial.content[index] {
                block.text = content
                block.textSignature = signature
                partial.content[index] = .text(block)
            } else {
                partial.content[index] = .text(TextContent(text: content, textSignature: signature))
            }
            return .textEnd(contentIndex: index, content: content, partial: partial)

        case "thinking_start":
            let index = try contentIndex ?? validateContentIndex(nil, eventType: eventType, contentCount: partial.content.count)
            setBlock(.thinking(ThinkingContent(thinking: "")), at: index)
            return .thinkingStart(contentIndex: index, partial: partial)

        case "thinking_delta":
            let index = try contentIndex ?? validateContentIndex(nil, eventType: eventType, contentCount: partial.content.count)
            let delta = event["delta"] as? String ?? ""
            if case .thinking(var block) = partial.content[index] {
                block.thinking += delta
                partial.content[index] = .thinking(block)
            }
            return .thinkingDelta(contentIndex: index, delta: delta, partial: partial)

        case "thinking_end":
            let index = try contentIndex ?? validateContentIndex(nil, eventType: eventType, contentCount: partial.content.count)
            let content = event["content"] as? String ?? ""
            let signature = event["contentSignature"] as? String
            let redacted = jsonBoolean(event["redacted"])
            if case .thinking(var block) = partial.content[index] {
                block.thinking = content
                block.thinkingSignature = signature
                block.redacted = redacted
                partial.content[index] = .thinking(block)
            } else {
                partial.content[index] = .thinking(ThinkingContent(
                    thinking: content,
                    thinkingSignature: signature,
                    redacted: redacted
                ))
            }
            return .thinkingEnd(contentIndex: index, content: content, partial: partial)

        case "toolcall_start":
            let index = try contentIndex ?? validateContentIndex(nil, eventType: eventType, contentCount: partial.content.count)
            let id = event["id"] as? String ?? ""
            let toolName = event["toolName"] as? String ?? ""
            setBlock(.toolCall(ToolCall(id: id, name: toolName, arguments: [:])), at: index)
            toolArguments[index] = ToolCallArgumentsStream()
            return .toolCallStart(contentIndex: index, partial: partial)

        case "toolcall_delta":
            let index = try contentIndex ?? validateContentIndex(nil, eventType: eventType, contentCount: partial.content.count)
            let delta = event["delta"] as? String ?? ""
            if let stream = toolArguments[index], case .toolCall(var call) = partial.content[index] {
                call.arguments = stream.append(delta)
                partial.content[index] = .toolCall(call)
            }
            return .toolCallDelta(contentIndex: index, delta: delta, partial: partial)

        case "toolcall_end":
            let index = try contentIndex ?? validateContentIndex(nil, eventType: eventType, contentCount: partial.content.count)
            guard let rawToolCall = event["toolCall"] as? [String: Any],
                  case .toolCall(let parsedToolCall) = contentBlockFromJSONObject(rawToolCall, ordered: ordered?["toolCall"]) else {
                throw PiMessagesFailure(message: "Invalid toolCall in pi-messages toolcall_end event")
            }
            partial.content[index] = .toolCall(parsedToolCall)
            toolArguments.removeValue(forKey: index)
            return .toolCallEnd(contentIndex: index, toolCall: parsedToolCall, partial: partial)

        case "done":
            let reason = (event["reason"] as? String).flatMap(StopReason.init(rawValue:)) ?? .stop
            partial.stopReason = reason
            if let usageDict = event["usage"] as? [String: Any] {
                partial.usage = usageFromJSONObject(usageDict)
            }
            partial.responseId = event["responseId"] as? String
            if let responseModel = event["responseModel"] as? String {
                partial.responseModel = responseModel
            }
            if let providerThinkingLevel = event["providerThinkingLevel"] as? String {
                partial.providerThinkingLevel = providerThinkingLevel
            }
            appendRewriteDiagnostic(&partial, rewrite: event["rewrite"] as? [String: Any])
            return .done(reason: reason, message: partial)

        case "error":
            let reason = (event["reason"] as? String).flatMap(StopReason.init(rawValue:)) ?? .error
            partial.stopReason = reason
            if let usageDict = event["usage"] as? [String: Any] {
                partial.usage = usageFromJSONObject(usageDict)
            }
            partial.errorMessage = event["errorMessage"] as? String
            partial.responseId = event["responseId"] as? String
            if let responseModel = event["responseModel"] as? String {
                partial.responseModel = responseModel
            }
            if let providerThinkingLevel = event["providerThinkingLevel"] as? String {
                partial.providerThinkingLevel = providerThinkingLevel
            }
            appendRewriteDiagnostic(&partial, rewrite: event["rewrite"] as? [String: Any])
            return .error(reason: reason, error: partial)

        default:
            throw PiMessagesFailure(message: "Unknown pi-messages event type: \(eventType)")
        }
    }

    private mutating func setBlock(_ block: ContentBlock, at index: Int) {
        if index == partial.content.count {
            partial.content.append(block)
        } else {
            partial.content[index] = block
        }
    }
}

private func createPiMessagesErrorEvent(model: Model, error: Error, aborted: Bool) -> AssistantMessageEvent {
    let reason: StopReason = aborted ? .aborted : .error
    var message = AssistantMessage(
        content: [],
        api: model.api,
        provider: model.provider,
        model: model.id,
        usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
        stopReason: reason,
        errorMessage: error.localizedDescription,
        timestamp: Int64(Date().timeIntervalSince1970 * 1000)
    )
    if !aborted, let responseError = error as? PiMessagesResponseError {
        let diagError = DiagnosticErrorInfo(
            name: "PiMessagesResponseError",
            message: responseError.message,
            code: responseError.code.map { .string($0) }
        )
        appendPiMessagesDiagnostic(
            &message,
            AssistantMessageDiagnostic(
                type: "pi_messages_response_failure",
                details: responseError.diagnosticDetails,
                error: diagError
            )
        )
    }
    return .error(reason: reason, error: message)
}

/// Stream responses from a `pi-messages` backend (`POST <baseUrl>/messages`).
public func streamPiMessages(
    model: Model,
    context: TranscriptContext,
    options: PiMessagesOptions? = nil
) -> AssistantMessageEventStream {
    let stream = AssistantMessageEventStream()
    let opts = options ?? PiMessagesOptions()

    Task {
        var converter = PiMessagesEventConverter(model: model)
        do {
            guard let apiKey = opts.apiKey, !apiKey.isEmpty else {
                throw PiMessagesFailure(message: "No API key provided for provider \"\(model.provider)\"")
            }

            let trimmedBase = model.baseUrl.replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression)
            guard var components = URLComponents(string: "\(trimmedBase)/messages") else {
                throw PiMessagesFailure(message: "Invalid base URL for provider \"\(model.provider)\": \(model.baseUrl)")
            }
            if opts.debug == true {
                var items = components.queryItems ?? []
                items.removeAll { $0.name == "debug" }
                items.append(URLQueryItem(name: "debug", value: "1"))
                components.queryItems = items
            }
            guard let url = components.url else {
                throw PiMessagesFailure(message: "Invalid URL for provider \"\(model.provider)\"")
            }

            let payload = buildPiMessagesPayload(model: model, context: context, options: opts)
            let rawBody = Data(payload.serialized(escapeSlashes: false).utf8)
            let finalBody = try await transformPayload(opts.onPayload, data: rawBody)

            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = finalBody
            if let timeoutMs = opts.timeoutMs {
                request.timeoutInterval = Double(timeoutMs) / 1000.0
            }
            applyProviderHeaders(
                identityHeaders(provider: model.provider, baseUrl: model.baseUrl, identity: opts.identity),
                to: &request
            )
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            applyProviderHeaders(opts.headers, to: &request)

            if opts.signal?.isCancelled == true || Task.isCancelled {
                throw StreamError.requestAborted
            }

            let client = opts.httpClient ?? DefaultProviderHTTPClient(env: opts.env)
            let response = try await client.send(request, timeoutPolicy: .responseHeadersOnly)

            if let onResponse = opts.onResponse {
                onResponse(ResponseSnapshot(statusCode: response.statusCode, headers: response.headers))
            }

            guard (200..<300).contains(response.statusCode) else {
                let data = try await collectProviderHTTPBody(response.body)
                let bodyText = String(decoding: data, as: UTF8.self)
                throw createPiMessagesResponseError(
                    model: model,
                    url: url,
                    statusCode: response.statusCode,
                    body: bodyText
                )
            }

            guard response.hasBody else {
                throw PiMessagesFailure(message: "\(model.provider) response has no body")
            }

            for try await frame in iterateSseEvents(body: response.body, signal: opts.signal) {
                let text = trimJavaScriptWhitespace(frame.data)
                if text.isEmpty || text == "[DONE]" {
                    continue
                }
                let data = Data(text.utf8)
                let parsed = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
                if parsed is NSNull {
                    continue
                }
                if let onProviderStreamEvent = opts.onProviderStreamEvent {
                    try await onProviderStreamEvent(AnyCodable(parsed), model)
                }
                guard let dict = parsed as? [String: Any] else {
                    throw PiMessagesFailure(message: "Invalid pi-messages event payload")
                }
                let ordered = try? OrderedJSON.parse(text)
                let event = try converter.convert(dict, ordered: ordered)
                stream.push(event)
                switch event {
                case .done, .error:
                    stream.end()
                    return
                default:
                    break
                }
            }

            throw PiMessagesFailure(message: "\(model.provider) stream ended without a terminal event")
        } catch {
            let aborted = opts.signal?.isCancelled == true || Task.isCancelled
            stream.push(createPiMessagesErrorEvent(model: model, error: error, aborted: aborted))
            stream.end()
        }
    }

    return stream
}

/// Stream responses from a `pi-messages` backend using `SimpleStreamOptions`.
public func streamSimplePiMessages(
    model: Model,
    context: TranscriptContext,
    options: SimpleStreamOptions? = nil
) -> AssistantMessageEventStream {
    let apiKey = options?.apiKey ?? getEnvApiKey(provider: model.provider, env: options?.env)
    let mapped = PiMessagesOptions(
        env: options?.env,
        temperature: options?.temperature,
        maxTokens: options?.maxTokens,
        signal: options?.signal,
        telemetry: options?.telemetry,
        identity: options?.identity,
        apiKey: apiKey,
        httpClient: options?.httpClient,
        cacheRetention: options?.cacheRetention,
        sessionId: options?.sessionId,
        headers: options?.headers,
        onPayload: options?.onPayload,
        onResponse: options?.onResponse,
        onProviderStreamEvent: options?.onProviderStreamEvent,
        timeoutMs: options?.timeoutMs,
        maxRetries: options?.maxRetries,
        maxRetryDelayMs: options?.maxRetryDelayMs,
        metadata: options?.metadata,
        reasoning: options?.reasoning,
        toolChoice: options?.toolChoice.map(PiMessagesToolChoice.init),
        debug: options?.debug
    )
    return streamPiMessages(model: model, context: context, options: mapped)
}
