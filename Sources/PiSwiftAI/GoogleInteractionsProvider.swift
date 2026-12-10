import Foundation
import PiSwiftTelemetry

/// Options for the Google Interactions API.
public struct GoogleInteractionsOptions: ClientIdentityOptions {
    public enum ToolChoice: String, Sendable {
        case auto, none, any
    }

    public var env: [String: String]?
    public var temperature: Double?
    public var samplingParams: SamplingParams?
    public var maxTokens: Int?
    public var signal: CancellationToken?
    public var telemetry: (any TelemetrySpan)?
    public var identity: ClientIdentity?
    public var apiKey: String?
    public var httpClient: (any ProviderHTTPClient)?
    public var transport: Transport?
    public var cacheRetention: CacheRetention?
    public var sessionId: String?
    public var disableContinuation: Bool?
    public var headers: ProviderHeaders?
    public var toolChoice: ToolChoice?
    public var thinkingLevel: ResolvedGoogleThinkingLevel?
    public var onPayload: PayloadHandler?
    public var onResponse: ResponseHandler?
    public var onProviderStreamEvent: ProviderStreamEventHandler?
    public var timeoutMs: Int?
    public var websocketConnectTimeoutMs: Int?
    public var maxRetries: Int?
    public var maxRetryDelayMs: Int?
    public var metadata: [String: AnyCodable]?

    public init(
        env: [String: String]? = nil, temperature: Double? = nil,
        samplingParams: SamplingParams? = nil, maxTokens: Int? = nil,
        signal: CancellationToken? = nil, telemetry: (any TelemetrySpan)? = nil,
        identity: ClientIdentity? = nil, apiKey: String? = nil,
        httpClient: (any ProviderHTTPClient)? = nil, transport: Transport? = nil,
        cacheRetention: CacheRetention? = nil, sessionId: String? = nil,
        disableContinuation: Bool? = nil, headers: ProviderHeaders? = nil,
        toolChoice: ToolChoice? = nil, thinkingLevel: ResolvedGoogleThinkingLevel? = nil,
        onPayload: PayloadHandler? = nil, onResponse: ResponseHandler? = nil,
        onProviderStreamEvent: ProviderStreamEventHandler? = nil, timeoutMs: Int? = nil,
        websocketConnectTimeoutMs: Int? = nil, maxRetries: Int? = nil,
        maxRetryDelayMs: Int? = nil, metadata: [String: AnyCodable]? = nil
    ) {
        self.env = env
        self.temperature = temperature
        self.samplingParams = samplingParams
        self.maxTokens = maxTokens
        self.signal = signal
        self.telemetry = telemetry
        self.identity = identity
        self.apiKey = apiKey
        self.httpClient = httpClient
        self.transport = transport
        self.cacheRetention = cacheRetention
        self.sessionId = sessionId
        self.disableContinuation = disableContinuation
        self.headers = headers
        self.toolChoice = toolChoice
        self.thinkingLevel = thinkingLevel
        self.onPayload = onPayload
        self.onResponse = onResponse
        self.onProviderStreamEvent = onProviderStreamEvent
        self.timeoutMs = timeoutMs
        self.websocketConnectTimeoutMs = websocketConnectTimeoutMs
        self.maxRetries = maxRetries
        self.maxRetryDelayMs = maxRetryDelayMs
        self.metadata = metadata
    }

    init(_ options: StreamOptions) {
        self.init(env: options.env, temperature: options.temperature, samplingParams: options.samplingParams,
                  maxTokens: options.maxTokens, signal: options.signal, telemetry: options.telemetry,
                  identity: options.identity, apiKey: options.apiKey, httpClient: options.httpClient,
                  transport: options.transport, cacheRetention: options.cacheRetention, sessionId: options.sessionId,
                  disableContinuation: options.disableContinuation, headers: options.headers,
                  onPayload: options.onPayload, onResponse: options.onResponse,
                  onProviderStreamEvent: options.onProviderStreamEvent, timeoutMs: options.timeoutMs,
                  websocketConnectTimeoutMs: options.websocketConnectTimeoutMs, maxRetries: options.maxRetries,
                  maxRetryDelayMs: options.maxRetryDelayMs, metadata: options.metadata)
    }
}

private struct GoogleInteractionsFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

public func streamGoogleInteractions(
    model: Model, context: TranscriptContext, options: GoogleInteractionsOptions = GoogleInteractionsOptions()
) -> AssistantMessageEventStream {
    startGoogleInteractions(model: model, context: context, signal: options.signal) { options }
}

public func streamSimpleGoogleInteractions(
    model: Model, context: TranscriptContext, options: SimpleStreamOptions? = nil
) -> AssistantMessageEventStream {
    startGoogleInteractions(model: model, context: context, signal: options?.signal) {
        let requested = options?.reasoning.map(ModelThinkingLevel.init) ?? .off
        let level = clampThinkingLevel(model: model, requested: requested)
        let maxTokens = clampSimpleMaxTokensToContext(
            model: model, context: context, maxTokens: options?.maxTokens ?? model.maxTokens)
        return try GoogleInteractionsOptions(
            env: options?.env, maxTokens: maxTokens, signal: options?.signal, identity: options?.identity,
            httpClient: options?.httpClient, headers: options?.headers,
            toolChoice: options?.toolChoice.flatMap { GoogleInteractionsOptions.ToolChoice(rawValue: $0.rawValue) },
            thinkingLevel: level == .off ? nil : resolveGoogleThinkingLevel(model: model, level: level),
            onPayload: options?.onPayload, onResponse: options?.onResponse,
            onProviderStreamEvent: options?.onProviderStreamEvent, timeoutMs: options?.timeoutMs,
            maxRetries: options?.maxRetries, maxRetryDelayMs: options?.maxRetryDelayMs)
    }
}

private func startGoogleInteractions(
    model: Model, context: TranscriptContext, signal: CancellationToken?,
    options makeOptions: @escaping @Sendable () throws -> GoogleInteractionsOptions
) -> AssistantMessageEventStream {
    let stream = AssistantMessageEventStream()
    let worker = Task {
        var output = AssistantMessage(content: [], api: model.api, provider: model.provider, model: model.id,
            usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0), stopReason: .pending)
        do {
            let options = try makeOptions()
            let request = try await googleInteractionsRequest(model: model, context: context, options: options)
            let response = try await fetchGoogleInteraction(request, model: model, options: options)
            guard response.hasBody else {
                throw GoogleInteractionsFailure(message: "\(model.provider) response has no body")
            }
            try await consumeGoogleInteractions(body: response.body, model: model, output: &output,
                stream: stream, signal: signal, onProviderStreamEvent: options.onProviderStreamEvent)
        } catch {
            let aborted = signal?.isCancelled == true
            output.stopReason = aborted ? .aborted : .error
            output.errorMessage = aborted && error is CancellationError ? "Request was aborted" : providerErrorWithCause(error)
            stream.push(.error(reason: output.stopReason, error: output))
        }
    }
    if let signal {
        let removeHandler = signal.onCancel { worker.cancel() }
        Task {
            await worker.value
            removeHandler()
        }
    }
    return stream
}

private func googleInteractionsRequest(
    model: Model, context: TranscriptContext, options: GoogleInteractionsOptions
) async throws -> URLRequest {
    guard providerHeadersContain(options.headers, name: "authorization") else {
        throw GoogleInteractionsFailure(message: "No credentials for provider: \(model.provider)")
    }
    var base = model.baseUrl[...]
    while base.last == "/" { base = base.dropLast() }
    guard let url = URL(string: "\(base)/interactions:createPerUserQuota"), url.scheme != nil else {
        throw URLError(.badURL)
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    applyProviderHeaders(identityHeaders(provider: model.provider, baseUrl: model.baseUrl, identity: options.identity),
                         to: &request)
    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    applyProviderHeaders(options.headers, to: &request)

    let normalized = collapseSystemMessages(context)
    let systemInstruction = getInitialSystemMessage(normalized.messages).map(getSystemMessageText) ?? ""
    let messages = transformMessages(withoutInitialSystemMessage(normalized.messages), model: model)
    var payload: [String: Any] = ["model": model.id, "store": false, "stream": true,
                                  "input": googleInteractionSteps(messages)]
    if !systemInstruction.isEmpty { payload["system_instruction"] = systemInstruction }
    let tools = getCurrentTools(normalized.messages)
    var generation: [String: Any] = [:]
    if !tools.isEmpty {
        payload["tools"] = try tools.map { tool -> [String: Any] in
            ["type": "function", "name": tool.name, "description": tool.description,
             "parameters": try getJsonSchemaToolParameters(tool, strict: false).mapValues(\.jsonValue)]
        }
        generation["tool_choice"] = options.toolChoice?.rawValue
    }
    if let thinking = options.thinkingLevel {
        generation["thinking_level"] = thinking.rawValue
        generation["thinking_summaries"] = "auto"
    }
    generation["max_output_tokens"] = options.maxTokens
    if !generation.isEmpty { payload["generation_config"] = generation }
    request.httpBody = try await transformPayload(options.onPayload, jsonObject: payload)
    return request
}

private func fetchGoogleInteraction(
    _ request: URLRequest, model: Model, options: GoogleInteractionsOptions
) async throws -> ProviderHTTPResponse {
    let client = options.httpClient ?? DefaultProviderHTTPClient(env: options.env)
    return try await retryProviderRequest(maxRetries: options.maxRetries, maxRetryDelayMs: options.maxRetryDelayMs,
                                          signal: options.signal, retryTransportErrors: false) {
        let response = try await googleInteractionHeaders(client: client, request: request, timeoutMs: options.timeoutMs)
        options.onResponse?(ResponseSnapshot(statusCode: response.statusCode, headers: response.headers))
        guard (200..<300).contains(response.statusCode) else {
            let data = try await collectProviderHTTPBody(response.body)
            let failure = classifyGoogleInteractionsError(status: response.statusCode, headers: response.headers,
                body: String(decoding: data, as: UTF8.self), modelId: model.id)
            if failure.final { throw GoogleInteractionsFailure(message: failure.message) }
            throw StreamError.providerRequest(statusCode: response.statusCode, headers: response.headers, message: failure.message)
        }
        return response
    }
}

private func googleInteractionHeaders(
    client: any ProviderHTTPClient, request: URLRequest, timeoutMs: Int?
) async throws -> ProviderHTTPResponse {
    guard let timeoutMs, timeoutMs > 0 else {
        return try await client.send(request, timeoutPolicy: .responseHeadersOnly)
    }
    let deadline = CancellationToken()
    let timer = Task {
        try await Task.sleep(for: .milliseconds(timeoutMs))
        deadline.cancel()
    }
    defer { timer.cancel() }
    do {
        return try await runAbortable(signal: deadline) {
            try await client.send(request, timeoutPolicy: .responseHeadersOnly)
        }
    } catch StreamError.requestAborted where deadline.isCancelled {
        throw GoogleInteractionsFailure(message: "Google response headers timed out after \(timeoutMs)ms")
    }
}

private func googleInteractionSteps(_ messages: [Message]) -> [[String: Any]] {
    var steps: [[String: Any]] = []
    var textParts: [[String: Any]] = []
    func appendStep(_ step: [String: Any]) {
        if !textParts.isEmpty {
            steps.append(["type": "model_output", "content": textParts])
            textParts.removeAll()
        }
        steps.append(step)
    }
    for message in messages {
        switch message {
        case .system: continue
        case .user(let user):
            let content: [[String: Any]]
            switch user.content {
            case .text(let text): content = [["type": "text", "text": text]]
            case .blocks(let blocks): content = blocks.compactMap(googleInteractionContent)
            }
            if !content.isEmpty { appendStep(["type": "user_input", "content": content]) }
        case .assistant(let assistant):
            var signed = false
            for block in assistant.content {
                switch block {
                case .thinking(let thought):
                    var step: [String: Any] = ["type": "thought"]
                    if let signature = thought.thinkingSignature, !signature.isEmpty {
                        step["signature"] = signature
                        signed = true
                    }
                    if !trimJavaScriptWhitespace(thought.thinking).isEmpty {
                        step["summary"] = [["type": "text", "text": thought.thinking]]
                    }
                    appendStep(step)
                case .text(let text):
                    if !text.text.isEmpty { textParts.append(["type": "text", "text": text.text]) }
                case .toolCall(let call):
                    if !signed {
                        appendStep(["type": "thought", "signature": "skip_thought_signature_validator"])
                        signed = true
                    }
                    appendStep(["type": "function_call", "id": call.id, "name": call.name,
                                "arguments": call.arguments.mapValues(\.jsonValue)])
                case .image: continue
                }
            }
        case .toolResult(let tool):
            let text = tool.content.compactMap { block -> String? in
                if case .text(let text) = block { return text.text }
                return nil
            }.joined(separator: "\n")
            var images = tool.content.compactMap { block -> [String: Any]? in
                guard case .image = block else { return nil }
                return googleInteractionContent(block)
            }
            var step: [String: Any] = ["type": "function_result", "call_id": tool.toolCallId, "name": tool.toolName]
            if images.isEmpty {
                step["result"] = text
            } else {
                if !text.isEmpty { images.insert(["type": "text", "text": text], at: 0) }
                step["result"] = images
            }
            if tool.isError { step["is_error"] = true }
            appendStep(step)
        }
    }
    if !textParts.isEmpty { steps.append(["type": "model_output", "content": textParts]) }
    return steps
}

private func googleInteractionContent(_ block: ContentBlock) -> [String: Any]? {
    switch block {
    case .text(let text): ["type": "text", "text": text.text]
    case .image(let image): ["type": "image", "mime_type": image.mimeType, "data": image.data]
    case .thinking, .toolCall: nil
    }
}
