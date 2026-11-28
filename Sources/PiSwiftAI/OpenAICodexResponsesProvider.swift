import Foundation

public func streamOpenAICodexResponses(
    model: Model,
    context: TranscriptContext,
    options: OpenAICodexResponsesOptions
) -> AssistantMessageEventStream {
    let transcript = resolveTranscript(context, supportsMidConvoSystemMessages: model.compat?.supportsMidConvoSystemMessages == true)
    let toolPlan = resolveTranscriptTools(transcript.messages, support: getResponsesToolSupport(model))
    let context = Context(systemPrompt: getInitialSystemMessage(transcript.messages).map(getSystemMessageText), messages: transcript.messages, tools: toolPlan.requestTools)
    let stream = AssistantMessageEventStream()

    Task {
        let configurationUpdateEffort = responsesConfigurationUpdateEffort(
            model: model, requestedEffort: options.reasoningEffort, apiKey: options.apiKey
        ) ?? (model.reasoning && options.reasoningEffort == nil && model.compat?.supportsMidConvoEffort == true
            ? mappedOffThinkingLevel(model: model) : nil)
        var output = AssistantMessage(
            content: [],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
            stopReason: .pending
        )
        output.providerThinkingLevel = configurationUpdateEffort

        do {
            let apiKey = options.apiKey ?? ""
            if apiKey.isEmpty {
                throw StreamError.missingApiKey(model.provider)
            }

            let baseHeaders = try buildOpenAICodexHeaders(
                baseHeaders: model.headers,
                additionalHeaders: options.headers,
                accessToken: apiKey,
                provider: model.provider,
                baseUrl: model.baseUrl,
                identity: options.identity
            )
            let accountId = baseHeaders["chatgpt-account-id"] ?? ""
            let cacheSessionId = codexCacheSessionId(options.sessionId, cacheRetention: options.cacheRetention)
            let codexSessionId = clampOpenAIPromptCacheKey(cacheSessionId)
            let headers = buildCodexSSEHeaders(baseHeaders: baseHeaders, sessionId: codexSessionId)

            let supportsGrammar = model.compat?.supportsOpenAIGrammarTools ?? false
            let grammarToolInputProperties = try createGrammarToolInputProperties(
                tools: responsesToolDeclarations(context),
                supportsOpenAIGrammarTools: supportsGrammar
            )
            var body: [String: Any] = [
                "model": model.id,
                "input": try convertCodexMessages(
                    model: model,
                    context: context,
                    grammarToolInputProperties: grammarToolInputProperties,
                    configurationUpdateEffort: configurationUpdateEffort
                ),
                "stream": true,
                "tool_choice": options.toolChoice.map(responsesToolChoicePayload) ?? "auto",
                "parallel_tool_calls": true,
            ]

            if let codexSessionId, !codexSessionId.isEmpty {
                body["prompt_cache_key"] = codexSessionId
            }

            if let serviceTier = options.serviceTier {
                body["service_tier"] = serviceTier.rawValue
            }

            if let temperature = options.temperature {
                body["temperature"] = temperature
            }
            if let tools = context.tools, !tools.isEmpty {
                body["tools"] = try convertCodexTools(
                    tools,
                    supportsStrictMode: model.compat?.supportsStrictMode ?? true,
                    supportsOpenAIGrammarTools: supportsGrammar
                )
            }

            // v0.70.3: default Codex Responses verbosity to .low when caller didn't specify.
            // Matches upstream default and produces shorter / faster responses.
            let requestOptions = OpenAICodexRequestOptions(
                reasoningEffort: options.reasoningEffort,
                reasoningSummary: options.reasoningSummary,
                textVerbosity: options.textVerbosity ?? .low,
                include: options.include
            )
            transformCodexRequestBody(&body, options: requestOptions, prompt: nil, model: model)
            if configurationUpdateEffort != nil {
                body["reasoning"] = ["effort": "medium", "summary": options.reasoningSummary?.rawValue ?? "auto"]
            }
            if let maxTokens = options.maxTokens, maxTokens != 0,
               model.compat?.supportsMaxOutputTokens != false {
                body["max_output_tokens"] = max(maxTokens, 16)
            }
            let requestData = try await transformPayload(options.onPayload, jsonObject: body)
            if let replacement = try JSONSerialization.jsonObject(with: requestData) as? [String: Any] {
                body = replacement
            }

            var currentBlockIndex: Int? = nil
            var currentBlockKind: String? = nil
            var currentToolCallPartial = ""
            var currentToolArgumentStream = ToolCallArgumentsStream()
            var currentGrammarInputProperty: String?
            var grammarInputBuffer = GrammarToolInputJsonBuffer()
            var hasStartedStream = false
            var pendingToolCallIndices: Set<Int> = []

            func startBlock(kind: String, block: ContentBlock) {
                output.content.append(block)
                currentBlockIndex = output.content.count - 1
                currentBlockKind = kind
                switch block {
                case .text:
                    stream.push(.textStart(contentIndex: currentBlockIndex!, partial: output))
                case .thinking:
                    stream.push(.thinkingStart(contentIndex: currentBlockIndex!, partial: output))
                case .toolCall:
                    pendingToolCallIndices.insert(currentBlockIndex!)
                    stream.push(.toolCallStart(contentIndex: currentBlockIndex!, partial: output))
                default:
                    break
                }
            }

            func updateTextDelta(_ delta: String) {
                guard let index = currentBlockIndex, currentBlockKind == "text",
                      case .text(var text) = output.content[index] else { return }
                text.text += delta
                output.content[index] = .text(text)
                stream.push(.textDelta(contentIndex: index, delta: delta, partial: output))
            }

            func updateThinkingDelta(_ delta: String) {
                guard let index = currentBlockIndex, currentBlockKind == "thinking",
                      case .thinking(var thinking) = output.content[index] else { return }
                thinking.thinking += delta
                output.content[index] = .thinking(thinking)
                stream.push(.thinkingDelta(contentIndex: index, delta: delta, partial: output))
            }

            func updateToolCallDelta(_ delta: String) {
                guard let index = currentBlockIndex, currentBlockKind == "toolCall",
                      case .toolCall(var tool) = output.content[index] else { return }
                tool.arguments = currentToolArgumentStream.append(delta)
                tool.argumentsJSON = nil
                output.content[index] = .toolCall(tool)
                stream.push(.toolCallDelta(contentIndex: index, delta: delta, partial: output))
            }

            func updateGrammarToolCallInput(_ nextInput: String, close: Bool, inputDelta: String? = nil) throws {
                guard let index = currentBlockIndex,
                      currentBlockKind == "toolCall",
                      let inputProperty = currentGrammarInputProperty,
                      case .toolCall(var tool) = output.content[index] else { return }
                let delta: String?
                if close {
                    delta = try closeGrammarToolInputJson(buffer: &grammarInputBuffer, inputProperty: inputProperty,
                                                          finalInput: nextInput)
                    currentToolCallPartial = nextInput
                } else if let inputDelta {
                    let piece = grammarInputBuffer.input.isEmpty && !currentToolCallPartial.isEmpty
                        ? currentToolCallPartial + inputDelta : inputDelta
                    delta = try appendGrammarToolInputJsonDelta(buffer: &grammarInputBuffer,
                                                               inputProperty: inputProperty, inputDelta: piece)
                    currentToolCallPartial += inputDelta
                } else {
                    return
                }
                tool.arguments = [inputProperty: AnyCodable(currentToolCallPartial)]
                tool.argumentsJSON = nil
                output.content[index] = .toolCall(tool)
                if let delta {
                    stream.push(.toolCallDelta(contentIndex: index, delta: delta, partial: output))
                }
            }

            func finishToolCallArguments(_ arguments: String) {
                guard let index = currentBlockIndex, currentBlockKind == "toolCall",
                      case .toolCall(var tool) = output.content[index] else { return }
                let previous = currentToolArgumentStream.text
                tool.arguments = currentToolArgumentStream.replace(arguments).arguments
                tool.argumentsJSON = nil
                output.content[index] = .toolCall(tool)
                if let delta = finalToolCallArgumentsDelta(previous: previous, final: arguments) {
                    stream.push(.toolCallDelta(contentIndex: index, delta: delta, partial: output))
                }
            }

            func startStreamIfNeeded() {
                guard !hasStartedStream else { return }
                hasStartedStream = true
                stream.push(.start(partial: output))
            }

            func processRawEvent(_ event: CodexRawEvent) throws {
                let rawEvent = event.object
                if options.signal?.isCancelled == true {
                    throw OpenAICodexStreamError.aborted
                }

                let eventType = rawEvent["type"] as? String ?? ""
                if eventType.isEmpty { return }

                switch eventType {
                case "response.created":
                    if let response = rawEvent["response"] as? [String: Any] {
                        output.responseId = response["id"] as? String ?? output.responseId
                    }
                case "response.output_item.added":
                    guard let item = rawEvent["item"] as? [String: Any],
                          let type = item["type"] as? String else { return }
                    if type == "reasoning" {
                        startBlock(kind: "thinking", block: .thinking(ThinkingContent(thinking: "")))
                    } else if type == "message" {
                        startBlock(kind: "text", block: .text(TextContent(text: "")))
                    } else if type == "function_call" {
                        let callId = item["call_id"] as? String ?? ""
                        let itemId = item["id"] as? String ?? ""
                        let name = item["name"] as? String ?? ""
                        let combinedId = "\(callId)|\(itemId)"
                        currentToolCallPartial = ""
                        currentToolArgumentStream = ToolCallArgumentsStream()
                        _ = currentToolArgumentStream.append(item["arguments"] as? String ?? "")
                        let toolCall = ToolCall(id: combinedId, name: name, arguments: [:], namespace: item["namespace"] as? String)
                        startBlock(kind: "toolCall", block: .toolCall(toolCall))
                    } else if type == "custom_tool_call" {
                        let callId = item["call_id"] as? String ?? ""
                        let itemId = item["id"] as? String ?? ""
                        let name = item["name"] as? String ?? ""
                        let input = item["input"] as? String ?? ""
                        let inputProperty = grammarToolInputProperties[name] ?? "input"
                        currentGrammarInputProperty = inputProperty
                        grammarInputBuffer = GrammarToolInputJsonBuffer()
                        currentToolCallPartial = input
                        var toolCall = ToolCall(
                            id: "\(callId)|\(itemId)",
                            name: name,
                            arguments: [inputProperty: AnyCodable(input)],
                            namespace: item["namespace"] as? String
                        )
                        toolCall.argumentsJSON = nil
                        startBlock(kind: "toolCall", block: .toolCall(toolCall))
                    }

                case "response.reasoning_summary_text.delta":
                    let delta = rawEvent["delta"] as? String ?? ""
                    if !delta.isEmpty {
                        updateThinkingDelta(delta)
                    }

                case "response.reasoning_summary_part.done":
                    updateThinkingDelta("\n\n")

                case "response.output_text.delta", "response.refusal.delta":
                    let delta = rawEvent["delta"] as? String ?? ""
                    if !delta.isEmpty {
                        updateTextDelta(delta)
                    }

                case "response.function_call_arguments.delta":
                    let delta = rawEvent["delta"] as? String ?? ""
                    if !delta.isEmpty {
                        updateToolCallDelta(delta)
                    }

                case "response.function_call_arguments.done":
                    let arguments = rawEvent["arguments"] as? String ?? ""
                    finishToolCallArguments(arguments)

                case "response.custom_tool_call_input.delta":
                    let delta = rawEvent["delta"] as? String ?? ""
                    try updateGrammarToolCallInput("", close: false, inputDelta: delta)

                case "response.custom_tool_call_input.done":
                    let input = rawEvent["input"] as? String ?? ""
                    try updateGrammarToolCallInput(input, close: true)

                case "response.output_item.done":
                    guard let item = rawEvent["item"] as? [String: Any],
                          let type = item["type"] as? String else { return }
                    if type == "reasoning", let index = currentBlockIndex, currentBlockKind == "thinking",
                       case .thinking(var thinking) = output.content[index] {
                        let summaryText = extractCodexReasoningSummary(item)
                        thinking.thinking = summaryText
                        if let signature = codexJsonString(from: item) {
                            thinking.thinkingSignature = signature
                        }
                        output.content[index] = .thinking(thinking)
                        stream.push(.thinkingEnd(contentIndex: index, content: thinking.thinking, partial: output))
                        currentBlockKind = nil
                        currentBlockIndex = nil
                    } else if type == "message", let index = currentBlockIndex, currentBlockKind == "text",
                              case .text(var text) = output.content[index] {
                        text.text = extractCodexMessageText(item)
                        text.textSignature = item["id"] as? String
                        output.content[index] = .text(text)
                        stream.push(.textEnd(contentIndex: index, content: text.text, partial: output))
                        currentBlockKind = nil
                        currentBlockIndex = nil
                    } else if type == "function_call" {
                        let callId = item["call_id"] as? String ?? ""
                        let itemId = item["id"] as? String ?? ""
                        let combinedId = "\(callId)|\(itemId)"
                        guard let index = currentBlockIndex,
                              case .toolCall(let existing) = output.content[index],
                              existing.id == combinedId else { return }
                        let name = item["name"] as? String ?? ""
                        let resolvedName = name.isEmpty ? existing.name : name
                        let namespace = item["namespace"] as? String ?? existing.namespace
                        let finalArguments: String
                        if let text = item["arguments"] as? String {
                            finalArguments = text.isEmpty ? currentToolArgumentStream.text : text
                        } else if let value = event.json?["item"]?["arguments"] {
                            finalArguments = javascriptPropertyOrder(value).serialized()
                        } else {
                            finalArguments = currentToolArgumentStream.text
                        }
                        var toolCall = ToolCall(id: combinedId, name: resolvedName, arguments: [:], namespace: namespace)
                        toolCall.finalizeArguments(from: finalArguments)
                        output.content[index] = .toolCall(toolCall)
                        stream.push(.toolCallEnd(contentIndex: index, toolCall: toolCall, partial: output))
                        pendingToolCallIndices.remove(index)
                        currentBlockKind = nil
                        currentBlockIndex = nil
                        currentToolCallPartial = ""
                    } else if type == "custom_tool_call" {
                        let combinedId = "\(item["call_id"] as? String ?? "")|\(item["id"] as? String ?? "")"
                        guard let index = currentBlockIndex,
                              case .toolCall(let existing) = output.content[index],
                              existing.id == combinedId else { return }
                        let input = item["input"] as? String ?? currentToolCallPartial
                        try updateGrammarToolCallInput(input, close: true)
                        if case .toolCall(var call) = output.content[index] {
                            call.namespace = item["namespace"] as? String ?? call.namespace
                            call.argumentsJSON = toolArgumentsToOrderedJSON(call.arguments)
                            output.content[index] = .toolCall(call)
                            stream.push(.toolCallEnd(contentIndex: index, toolCall: call, partial: output))
                        }
                        pendingToolCallIndices.remove(index)
                        currentBlockKind = nil
                        currentBlockIndex = nil
                        currentToolCallPartial = ""
                        currentGrammarInputProperty = nil
                    }

                case "response.completed", "response.done", "response.incomplete":
                    if let responseInfo = rawEvent["response"] as? [String: Any] {
                        output.responseId = responseInfo["id"] as? String ?? output.responseId
                        appendOpenAIReasoningRemovals(responseInfo["input_transformations"], to: &output)
                        if let endTurn = responseInfo["end_turn"] as? Bool { output.endTurn = endTurn }
                        if let usage = responseInfo["usage"] as? [String: Any] {
                            let cachedTokens = intValue(usage["input_tokens_details"], key: "cached_tokens") ?? 0
                            let inputTokens = intValue(usage, key: "input_tokens") ?? 0
                            let outputTokens = intValue(usage, key: "output_tokens") ?? 0
                            let totalTokens = intValue(usage, key: "total_tokens") ?? 0
                            let reasoningTokens = intValue(usage["output_tokens_details"], key: "reasoning_tokens")
                            output.usage = Usage(
                                input: max(0, inputTokens - cachedTokens),
                                output: outputTokens,
                                cacheRead: cachedTokens,
                                cacheWrite: 0,
                                reasoning: reasoningTokens,
                                totalTokens: totalTokens
                            )
                            calculateCost(model: model, usage: &output.usage)
                            let reportedTier = (responseInfo["service_tier"] as? String).flatMap(OpenAIServiceTier.init(rawValue:))
                            let resolvedTier: OpenAIServiceTier?
                            if reportedTier == .defaultTier && (options.serviceTier == .flex || options.serviceTier == .priority) {
                                resolvedTier = options.serviceTier
                            } else {
                                resolvedTier = reportedTier ?? options.serviceTier
                            }
                            applyServiceTierPricing(&output.usage, serviceTier: resolvedTier, model: model, includeFast: false)
                        }
                        if let status = responseInfo["status"] as? String {
                            let incompleteDetails = responseInfo["incomplete_details"] as? [String: Any]
                            let incompleteReason = incompleteDetails?["reason"] as? String
                            output.rawStopReason = incompleteReason.map { "\(status).\($0)" } ?? status
                            let result = mapCodexStopReason(status, incompleteReason: incompleteReason)
                            output.stopReason = result.stopReason
                            if let errorMessage = result.errorMessage {
                                output.errorMessage = errorMessage
                            }
                            if output.content.contains(where: { if case .toolCall = $0 { return true } else { return false } }),
                               output.stopReason == .stop {
                                output.stopReason = .toolUse
                            }
                        }
                    }

                case "error":
                    let nestedError = rawEvent["error"] as? [String: Any]
                    let code = rawEvent["code"] as? String ?? nestedError?["code"] as? String ?? ""
                    let message = rawEvent["message"] as? String ?? nestedError?["message"] as? String ?? ""
                    throw OpenAICodexStreamError.codedApiError(
                        code: code,
                        message: formatCodexErrorEvent(rawEvent, code: code, message: message)
                    )

                case "response.failed":
                    if let responseInfo = rawEvent["response"] as? [String: Any] {
                        output.rawStopReason = responseInfo["status"] as? String
                    }
                    let message = formatCodexFailure(rawEvent) ?? "Codex response failed"
                    throw OpenAICodexStreamError.apiError(message)

                default:
                    break
                }
            }

            if options.httpClient != nil,
               options.transport == .websocket || options.transport == .websocketCached {
                throw StreamError.unsupportedHTTPClient("OpenAI Codex WebSocket transport")
            }
            let transport: Transport = options.httpClient != nil ? .sse : (options.transport ?? .auto)
            // Upstream openai-codex-responses.ts:1568: only an explicit `websocket-cached` or `auto`
            // sends deltas with `previous_response_id`; an unset transport sends the full input.
            let useCachedContext = options.transport == .websocketCached || options.transport == .auto
            if transport != .sse {
                // Swift UUID generation can throw. Generate the ID only for a WebSocket request.
                let websocketRequestId = try codexWebSocketRequestId(sessionId: codexSessionId)
                let websocketHeaders = buildCodexWebSocketHeaders(baseHeaders: baseHeaders, requestId: websocketRequestId)
                var websocketStarted = false
                var retriedMissingContinuation = false
                var retriedConnectionLimit = false
                while true {
                    websocketStarted = false
                    do {
                        let lease = try await processCodexWebSocketStream(
                            url: codexWebSocketUrl(baseUrl: model.baseUrl),
                            body: body,
                            headers: websocketHeaders,
                            sessionId: cacheSessionId,
                            accountId: accountId,
                            signal: options.signal,
                            env: options.env,
                            websocketConnectTimeoutMs: options.websocketConnectTimeoutMs,
                            useCachedContext: useCachedContext,
                            onStart: {
                                websocketStarted = true
                                startStreamIfNeeded()
                            },
                            onEvent: { event in
                                do {
                                    try await emitProviderStreamEvent(object: event.object, model: model, handler: options.onProviderStreamEvent)
                                } catch {
                                    throw CodexProviderStreamEventCallbackError(cause: error)
                                }
                                try processRawEvent(event)
                            }
                        )

                        if options.signal?.isCancelled == true {
                            throw OpenAICodexStreamError.aborted
                        }
                        if output.stopReason == .pending {
                            throw OpenAICodexStreamError.apiError("\(model.provider) Responses stream ended without a stop reason")
                        }
                        if output.stopReason == .aborted {
                            throw OpenAICodexStreamError.aborted
                        }
                        if output.stopReason == .error {
                            throw OpenAICodexStreamError.apiError(output.errorMessage ?? "Provider returned an error stop reason")
                        }
                        if let message = unfinishedResponsesToolCallMessage(output: output, contentIndices: pendingToolCallIndices) {
                            throw OpenAICodexStreamError.apiError(message)
                        }

                        if useCachedContext, let responseId = output.responseId {
                            let replay = try convertCodexMessages(model: model,
                                context: Context(messages: [.assistant(output)]),
                                grammarToolInputProperties: grammarToolInputProperties)
                            (CodexWebSocketEnvironment.current?.cache ?? CodexWebSocketCache.shared).recordContinuation(lease,
                                fullBody: body, responseId: responseId,
                                responseItems: replay.compactMap { value in
                                    guard var item = value as? [String: Any] else { return nil }
                                    if item["type"] as? String == "function_call_output" ||
                                       item["type"] as? String == "custom_tool_call_output" { return nil }
                                    item.removeValue(forKey: "id")
                                    return item
                                })
                        }

                        stream.push(.done(reason: output.stopReason, message: output))
                        stream.end()
                        return
                    } catch {
                        if error is CodexProviderStreamEventCallbackError { throw error }
                        if shouldRetryMissingCodexContinuation(
                            error,
                            retried: &retriedMissingContinuation
                        ) {
                            output.content = []
                            output.responseId = nil
                            output.stopReason = .pending
                            output.rawStopReason = nil
                            output.errorMessage = nil
                            pendingToolCallIndices.removeAll()
                            continue
                        }
                        if !websocketStarted, !retriedConnectionLimit,
                           let codexError = error as? OpenAICodexStreamError,
                           case .codedApiError(let code, _) = codexError,
                           code == "websocket_connection_limit_reached" {
                            retriedConnectionLimit = true
                            output.content = []
                            output.responseId = nil
                            output.stopReason = .pending
                            output.rawStopReason = nil
                            output.errorMessage = nil
                            pendingToolCallIndices.removeAll()
                            continue
                        }
                        if transport == .websocket || websocketStarted {
                            throw error
                        }
                        break
                    }
                }
            }

            var request = URLRequest(url: codexResponsesUrl(baseUrl: model.baseUrl))
            request.timeoutInterval = Double(options.timeoutMs ?? 600_000) / 1000.0
            request.httpMethod = "POST"
            request.httpBody = requestData
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
            let retryRequest = request

            let client = options.httpClient ?? CodexWebSocketEnvironment.current?.sseClient
                ?? DefaultProviderHTTPClient(env: options.env)
            let response = try await retryProviderRequest(
                maxRetries: options.maxRetries,
                maxRetryDelayMs: options.maxRetryDelayMs,
                signal: options.signal,
                onErrorResponse: { snapshot in options.onResponse?(snapshot) }
            ) {
                let response = try await client.send(retryRequest)
                guard (200..<300).contains(response.statusCode) else {
                    let bodyData = try await collectProviderHTTPBody(response.body)
                    let rawHeaders = Dictionary(uniqueKeysWithValues: response.headers.map { (AnyHashable($0.key), $0.value as Any) })
                    let info = parseCodexError(statusCode: response.statusCode, headers: rawHeaders, body: bodyData)
                    throw StreamError.providerRequest(
                        statusCode: response.statusCode,
                        headers: response.headers,
                        message: info.friendlyMessage ?? info.message
                    )
                }
                return response
            }
            options.onResponse?(ResponseSnapshot(statusCode: response.statusCode, headers: response.headers))

            startStreamIfNeeded()
            for try await rawEvent in parseCodexSseStream(body: response.body) {
                do {
                    try await emitProviderStreamEvent(object: rawEvent.object, model: model, handler: options.onProviderStreamEvent)
                } catch {
                    throw CodexProviderStreamEventCallbackError(cause: error)
                }
                try processRawEvent(rawEvent)
            }

            if options.signal?.isCancelled == true {
                throw OpenAICodexStreamError.aborted
            }

            if output.stopReason == .pending {
                throw OpenAICodexStreamError.apiError("\(model.provider) Responses stream ended without a stop reason")
            }
            if output.stopReason == .aborted {
                throw OpenAICodexStreamError.aborted
            }
            if output.stopReason == .error {
                throw OpenAICodexStreamError.apiError(output.errorMessage ?? "Provider returned an error stop reason")
            }
            if let message = unfinishedResponsesToolCallMessage(output: output, contentIndices: pendingToolCallIndices) {
                throw OpenAICodexStreamError.apiError(message)
            }

            stream.push(.done(reason: output.stopReason, message: output))
            stream.end()
        } catch {
            output.stopReason = options.signal?.isCancelled == true ? .aborted : .error
            output.errorMessage = retryAwareErrorDescription(error)
            stream.push(.error(reason: output.stopReason, error: output))
            stream.end()
        }
    }

    return stream
}

func codexCacheSessionId(_ sessionId: String?, cacheRetention: CacheRetention?) -> String? {
    cacheRetention == CacheRetention.none ? nil : sessionId
}

private struct CodexProviderStreamEventCallbackError: Error, LocalizedError {
    let cause: Error

    var errorDescription: String? { cause.localizedDescription }
}

enum OpenAICodexStreamError: Error, LocalizedError {
    case aborted
    case unknown
    case invalidResponse
    case apiError(String)
    case codedApiError(code: String, message: String)

    var errorDescription: String? {
        switch self {
        case .aborted:
            return "Request was aborted"
        case .unknown:
            return "Codex response failed"
        case .invalidResponse:
            return "Codex response failed: invalid response"
        case .apiError(let message):
            return message
        case .codedApiError(_, let message):
            return message
        }
    }
}

func shouldRetryMissingCodexContinuation(_ error: Error, retried: inout Bool) -> Bool {
    guard !retried,
          let codexError = error as? OpenAICodexStreamError,
          case .codedApiError(let code, _) = codexError,
          code == "previous_response_not_found" else {
        return false
    }
    retried = true
    return true
}

private struct CodexErrorInfo {
    let message: String
    let status: Int
    let friendlyMessage: String?
}

private func codexResponsesUrl(baseUrl: String) -> URL {
    var trimmed = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
        trimmed = "https://chatgpt.com/backend-api"
    }
    if trimmed.hasSuffix("/responses") {
        return URL(string: trimmed)!
    }
    if trimmed.contains("/codex") {
        trimmed = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        return URL(string: trimmed + "/responses")!
    }
    let suffix = trimmed.hasSuffix("/") ? "codex/responses" : "/codex/responses"
    return URL(string: trimmed + suffix)!
}

private func codexWebSocketUrl(baseUrl: String) -> URL {
    let httpUrl = codexResponsesUrl(baseUrl: baseUrl)
    guard var components = URLComponents(url: httpUrl, resolvingAgainstBaseURL: false) else {
        return httpUrl
    }
    if components.scheme == "https" {
        components.scheme = "wss"
    } else if components.scheme == "http" {
        components.scheme = "ws"
    }
    return components.url ?? httpUrl
}

private let codexWebSocketBetaHeader = "responses_websockets=2026-02-06"
private let codexSessionWebSocketCacheTtl: TimeInterval = 5 * 60
private let codexSessionWebSocketMaxAge: TimeInterval = 45 * 60

func codexWebSocketShouldRotate(createdAt: Date, now: Date) -> Bool {
    now.timeIntervalSince(createdAt) >= codexSessionWebSocketMaxAge
}

struct CodexWebSocketCacheKey: Hashable, Sendable {
    let sessionId: String
    let accountId: String
}

func codexWebSocketCacheKey(sessionId: String, accountId: String) -> CodexWebSocketCacheKey {
    CodexWebSocketCacheKey(sessionId: sessionId, accountId: accountId)
}

struct CodexWebSocketLease: Sendable {
    let task: URLSessionWebSocketTask
    let cacheKey: CodexWebSocketCacheKey?
    let cached: Bool
    let continuation: CodexWebSocketContinuation?
}

struct CodexWebSocketContinuation: Sendable {
    let lastRequestBody: Data
    let lastResponseId: String
    let lastResponseItems: Data
}

protocol CodexWebSocketIO: Sendable {
    func send(task: URLSessionWebSocketTask, text: String) async throws
    func receive(task: URLSessionWebSocketTask) async throws -> URLSessionWebSocketTask.Message
}

struct CodexWebSocketEnvironment: Sendable {
    let cache: CodexWebSocketCache
    let io: any CodexWebSocketIO
    let sseClient: (any ProviderHTTPClient)?

    init(cache: CodexWebSocketCache, io: any CodexWebSocketIO,
         sseClient: (any ProviderHTTPClient)? = nil) {
        self.cache = cache
        self.io = io
        self.sseClient = sseClient
    }

    @TaskLocal static var current: CodexWebSocketEnvironment?
}

final class CodexWebSocketCache: Sendable {
    private struct Entry: Sendable {
        var task: URLSessionWebSocketTask
        var busy: Bool
        var idleTask: Task<Void, Never>?
        let createdAt: Date
        var continuation: CodexWebSocketContinuation?
    }

    static let shared: CodexWebSocketCache = {
        let cache = CodexWebSocketCache()
        _ = registerSessionResourceCleanup { sessionId in
            cache.close(sessionId: sessionId)
        }
        return cache
    }()

    private let entries = LockedState<[CodexWebSocketCacheKey: Entry]>([:])

    private let now: @Sendable () -> Date
    private let connectionFactory: (@Sendable () -> URLSessionWebSocketTask)?
    private let reusableOverride: (@Sendable (URLSessionWebSocketTask) -> Bool)?

    init(now: @escaping @Sendable () -> Date = Date.init,
         connectionFactory: (@Sendable () -> URLSessionWebSocketTask)? = nil,
         isReusable: (@Sendable (URLSessionWebSocketTask) -> Bool)? = nil) {
        self.now = now
        self.connectionFactory = connectionFactory
        self.reusableOverride = isReusable
    }

    var sessionKeys: Set<CodexWebSocketCacheKey> {
        entries.withLock { Set($0.keys) }
    }

    func acquire(
        url: URL,
        headers: [String: String],
        sessionId: String?,
        accountId: String,
        connectTimeoutMs: Int?,
        env: [String: String]?,
        connectionFactory: (@Sendable () -> URLSessionWebSocketTask)? = nil
    ) -> CodexWebSocketLease {
        entries.withLock { entries in
            func makeConnection() -> URLSessionWebSocketTask {
                connectionFactory?() ?? self.connectionFactory?()
                    ?? connect(url: url, headers: headers, connectTimeoutMs: connectTimeoutMs, env: env)
            }
            guard let sessionId, !sessionId.isEmpty else {
                let task = makeConnection()
                return CodexWebSocketLease(task: task, cacheKey: nil, cached: false, continuation: nil)
            }
            let cacheKey = codexWebSocketCacheKey(sessionId: sessionId, accountId: accountId)

            if var existing = entries[cacheKey] {
                existing.idleTask?.cancel()
                existing.idleTask = nil
                if !existing.busy, isReusable(existing.task),
                   !codexWebSocketShouldRotate(createdAt: existing.createdAt, now: now()) {
                    existing.busy = true
                    entries[cacheKey] = existing
                    return CodexWebSocketLease(task: existing.task, cacheKey: cacheKey, cached: true,
                        continuation: existing.continuation)
                }
                if !isReusable(existing.task) || codexWebSocketShouldRotate(createdAt: existing.createdAt, now: now()) {
                    closeSilently(existing.task, reason: "connection_rotation")
                    entries.removeValue(forKey: cacheKey)
                } else {
                    entries[cacheKey] = existing
                    if existing.busy {
                        let task = makeConnection()
                        return CodexWebSocketLease(task: task, cacheKey: nil, cached: false, continuation: nil)
                    }
                }
            }

            let task = makeConnection()
            entries[cacheKey] = Entry(task: task, busy: true, idleTask: nil, createdAt: now(), continuation: nil)
            return CodexWebSocketLease(task: task, cacheKey: cacheKey, cached: true, continuation: nil)
        }
    }

    func recordContinuation(_ lease: CodexWebSocketLease, fullBody: [String: Any],
                            responseId: String, responseItems: [[String: Any]]) {
        guard lease.cached, let key = lease.cacheKey,
              let body = try? JSONSerialization.data(withJSONObject: fullBody),
              let items = try? JSONSerialization.data(withJSONObject: responseItems) else { return }
        entries.withLock { entries in
            guard var entry = entries[key], entry.task === lease.task else { return }
            entry.continuation = CodexWebSocketContinuation(lastRequestBody: body,
                lastResponseId: responseId, lastResponseItems: items)
            entries[key] = entry
        }
    }

    func clearContinuation(_ lease: CodexWebSocketLease) {
        guard let key = lease.cacheKey else { return }
        entries.withLock { entries in
            guard var entry = entries[key], entry.task === lease.task else { return }
            entry.continuation = nil
            entries[key] = entry
        }
    }

    func release(_ lease: CodexWebSocketLease, keep: Bool) {
        entries.withLock { entries in
            guard lease.cached, let cacheKey = lease.cacheKey else {
                closeSilently(lease.task)
                return
            }

            guard var entry = entries[cacheKey], entry.task === lease.task else {
                closeSilently(lease.task)
                return
            }

            if !keep || !isReusable(entry.task) {
                entries.removeValue(forKey: cacheKey)
                closeSilently(entry.task)
                return
            }

            entry.busy = false
            entry.idleTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(codexSessionWebSocketCacheTtl))
                guard !Task.isCancelled else { return }
                self?.expire(cacheKey: cacheKey, expectedTask: lease.task)
            }
            entries[cacheKey] = entry
        }
    }

    /// Remove entries and request socket cancellation before this function returns.
    /// This also cancels active streams. Their later release cannot restore an entry.
    func close(sessionId: String?) {
        entries.withLock { entries in
            let keys = entries.keys.filter { sessionId == nil || sessionId == "" || $0.sessionId == sessionId }
            for key in keys {
                guard let entry = entries.removeValue(forKey: key) else { continue }
                entry.idleTask?.cancel()
                closeSilently(entry.task, reason: "debug_close")
            }
        }
    }

    private func expire(cacheKey: CodexWebSocketCacheKey, expectedTask: URLSessionWebSocketTask) {
        entries.withLock { entries in
            guard let entry = entries[cacheKey], entry.task === expectedTask else { return }
            if entry.busy {
                return
            }
            entries.removeValue(forKey: cacheKey)
            closeSilently(entry.task, reason: "idle_timeout")
        }
    }

    private func connect(url: URL, headers: [String: String], connectTimeoutMs: Int?, env: [String: String]?) -> URLSessionWebSocketTask {
        var request = URLRequest(url: url)
        request.timeoutInterval = Double(connectTimeoutMs ?? 60_000) / 1000.0
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let session = proxySession(for: url, env: env)
        let task = session.webSocketTask(with: request)
        task.resume()
        return task
    }

    private func isReusable(_ task: URLSessionWebSocketTask) -> Bool {
        reusableOverride?(task) ?? (task.state == .running && task.closeCode == .invalid)
    }

    private func closeSilently(_ task: URLSessionWebSocketTask, reason: String = "done") {
        task.cancel(with: .normalClosure, reason: reason.data(using: .utf8))
    }
}

/// Close cached Codex WebSockets for one session, or all sessions if no ID is supplied.
/// Cache removal and cancellation requests are synchronous. Socket shutdown can finish later.
public func closeOpenAICodexWebSocketSessions(_ sessionId: String? = nil) {
    CodexWebSocketCache.shared.close(sessionId: sessionId)
}

// Upstream v1.1.0: transport fields follow model and caller fields.
func buildCodexSSEHeaders(
    baseHeaders: [String: String],
    sessionId: String?
) -> [String: String] {
    var transportHeaders: ProviderHeaders = [
        "OpenAI-Beta": "responses=experimental",
        "accept": "text/event-stream",
        "content-type": "application/json",
    ]
    if let sessionId, !sessionId.isEmpty {
        transportHeaders["session-id"] = sessionId
        transportHeaders["x-client-request-id"] = sessionId
    }
    return providerHeadersToRecord(mergeProviderHeaders(baseHeaders, transportHeaders)) ?? [:]
}

func codexWebSocketRequestId(sessionId: String?) throws -> String {
    if let sessionId, !sessionId.isEmpty { return sessionId }
    return try uuidv7()
}

func buildCodexWebSocketHeaders(
    baseHeaders: [String: String],
    requestId: String
) -> [String: String] {
    let transportHeaders: ProviderHeaders = [
        "accept": nil,
        "content-type": nil,
        "OpenAI-Beta": codexWebSocketBetaHeader,
        "session-id": requestId,
        "x-client-request-id": requestId,
    ]
    return providerHeadersToRecord(mergeProviderHeaders(baseHeaders, transportHeaders)) ?? [:]
}

private func parseCodexError(
    statusCode: Int,
    headers: [AnyHashable: Any],
    body: Data
) -> CodexErrorInfo {
    let raw = String(data: body, encoding: .utf8) ?? ""
    var message = raw.isEmpty ? "Request failed" : raw
    var friendly: String? = nil

    if let json = try? JSONSerialization.jsonObject(with: body, options: []) as? [String: Any],
       let error = json["error"] as? [String: Any] {
        let code = (error["code"] as? String) ?? (error["type"] as? String) ?? ""
        let errMessage = error["message"] as? String
        if let errMessage, !errMessage.isEmpty {
            message = errMessage
        }

        let resetsAt = intValue(error, key: "resets_at")
            ?? intValue(headers, key: "x-codex-primary-reset-at")
            ?? intValue(headers, key: "x-codex-secondary-reset-at")
        let minutes = resetsAt.map { max(0, (Int64($0) * 1000 - Int64(Date().timeIntervalSince1970 * 1000)) / 60000) }

        if code.range(of: "usage_limit_reached|usage_not_included|rate_limit_exceeded", options: .regularExpression) != nil
            || statusCode == 429 {
            let plan = (error["plan_type"] as? String).map { " (\($0.lowercased()) plan)" } ?? ""
            let when = minutes.map { " Try again in ~\($0) min." } ?? ""
            friendly = "You have hit your ChatGPT usage limit\(plan).\(when)".trimmingCharacters(in: .whitespaces)
        }
    }

    return CodexErrorInfo(message: message, status: statusCode, friendlyMessage: friendly)
}

private struct CodexRawEvent: Sendable {
    var values: [String: AnyCodable]
    var json: OrderedJSON?
    var object: [String: Any] { values.mapValues(\.value) }
    subscript(_ key: String) -> Any? { values[key]?.value }
}

private func parseCodexSseStream(bytes: URLSession.AsyncBytes) -> AsyncThrowingStream<CodexRawEvent, Error> {
    AsyncThrowingStream { continuation in
        Task {
            var buffer = Data()
            let delimiterCrlf = Data([13, 10, 13, 10])
            let delimiterLf = Data([10, 10])
            do {
                for try await byte in bytes {
                    buffer.append(byte)
                    while let range = findCodexDelimiter(in: buffer, crlf: delimiterCrlf, lf: delimiterLf) {
                        let chunk = buffer.subdata(in: 0..<range.lowerBound)
                        buffer.removeSubrange(0..<range.upperBound)
                        if let event = parseCodexSseEvent(from: chunk) {
                            let terminal = ["response.completed", "response.done", "response.incomplete"].contains(event["type"] as? String ?? "")
                            continuation.yield(event)
                            if terminal {
                                continuation.finish()
                                return
                            }
                        }
                    }
                }
                if !buffer.isEmpty, let event = parseCodexSseEvent(from: buffer) {
                    continuation.yield(event)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }
}

private func parseCodexSseStream(body: AsyncThrowingStream<Data, Error>) -> AsyncThrowingStream<CodexRawEvent, Error> {
    AsyncThrowingStream { continuation in
        Task {
            var buffer = Data()
            let delimiterCrlf = Data([13, 10, 13, 10])
            let delimiterLf = Data([10, 10])
            do {
                for try await chunk in body {
                    buffer.append(chunk)
                    while let range = findCodexDelimiter(in: buffer, crlf: delimiterCrlf, lf: delimiterLf) {
                        let frame = buffer.subdata(in: 0..<range.lowerBound)
                        buffer.removeSubrange(0..<range.upperBound)
                        if let event = parseCodexSseEvent(from: frame) {
                            let terminal = ["response.completed", "response.done", "response.incomplete"].contains(event["type"] as? String ?? "")
                            continuation.yield(event)
                            if terminal {
                                continuation.finish()
                                return
                            }
                        }
                    }
                }
                if !buffer.isEmpty, let event = parseCodexSseEvent(from: buffer) {
                    continuation.yield(event)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }
}

private func processCodexWebSocketStream(
    url: URL,
    body: [String: Any],
    headers: [String: String],
    sessionId: String?,
    accountId: String,
    signal: CancellationToken?,
    env: [String: String]?,
    websocketConnectTimeoutMs: Int?,
    useCachedContext: Bool,
    onStart: () -> Void,
    onEvent: (CodexRawEvent) async throws -> Void
) async throws -> CodexWebSocketLease {
    let environment = CodexWebSocketEnvironment.current
    let cache = environment?.cache ?? CodexWebSocketCache.shared
    let lease = cache.acquire(
        url: url,
        headers: headers,
        sessionId: sessionId,
        accountId: accountId,
        connectTimeoutMs: websocketConnectTimeoutMs,
        env: env
    )
    var keepConnection = true
    do {
        let delta = useCachedContext
            ? lease.continuation.flatMap { codexCachedDeltaBody(fullBody: body, continuation: $0) }
            : nil
        if useCachedContext, lease.continuation != nil, delta == nil {
            cache.clearContinuation(lease)
        }
        var payload = delta ?? body
        payload["type"] = "response.create"
        let payloadData = try JSONSerialization.data(withJSONObject: payload, options: [])
        guard let payloadText = String(data: payloadData, encoding: .utf8) else {
            throw OpenAICodexStreamError.apiError("Failed to encode WebSocket request payload")
        }

        if signal?.isCancelled == true {
            throw OpenAICodexStreamError.aborted
        }

        if let environment {
            try await environment.io.send(task: lease.task, text: payloadText)
        } else {
            try await lease.task.send(.string(payloadText))
        }

        var sawCompletion = false
        var sawEvent = false
        while true {
            if signal?.isCancelled == true {
                throw OpenAICodexStreamError.aborted
            }

            let message: URLSessionWebSocketTask.Message
            if let environment {
                message = try await environment.io.receive(task: lease.task)
            } else {
                message = try await lease.task.receive()
            }
            guard let event = parseCodexWebSocketMessage(message) else { continue }
            let type = event["type"] as? String ?? ""
            if !sawEvent, type != "error" { sawEvent = true; onStart() }
            if type == "response.completed" || type == "response.done" || type == "response.incomplete" {
                sawCompletion = true
            }
            try await onEvent(event)
            if sawCompletion {
                break
            }
        }

        if !sawCompletion {
            throw OpenAICodexStreamError.apiError("WebSocket stream closed before response.completed")
        }
        cache.release(lease, keep: keepConnection)
        return lease
    } catch {
        keepConnection = false
        cache.release(lease, keep: keepConnection)
        throw error
    }
}

/// A delta is safe only when every earlier input item and every other request field match.
func codexCachedDeltaBody(fullBody: [String: Any], continuation: CodexWebSocketContinuation) -> [String: Any]? {
    guard let prior = try? JSONSerialization.jsonObject(with: continuation.lastRequestBody) as? [String: Any],
          let responseItems = try? JSONSerialization.jsonObject(with: continuation.lastResponseItems) as? [[String: Any]],
          let priorInput = prior["input"] as? [[String: Any]],
          let input = fullBody["input"] as? [[String: Any]] else { return nil }
    var oldFields = prior
    var newFields = fullBody
    oldFields.removeValue(forKey: "input")
    newFields.removeValue(forKey: "input")
    oldFields.removeValue(forKey: "previous_response_id")
    newFields.removeValue(forKey: "previous_response_id")
    guard oldFields as NSDictionary == newFields as NSDictionary else { return nil }
    let prefix = priorInput + responseItems
    guard input.count >= prefix.count,
          zip(input, prefix).allSatisfy({ pair in
              pair.0 as NSDictionary == pair.1 as NSDictionary
          }) else { return nil }
    var delta = fullBody
    delta["input"] = Array(input.dropFirst(prefix.count))
    delta["previous_response_id"] = continuation.lastResponseId
    return delta
}

private func parseCodexWebSocketMessage(_ message: URLSessionWebSocketTask.Message) -> CodexRawEvent? {
    let text: String?
    switch message {
    case .string(let value):
        text = value
    case .data(let data):
        text = String(data: data, encoding: .utf8)
    @unknown default:
        text = nil
    }

    guard let text, let data = text.data(using: .utf8) else { return nil }
    guard let object = try? JSONSerialization.jsonObject(with: data, options: []),
          let dict = object as? [String: Any] else {
        return nil
    }
    return CodexRawEvent(values: dict.mapValues(AnyCodable.init), json: try? OrderedJSON.parse(text, allowDuplicateKeys: true))
}

private func findCodexDelimiter(in buffer: Data, crlf: Data, lf: Data) -> Range<Data.Index>? {
    let crlfRange = buffer.range(of: crlf)
    let lfRange = buffer.range(of: lf)

    switch (crlfRange, lfRange) {
    case (nil, nil):
        return nil
    case (let range?, nil):
        return range
    case (nil, let range?):
        return range
    case (let range1?, let range2?):
        return range1.lowerBound <= range2.lowerBound ? range1 : range2
    }
}

private func parseCodexSseEvent(from chunk: Data) -> CodexRawEvent? {
    guard !chunk.isEmpty, let raw = String(data: chunk, encoding: .utf8) else { return nil }
    let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
    let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
    var dataLines: [String] = []
    for line in lines {
        if line.hasPrefix("data:") {
            let data = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            dataLines.append(data)
        }
    }

    guard !dataLines.isEmpty else { return nil }
    let payload = dataLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !payload.isEmpty, payload != "[DONE]" else { return nil }

    guard let json = payload.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: json, options: []),
          let event = object as? [String: Any] else {
        return nil
    }
    return CodexRawEvent(values: event.mapValues(AnyCodable.init), json: try? OrderedJSON.parse(payload, allowDuplicateKeys: true))
}

private func collectCodexData(from bytes: URLSession.AsyncBytes) async throws -> Data {
    var data = Data()
    for try await byte in bytes {
        data.append(byte)
    }
    return data
}

func convertCodexMessages(
    model: Model,
    context: Context,
    grammarToolInputProperties: [String: String],
    configurationUpdateEffort: String? = nil
) throws -> [Any] {
    var messages: [Any] = []
    let codexToolCallProviders: Set<String> = ["openai", "openai-codex", "opencode"]

    let normalizeToolCallId: @Sendable (String, Model, AssistantMessage) -> String = { id, model, source in
        guard codexToolCallProviders.contains(model.provider) else { return normalizeIdPart(id) }
        guard id.contains("|") else { return normalizeIdPart(id) }
        let parts = id.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        let callIdRaw = parts.first.map(String.init) ?? id
        let itemIdRaw = parts.count > 1 ? String(parts[1]) : ""
        let normalizedCallId = normalizeIdPart(callIdRaw)
        let isForeignToolCall = source.provider != model.provider || source.api != model.api
        var normalizedItemId = isForeignToolCall
            ? openAIResponsesForeignFunctionCallItemId(itemIdRaw)
            : normalizeIdPart(itemIdRaw)
        if !normalizedItemId.hasPrefix("fc_") {
            normalizedItemId = normalizeIdPart("fc_\(normalizedItemId)")
        }
        return "\(normalizedCallId)|\(normalizedItemId)"
    }

    let transformed = transformMessages(context.messages, model: model, normalizeToolCallId: normalizeToolCallId)
    var msgIndex = 0

    let toolPlan = resolveTranscriptTools(context.messages, support: getResponsesToolSupport(model))
    var systemIndex = 0
    for (index, message) in transformed.enumerated() {
        switch message {
        case .system(let system):
            let anchors = systemIndex >= toolPlan.foldedSystemMessages
            let toolIndex = systemIndex
            systemIndex += 1
            if anchors && system.toolsAdded?.isEmpty == false {
                messages.append(["role": "developer", "content": "\u{0}__PI_TRANSCRIPT_TOOLS__:\(toolIndex)"])
            }
            let text = responsesSystemText(system, initial: index == 0, anchorsTools: anchors)
            if !text.isEmpty { messages.append(["role": model.reasoning && model.compat?.supportsDeveloperRole != false ? "developer" : "system", "content": sanitizeSurrogates(text)]) }
        case .user(let user):
            switch user.content {
            case .text(let text):
                messages.append([
                    "role": "user",
                    "content": [
                        [
                            "type": "input_text",
                            "text": sanitizeSurrogates(text),
                        ]
                    ],
                ])
            case .blocks(let blocks):
                let contents = blocks.compactMap { block -> [String: Any]? in
                    switch block {
                    case .text(let textContent):
                        return [
                            "type": "input_text",
                            "text": sanitizeSurrogates(textContent.text),
                        ]
                    case .image(let imageContent):
                        return [
                            "type": "input_image",
                            "detail": "auto",
                            "image_url": "data:\(imageContent.mimeType);base64,\(imageContent.data)",
                        ]
                    default:
                        return nil
                    }
                }
                let filtered = model.input.contains(.image) ? contents : contents.filter { ($0["type"] as? String) != "input_image" }
                if !filtered.isEmpty {
                    messages.append([
                        "role": "user",
                        "content": filtered,
                    ])
                }
            }

        case .assistant(let assistant):
            var outputItems: [Any] = []
            let allowToolCalls: Bool
            switch assistant.stopReason {
            case .stop, .length, .toolUse:
                allowToolCalls = true
            case .pending, .error, .aborted, .deferred:
                allowToolCalls = false
            }
            var textBlockIndex = 0
            for block in assistant.content {
                switch block {
                case .thinking(let thinking) where allowToolCalls:
                    if let signature = thinking.thinkingSignature,
                       let data = signature.data(using: .utf8),
                       let json = try? JSONSerialization.jsonObject(with: data, options: []) {
                        outputItems.append(json)
                    }
                case .text(let textBlock):
                    let messageId = codexMessageId(textBlock.textSignature, index: msgIndex, textBlockIndex: textBlockIndex)
                    textBlockIndex += 1
                    outputItems.append([
                        "type": "message",
                        "role": "assistant",
                        "content": [
                            [
                                "type": "output_text",
                                "text": sanitizeSurrogates(textBlock.text),
                                "annotations": [],
                            ]
                        ],
                        "status": "completed",
                        "id": messageId,
                    ])
                case .toolCall(let toolCall) where allowToolCalls:
                    let parts = toolCall.id.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
                    let callId = parts.first.map(String.init) ?? toolCall.id
                    let itemId = parts.count > 1 ? String(parts[1]) : ""
                    if let inputProperty = grammarToolInputProperties[toolCall.name] {
                        outputItems.append([
                            "type": "custom_tool_call",
                            "id": itemId,
                            "call_id": callId,
                            "name": toolCall.name,
                            "input": sanitizeSurrogates(try getGrammarToolInput(
                                toolName: toolCall.name,
                                arguments: toolCall.arguments,
                                inputProperty: inputProperty
                            )),
                        ])
                    } else {
                        outputItems.append([
                            "type": "function_call",
                            "id": itemId,
                            "call_id": callId,
                            "name": toolCall.name,
                            "arguments": jsonString(from: toolCall.arguments),
                        ])
                    }
                default:
                    break
                }
            }
            if !outputItems.isEmpty {
                if configurationUpdateEffort != nil,
                   assistant.provider == model.provider, assistant.api == model.api, assistant.model == model.id,
                   let effort = assistant.providerThinkingLevel {
                    messages.append(responsesConfigurationUpdateItem(effort))
                }
                messages.append(contentsOf: outputItems)
            }

        case .toolResult(let toolResult):
            let textResult = toolResult.content.compactMap { block -> String? in
                if case .text(let text) = block { return text.text }
                return nil
            }.joined(separator: "\n")
            let hasText = !textResult.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasImages = toolResult.content.contains { if case .image = $0 { return true } else { return false } }
            let callId = toolResult.toolCallId.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? toolResult.toolCallId

            messages.append([
                "type": grammarToolInputProperties[toolResult.toolName] == nil
                    ? "function_call_output" : "custom_tool_call_output",
                "call_id": callId,
                "output": sanitizeSurrogates(hasText ? textResult : (hasImages ? "(see attached image)" : "(no tool output)")),
            ])

            if hasImages && model.input.contains(.image) {
                var content: [[String: Any]] = [
                    [
                        "type": "input_text",
                        "text": "Attached image(s) from tool result:",
                    ]
                ]
                for block in toolResult.content {
                    if case .image(let image) = block {
                        content.append([
                            "type": "input_image",
                            "detail": "auto",
                            "image_url": "data:\(image.mimeType);base64,\(image.data)",
                        ])
                    }
                }
                messages.append([
                    "role": "user",
                    "content": content,
                ])
            }
        }
        if !(index == 0 && message.transcriptSystemMessage != nil) { msgIndex += 1 }
    }

    if let configurationUpdateEffort { messages.append(responsesConfigurationUpdateItem(configurationUpdateEffort)) }
    let replay = try makeResponsesReplayMiddleware(model: model, context: context)
    return replay.rewriteInput(messages.compactMap { $0 as? [String: Any] })
}

func convertCodexMessages(model: Model, context: Context) -> [Any] {
    (try? convertCodexMessages(
        model: model,
        context: context,
        grammarToolInputProperties: createGrammarToolInputProperties(
            tools: responsesToolDeclarations(context),
            supportsOpenAIGrammarTools: model.compat?.supportsOpenAIGrammarTools ?? false
        )
    )) ?? []
}

private func codexMessageId(_ id: String?, index: Int, textBlockIndex: Int) -> String {
    guard let id, !id.isEmpty else {
        return textBlockIndex == 0 ? "msg_pi_\(index)" : "msg_pi_\(index)_\(textBlockIndex)"
    }
    if id.count > 64 {
        return "msg_\(codexShortHash(id))"
    }
    return id
}

private func codexShortHash(_ value: String) -> String {
    var h1: UInt32 = 0xdeadbeef
    var h2: UInt32 = 0x41c6ce57
    for ch in value.utf8 {
        h1 = (h1 ^ UInt32(ch)) &* 2654435761
        h2 = (h2 ^ UInt32(ch)) &* 1597334677
    }
    h1 = (h1 ^ (h1 >> 16)) &* 2246822507 ^ (h2 ^ (h2 >> 13)) &* 3266489909
    h2 = (h2 ^ (h2 >> 16)) &* 2246822507 ^ (h1 ^ (h1 >> 13)) &* 3266489909
    return String(h2, radix: 36) + String(h1, radix: 36)
}

func convertCodexTools(
    _ tools: [AITool],
    supportsStrictMode: Bool,
    supportsOpenAIGrammarTools: Bool,
    defaultStrict: Bool? = nil
) throws -> [[String: Any]] {
    try tools.map { tool in
        if let grammar = try resolveGrammarConstrainedSampling(
            tool: tool,
            supportsOpenAIGrammarTools: supportsOpenAIGrammarTools
        ) {
            return [
                "type": "custom",
                "name": tool.name,
                "description": tool.description,
                "format": [
                    "type": "grammar",
                    "syntax": grammar.format.rawValue,
                    "definition": grammar.definition,
                ],
            ]
        }
        let constrainedStrict = try resolveJsonSchemaStrictSampling(
            tool: tool,
            supportsStrictMode: supportsStrictMode
        )
        var result: [String: Any] = [
            "type": "function",
            "name": tool.name,
            "description": tool.description,
            "parameters": try getJsonSchemaToolParameters(tool, strict: (constrainedStrict ?? defaultStrict) == true).mapValues { $0.value },
        ]
        if supportsStrictMode {
            result["strict"] = (constrainedStrict ?? defaultStrict).map { $0 as Any } ?? NSNull()
        }
        return result
    }
}

private func extractCodexReasoningSummary(_ item: [String: Any]) -> String {
    guard let summary = item["summary"] as? [[String: Any]] else { return "" }
    let parts = summary.compactMap { $0["text"] as? String }
    return parts.joined(separator: "\n\n")
}

private func extractCodexMessageText(_ item: [String: Any]) -> String {
    guard let content = item["content"] as? [[String: Any]] else { return "" }
    let parts = content.compactMap { part -> String? in
        if let type = part["type"] as? String, type == "output_text" {
            return part["text"] as? String
        }
        if let type = part["type"] as? String, type == "refusal" {
            return part["refusal"] as? String
        }
        return nil
    }
    return parts.joined()
}

func mapCodexStopReason(_ status: String, incompleteReason: String? = nil) -> StopReasonResult {
    switch status {
    case "completed":
        return StopReasonResult(stopReason: .stop)
    case "incomplete":
        if incompleteReason == "max_output_tokens" {
            return StopReasonResult(stopReason: .length)
        }
        let message = incompleteReason.map { "Response incomplete: \($0)" }
            ?? "Response incomplete without a provider reason"
        return StopReasonResult(stopReason: .error, errorMessage: message)
    case "failed", "cancelled":
        return StopReasonResult(stopReason: .error)
    case "in_progress", "queued":
        return StopReasonResult(stopReason: .stop)
    default:
        return StopReasonResult(stopReason: .error, errorMessage: "Provider stopped with: \(status)")
    }
}

private func intValue(_ dict: Any?, key: String) -> Int? {
    guard let dict = dict as? [String: Any], let value = dict[key] else { return nil }
    if let intValue = value as? Int { return intValue }
    if let doubleValue = value as? Double { return Int(doubleValue) }
    if let stringValue = value as? String, let intValue = Int(stringValue) { return intValue }
    return nil
}

private func intValue(_ dict: [AnyHashable: Any], key: String) -> Int? {
    if let value = dict[key] as? Int { return value }
    if let value = dict[key] as? Double { return Int(value) }
    if let value = dict[key] as? String { return Int(value) }
    if let value = dict[key.lowercased()] as? Int { return value }
    if let value = dict[key.lowercased()] as? Double { return Int(value) }
    if let value = dict[key.lowercased()] as? String { return Int(value) }
    return nil
}

private func codexJsonString(from value: Any) -> String? {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: []) else { return nil }
    return String(data: data, encoding: .utf8)
}

private func formatCodexFailure(_ rawEvent: [String: Any]) -> String? {
    let response = rawEvent["response"] as? [String: Any]
    let error = (rawEvent["error"] as? [String: Any]) ?? (response?["error"] as? [String: Any])
    let message = (error?["message"] as? String) ?? (rawEvent["message"] as? String) ?? (response?["message"] as? String)
    let code = (error?["code"] as? String) ?? (error?["type"] as? String) ?? (rawEvent["code"] as? String)
    let status = (response?["status"] as? String) ?? (rawEvent["status"] as? String)

    var meta: [String] = []
    if let code, !code.isEmpty { meta.append("code=\(code)") }
    if let status, !status.isEmpty { meta.append("status=\(status)") }

    if let message, !message.isEmpty {
        let metaText = meta.isEmpty ? "" : " (\(meta.joined(separator: ", ")))"
        return "Codex response failed: \(message)\(metaText)"
    }
    if !meta.isEmpty {
        return "Codex response failed (\(meta.joined(separator: ", ")))"
    }
    if let payload = codexJsonString(from: rawEvent) {
        return "Codex response failed: \(truncateCodex(payload, limit: 800))"
    }
    return "Codex response failed"
}

private func formatCodexErrorEvent(_ rawEvent: [String: Any], code: String, message: String) -> String {
    if let detail = formatCodexFailure(rawEvent) {
        return detail.replacingOccurrences(of: "response failed", with: "error event")
    }
    var meta: [String] = []
    if !code.isEmpty { meta.append("code=\(code)") }
    if !message.isEmpty { meta.append("message=\(message)") }
    if !meta.isEmpty {
        return "Codex error event (\(meta.joined(separator: ", ")))"
    }
    if let payload = codexJsonString(from: rawEvent) {
        return "Codex error event: \(truncateCodex(payload, limit: 800))"
    }
    return "Codex error event"
}

private func truncateCodex(_ text: String, limit: Int) -> String {
    guard text.count > limit else { return text }
    let prefix = text.prefix(limit)
    return "\(prefix)...[truncated \(text.count - limit)]"
}
