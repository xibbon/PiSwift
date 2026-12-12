import Foundation
@preconcurrency import SwiftAnthropic

private let claudeCodeVersion = "2.1.322"

private let claudeCodeTools: [String] = [
    "Read",
    "Write",
    "Edit",
    "Bash",
    "Grep",
    "Glob",
    "AskUserQuestion",
    "EnterPlanMode",
    "ExitPlanMode",
    "KillShell",
    "NotebookEdit",
    "Skill",
    "Task",
    "TaskOutput",
    "TodoWrite",
    "WebFetch",
    "WebSearch",
]

private let claudeCodeToolLookup: [String: String] = Dictionary(
    uniqueKeysWithValues: claudeCodeTools.map { ($0.lowercased(), $0) }
)

func toClaudeCodeName(_ name: String) -> String {
    claudeCodeToolLookup[name.lowercased()] ?? name
}

private func fromClaudeCodeName(_ name: String, tools: [AITool]?) -> String {
    if let tools, !tools.isEmpty {
        let lowerName = name.lowercased()
        if let match = tools.first(where: { $0.name.lowercased() == lowerName }) {
            return match.name
        }
    }
    return name
}

private func isAnthropicOAuthToken(_ apiKey: String) -> Bool {
    apiKey.contains("sk-ant-oat")
}

func usesAnthropicBearerTransport(_ apiKey: String, env: [String: String]? = nil) -> Bool {
    if isAnthropicOAuthToken(apiKey) {
        return true
    }
    return getProviderEnvValue("ANTHROPIC_AUTH_TOKEN", env: env) == apiKey
}

func anthropicAuthenticationHeaders(apiKey: String, usesBearerTransport: Bool) -> [String: String] {
    guard !apiKey.isEmpty else { return [:] }
    if usesBearerTransport {
        return ["Authorization": "Bearer \(apiKey)"]
    }
    return ["x-api-key": apiKey]
}

private func shouldLogAnthropicDebug() -> Bool {
    let env = ProcessInfo.processInfo.environment
    let flag = (env["PI_DEBUG_ANTHROPIC"] ?? env["PI_DEBUG_LIVE_TESTS"] ?? env["PI_DEBUG_API_KEYS"])?.lowercased()
    return flag == "1" || flag == "true" || flag == "yes"
}

private func logAnthropicDebug(_ message: String) {
    guard shouldLogAnthropicDebug() else { return }
    let line = "PI_DEBUG: \(message)\n"
    if let data = line.data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

private func debugNonStreamingError(_ service: AnthropicService, _ parameters: MessageParameter) async {
    guard shouldLogAnthropicDebug() else { return }
    do {
        _ = try await service.createMessage(parameters)
        logAnthropicDebug("anthropic debug non-streaming request succeeded")
    } catch {
        if let apiError = error as? APIError {
            logAnthropicDebug("anthropic debug non-streaming apiError=\(apiError.displayDescription)")
        } else {
            logAnthropicDebug("anthropic debug non-streaming error=\(error.localizedDescription)")
        }
    }
}

private struct ResolvedAnthropicCompat {
    let supportsEagerToolInputStreaming: Bool
    let supportsLongCacheRetention: Bool
    let sendSessionAffinityHeaders: Bool
    let supportsCacheControlOnTools: Bool
    let supportsTemperature: Bool
    let supportsStrictTools: Bool
    let supportsMidConvoSystemMessages: Bool
    let supportsMidConvoToolChanges: Bool
    let supportsMessageThreads: Bool
    let sessionAffinityFormat: SessionAffinityFormat?
}

private func resolveAnthropicCompat(model: Model) -> ResolvedAnthropicCompat {
    let provider = model.provider.lowercased()
    let baseUrl = model.baseUrl.lowercased()
    let isFireworks = provider == "fireworks"
    let isOpenRouter = provider == "openrouter" || baseUrl.contains("openrouter.ai")
    let compat = model.compat
    return ResolvedAnthropicCompat(
        supportsEagerToolInputStreaming: compat?.supportsEagerToolInputStreaming ?? !isFireworks,
        supportsLongCacheRetention: compat?.supportsLongCacheRetention ?? !isFireworks,
        sendSessionAffinityHeaders: compat?.sendSessionAffinityHeaders ?? isOpenRouter,
        supportsCacheControlOnTools: compat?.supportsCacheControlOnTools ?? !isFireworks,
        supportsTemperature: compat?.supportsTemperature ?? true,
        supportsStrictTools: compat?.supportsStrictTools ?? false,
        supportsMidConvoSystemMessages: compat?.supportsMidConvoSystemMessages ?? false,
        supportsMidConvoToolChanges: compat?.supportsMidConvoToolChanges ?? false,
        supportsMessageThreads: compat?.supportsMessageThreads ?? baseUrl.contains("api.anthropic.com"),
        sessionAffinityFormat: compat?.sessionAffinityFormat ?? (isOpenRouter ? .openrouter : nil)
    )
}

func makeAnthropicUsage(
    input: Int,
    output: Int,
    cacheRead: Int,
    cacheWrite: Int,
    reasoning: Int?
) -> Usage {
    Usage(
        input: input,
        output: output,
        cacheRead: cacheRead,
        cacheWrite: cacheWrite,
        reasoning: reasoning,
        totalTokens: input + output + cacheRead + cacheWrite
    )
}

/// One Messages request. `keepsContent` keeps the reply's wire blocks even when `content`
/// models all of them, so a paused turn's continuation can be replayed with it.
func streamAnthropicResponse(
    model: Model,
    context: TranscriptContext,
    options: AnthropicOptions,
    keepsContent: Bool = false
) -> AssistantMessageEventStream {
    let model = resolveCloudflareModel(model, env: providerEnvironment(options.env))
    let compat = resolveAnthropicCompat(model: model)
    let context = resolveTranscript(context, supportsMidConvoSystemMessages: compat.supportsMidConvoSystemMessages)
    let currentTools = getCurrentTools(context.messages)
    let stream = AssistantMessageEventStream()

    Task {
        var output = AssistantMessage(
            content: [],
            api: model.api,
            provider: model.provider,
            model: model.id,
            usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
            stopReason: .pending
        )
        output.providerThinkingLevel = model.compat?.supportsMidConvoEffort == true && !anthropicThinkingDisabled(model: model, options: options)
            ? (options.effort?.rawValue ?? "high") : nil
        var usageModel = model
        var inputTransformations: [[String: AnyCodable]]?
        var debugService: AnthropicService?
        var debugParameters: MessageParameter?

        do {
            let apiKey = options.apiKey ?? ""
            let authHeaders = mergeProviderHeaders(model.headers, options.headers)
            let federation = model.provider == "anthropic" && !hasRequestAuth(apiKey: apiKey, headers: authHeaders)
                ? AnthropicFederationConfig(env: providerEnvironment(options.env)) : nil
            if federation == nil && !hasRequestAuth(apiKey: apiKey, headers: authHeaders) {
                throw StreamError.missingApiKey(model.provider)
            }
            let isOAuthToken = isAnthropicOAuthToken(apiKey)
            let claudeCodeToolNames = isOAuthToken && options.claudeCodeToolNames != false
            let initialTools = getInitialSystemMessage(context.messages)?.toolsAdded ?? []
            let nativeToolChanges = compat.supportsMidConvoSystemMessages
                && compat.supportsMidConvoToolChanges
                && !initialTools.isEmpty
            let orderedTools = nativeToolChanges ? initialTools : currentTools
            let initialToolNames = nativeToolChanges
                ? Set(initialTools.map { claudeCodeToolNames ? toClaudeCodeName($0.name) : $0.name })
                : Set<String>()
            var disablePreferredStrictTools = hasExceededStrictToolLimits(options.sessionId)
            var requestOptions = options
            var openRouterCreditLimitRetried = false
            let cacheRetention = resolveCacheRetention(options.cacheRetention, env: options.env)
            let cacheTtl = anthropicCacheTtl(baseUrl: model.baseUrl, provider: model.provider,
                supportsLongCacheRetention: compat.supportsLongCacheRetention, cacheRetention: cacheRetention)
            let cacheEnabled = cacheRetention != .none
            let threadSessionId = cacheEnabled && compat.supportsMessageThreads ? options.sessionId : nil
            let anthropicStream: AsyncThrowingStream<AnthropicDecodedMessageEvent, Error>
            var recordedThread: AnthropicThreadRequest?
            var recordedFullBody: Data?
            var recordedBetas: [String]?
            while true {
                if requestOptions.signal?.isCancelled == true { throw AnthropicStreamError.aborted }
                let attemptOptions = requestOptions
                output.providerThinkingLevel = model.compat?.supportsMidConvoEffort == true && !anthropicThinkingDisabled(model: model, options: attemptOptions)
                    ? (attemptOptions.effort?.rawValue ?? "high") : nil
                let toolDefinitions = try orderedTools.map {
                    try anthropicToolDefinitionJSON($0, claudeCodeToolNames: claudeCodeToolNames,
                        supportsEagerToolInputStreaming: compat.supportsEagerToolInputStreaming,
                        supportsStrictTools: compat.supportsStrictTools,
                        disablePreferredStrictTools: disablePreferredStrictTools)
                }
                let betaHeaders = anthropicBetaFeatures(
                    model: model,
                    context: Context(messages: context.messages, tools: currentTools),
                    options: attemptOptions,
                    nativeToolChanges: nativeToolChanges,
                    messageThreads: threadSessionId != nil
                )
                if let betaHeaders {
                    logAnthropicDebug("anthropic betaHeaders=\(betaHeaders.joined(separator: ","))")
                } else {
                    logAnthropicDebug("anthropic betaHeaders=none")
                }
                var affinityHeaders: ProviderHeaders?
                if cacheEnabled, let sessionId = attemptOptions.sessionId,
                   !sessionId.isEmpty, compat.sendSessionAffinityHeaders {
                    let name = compat.sessionAffinityFormat == .openrouter ? "x-session-id" : "x-session-affinity"
                    affinityHeaders = [name: sessionId]
                }
                let defaults: ProviderHeaders = isOAuthToken
                    ? ["user-agent": "claude-cli/\(claudeCodeVersion)", "x-app": "cli"]
                    : identityHeaders(provider: model.provider, baseUrl: model.baseUrl, identity: attemptOptions.identity)
                var mergedHeaders = mergeProviderHeaders(defaults, affinityHeaders)
                mergedHeaders = mergeProviderHeaders(mergedHeaders, model.headers)
                // Copilot: add dynamic headers for vision and initiator
                if model.provider == "github-copilot" {
                    let copilotHeaders = buildCopilotDynamicHeaders(messages: context.messages)
                    mergedHeaders = mergeProviderHeaders(mergedHeaders, copilotHeaders)
                }
                mergedHeaders = mergeProviderHeaders(mergedHeaders, attemptOptions.headers)
                mergedHeaders = openCodeSessionHeaders(model: model, sessionId: attemptOptions.sessionId, headers: mergedHeaders)
                // Apply the resolved beta list after user overrides, including explicit deletion.
                mergedHeaders = mergeProviderHeaders(mergedHeaders, ["anthropic-beta": betaHeaders?.joined(separator: ",")])
                let (parameters, pendingInsertions) = buildAnthropicParameters(
                    model: model,
                    context: context,
                    options: attemptOptions,
                    claudeCodeToolNames: claudeCodeToolNames,
                    compat: compat,
                    orderedTools: orderedTools
                )
                let systemInsertions = try pendingInsertions.map { insertion in
                    let definitions = nativeToolChanges ? try (insertion.message.toolsAdded ?? []).map {
                        try anthropicToolDefinitionJSON($0, claudeCodeToolNames: claudeCodeToolNames,
                            supportsEagerToolInputStreaming: compat.supportsEagerToolInputStreaming,
                            supportsStrictTools: compat.supportsStrictTools,
                            disablePreferredStrictTools: disablePreferredStrictTools)
                    } : []
                    return AnthropicSystemInsertion(index: insertion.index, message: insertion.message,
                        toolDefinitions: definitions)
                }
                let encodedBody = try restoreAnthropicProviderContent(restoreAnthropicToolResultContent(
                    anthropicJSONBody(parameters), model: model, messages: context.messages
                ), model: model, messages: context.messages, claudeCodeToolNames: claudeCodeToolNames)
                let constrainedBody = injectAnthropicRequestBody(
                    body: encodedBody,
                    ttl: cacheTtl,
                    metadataUserId: extractAnthropicMetadataUserId(attemptOptions.metadata),
                    cacheEnabled: cacheEnabled,
                    supportsEagerToolInputStreaming: compat.supportsEagerToolInputStreaming,
                    supportsCacheControlOnTools: compat.supportsCacheControlOnTools,
                    thinkingDisabled: anthropicThinkingDisabled(model: model, options: attemptOptions),
                    initialToolNames: initialToolNames,
                    nativeToolChanges: nativeToolChanges,
                    systemInsertions: systemInsertions,
                    isOAuthToken: isOAuthToken,
                    claudeCodeToolNames: claudeCodeToolNames,
                    toolDefinitions: toolDefinitions
                ) ?? encodedBody
                let rawRequestBody = try await transformPayload(attemptOptions.onPayload, data: prepareAnthropicRawPayload(
                    constrainedBody, model: model, context: Context(messages: context.messages), options: attemptOptions,
                    claudeCodeToolNames: claudeCodeToolNames
                ))
                let preparedThread = try threadSessionId.flatMap { sessionId in
                    attemptOptions.disableContinuation == true ? nil : try AnthropicMessageThreadStore.shared.prepare(
                        model: model, sessionId: sessionId, fullBody: rawRequestBody, betas: betaHeaders)
                }
                let httpClient = buildAnthropicHttpClient(
                    providerHTTPClient: attemptOptions.httpClient ?? (attemptOptions.env == nil ? nil : DefaultProviderHTTPClient(env: attemptOptions.env)),
                    isOAuthToken: isOAuthToken,
                    isFederated: federation != nil,
                    extraHeaders: mergedHeaders ?? [:],
                    metadataUserId: extractAnthropicMetadataUserId(attemptOptions.metadata),
                    cacheTtl: cacheTtl,
                    cacheEnabled: cacheEnabled,
                    supportsEagerToolInputStreaming: compat.supportsEagerToolInputStreaming,
                    supportsCacheControlOnTools: compat.supportsCacheControlOnTools,
                    thinkingDisabled: anthropicThinkingDisabled(model: model, options: attemptOptions),
                    rawRequestBody: preparedThread?.body ?? rawRequestBody
                )
                let service = AnthropicServiceFactory.service(
                    apiKey: apiKey,
                    basePath: model.baseUrl,
                    betaHeaders: betaHeaders,
                    httpClient: httpClient,
                    debugEnabled: false
                )

                debugService = service
                debugParameters = parameters
                let toolCount = currentTools.count
                logAnthropicDebug("anthropic request model=\(model.id) maxTokens=\(parameters.maxTokens) messages=\(parameters.messages.count) system=\(parameters.system != nil) tools=\(toolCount) thinking=\(parameters.thinking != nil)")
                let usesBearerTransport = model.provider == "github-copilot"
                    || usesAnthropicBearerTransport(apiKey, env: attemptOptions.env)
                    || providerHeaderValue(mergedHeaders, name: "Authorization")?
                        .lowercased().hasPrefix("bearer ") == true
                let hasPreferredStrictTools = zip(orderedTools, toolDefinitions).contains {
                    isAnthropicPreferredStrictTool($0.0) && $0.1["strict"]?.value as? Bool == true
                } || zip(pendingInsertions, systemInsertions).contains { pending, converted in
                    zip(pending.message.toolsAdded ?? [], converted.toolDefinitions).contains {
                        isAnthropicPreferredStrictTool($0.0) && $0.1["strict"]?.value as? Bool == true
                    }
                }
                let requestHeaders = mergedHeaders ?? [:]
                let send: @Sendable (Data) async throws -> AsyncThrowingStream<AnthropicDecodedMessageEvent, Error> = { body in
                        let requestClient = buildAnthropicHttpClient(
                            providerHTTPClient: attemptOptions.httpClient ?? (attemptOptions.env == nil ? nil : DefaultProviderHTTPClient(env: attemptOptions.env)),
                            isOAuthToken: isOAuthToken, isFederated: federation != nil,
                            extraHeaders: requestHeaders,
                            metadataUserId: extractAnthropicMetadataUserId(attemptOptions.metadata),
                            cacheTtl: cacheTtl,
                            cacheEnabled: cacheEnabled,
                            supportsEagerToolInputStreaming: compat.supportsEagerToolInputStreaming,
                            supportsCacheControlOnTools: compat.supportsCacheControlOnTools,
                            thinkingDisabled: anthropicThinkingDisabled(model: model, options: attemptOptions),
                            rawRequestBody: body)
                        return try await streamAnthropicMessagesWithFederation(
                            federation: federation,
                            federationClient: attemptOptions.httpClient ?? DefaultProviderHTTPClient(env: attemptOptions.env),
                            apiKey: apiKey, usesBearerTransport: usesBearerTransport,
                            baseUrl: model.baseUrl, betaHeaders: betaHeaders,
                            httpClient: requestClient, parameters: parameters,
                            onResponse: attemptOptions.onResponse, model: model,
                            onProviderStreamEvent: attemptOptions.onProviderStreamEvent)
                }
                do {
                    anthropicStream = try await retryProviderRequest(
                        maxRetries: attemptOptions.maxRetries,
                        maxRetryDelayMs: attemptOptions.maxRetryDelayMs,
                        signal: attemptOptions.signal,
                        onErrorResponse: { snapshot in attemptOptions.onResponse?(snapshot) }
                    ) {
                        try await send(preparedThread?.body ?? rawRequestBody)
                    }
                    recordedThread = preparedThread
                    recordedFullBody = rawRequestBody
                    recordedBetas = betaHeaders
                    break
                } catch {
                    if attemptOptions.signal?.isCancelled != true,
                       !openRouterCreditLimitRetried,
                       let fallback = parseOpenRouterCreditLimitError(
                           error,
                           model: model,
                           currentMaxTokens: attemptOptions.maxTokens ?? model.maxTokens
                       ) {
                        let previousMaxTokens = attemptOptions.maxTokens ?? model.maxTokens
                        openRouterCreditLimitRetried = true
                        applyOpenRouterCreditLimitToAnthropicOptions(
                            &requestOptions,
                            model: model,
                            affordableMaxTokens: fallback.affordableMaxTokens
                        )
                        var diagnostics = output.diagnostics ?? []
                        diagnostics.append(openRouterCreditLimitDiagnostic(
                            requestedMaxTokens: previousMaxTokens,
                            fallback: fallback
                        ))
                        output.diagnostics = diagnostics
                        continue
                    }
                    if let preparedThread, attemptOptions.signal?.isCancelled != true,
                       let rejection = anthropicThreadRejection(error) {
                        var diagnostics = output.diagnostics ?? []
                        diagnostics.append(AssistantMessageDiagnostic(type: "anthropic_thread_fallback",
                            details: ["reason": AnyCodable(rejection.reason)],
                            error: DiagnosticErrorInfo(message: rejection.message)))
                        output.diagnostics = diagnostics
                        let fallbackThread: AnthropicThreadRequest?
                        let fallbackBody: Data
                        if rejection.startNew {
                            let created = try AnthropicMessageThreadStore.shared.create(
                                fullBody: rawRequestBody, from: preparedThread)
                            fallbackThread = created
                            fallbackBody = created.body
                        } else {
                            fallbackThread = nil
                            fallbackBody = rawRequestBody
                        }
                        anthropicStream = try await retryProviderRequest(
                            maxRetries: attemptOptions.maxRetries, maxRetryDelayMs: attemptOptions.maxRetryDelayMs,
                            signal: attemptOptions.signal,
                            onErrorResponse: { snapshot in attemptOptions.onResponse?(snapshot) }
                        ) { try await send(fallbackBody) }
                        if !rejection.startNew { AnthropicMessageThreadStore.shared.turnOff(preparedThread) }
                        recordedThread = fallbackThread
                        recordedFullBody = rawRequestBody
                        recordedBetas = betaHeaders
                        break
                    }
                    guard attemptOptions.signal?.isCancelled != true,
                          !disablePreferredStrictTools, hasPreferredStrictTools,
                          let message = anthropicStrictToolLimitErrorMessage(error) else { throw error }
                    disablePreferredStrictTools = true
                    markStrictToolLimitsExceeded(attemptOptions.sessionId)
                    var diagnostics = output.diagnostics ?? []
                    diagnostics.append(AssistantMessageDiagnostic(
                        type: "anthropic_strict_tools_fallback",
                        details: ["reason": AnyCodable("strict_tool_limits_exceeded")],
                        error: DiagnosticErrorInfo(message: message)
                    ))
                    output.diagnostics = diagnostics
                }
            }

            stream.push(.start(partial: output))

            var indexMap: [Int: Int] = [:]
            var toolCallPartials: [Int: ToolCallArgumentsStream] = [:]
            var rawContent = AnthropicRawContent()

            for try await decodedEvent in anthropicStream {
                if options.signal?.isCancelled == true {
                    throw AnthropicStreamError.aborted
                }

                let event = decodedEvent.response
                switch event.streamEvent {
                case .messageStart:
                    if let transformations = decodedEvent.inputTransformations { inputTransformations = transformations }
                    if let servingModel = decodedEvent.servingModel {
                        output.responseModel = servingModel == model.id ? nil : servingModel
                        usageModel = anthropicUsageModel(model, servingModel: servingModel)
                    }
                    if let messageId = event.message?.id {
                        output.responseId = messageId
                    }
                    if let usage = event.message?.usage {
                        let input = usage.inputTokens ?? 0
                        let outputTokens = usage.outputTokens
                        let cacheRead = usage.cacheReadInputTokens ?? 0
                        let cacheWrite = usage.cacheCreationInputTokens ?? 0
                        output.usage = makeAnthropicUsage(
                            input: input,
                            output: outputTokens,
                            cacheRead: cacheRead,
                            cacheWrite: cacheWrite,
                            reasoning: usage.thinkingTokens
                        )
                        output.usage.cacheWrite1h = decodedEvent.cacheWrite1h
                        calculateCost(model: usageModel, usage: &output.usage)
                    }
                case .contentBlockStart:
                    guard let block = event.contentBlock, let index = event.index else { break }
                    if let raw = decodedEvent.rawContentBlock?.value as? [String: Any] { rawContent.start(index: index, block: raw) }
                    switch block.type {
                    case "fallback":
                        if !output.content.isEmpty {
                            throw AnthropicStreamError.apiError("Anthropic performed an unsupported mid-output model fallback")
                        }
                        continue

                    case "text":
                        let textBlock = TextContent(text: block.text ?? "")
                        output.content.append(.text(textBlock))
                        indexMap[index] = output.content.count - 1
                        stream.push(.textStart(contentIndex: output.content.count - 1, partial: output))
                    case "thinking":
                        let thinkingBlock = ThinkingContent(
                            thinking: block.thinking ?? "",
                            thinkingSignature: decodedEvent.initialThinkingSignature
                        )
                        output.content.append(.thinking(thinkingBlock))
                        indexMap[index] = output.content.count - 1
                        stream.push(.thinkingStart(contentIndex: output.content.count - 1, partial: output))
                    case "redacted_thinking":
                        let thinkingBlock = ThinkingContent(
                            thinking: "[Reasoning redacted]",
                            thinkingSignature: block.data,
                            redacted: true
                        )
                        output.content.append(.thinking(thinkingBlock))
                        indexMap[index] = output.content.count - 1
                        stream.push(.thinkingStart(contentIndex: output.content.count - 1, partial: output))
                        stream.push(.thinkingEnd(contentIndex: output.content.count - 1, content: thinkingBlock.thinking, partial: output))
                    case "tool_use":
                        let toolName = claudeCodeToolNames ? fromClaudeCodeName(block.name ?? "", tools: currentTools) : (block.name ?? "")
                        let tool = ToolCall(id: block.id ?? "", name: toolName, arguments: [:])
                        output.content.append(.toolCall(tool))
                        indexMap[index] = output.content.count - 1
                        toolCallPartials[index] = ToolCallArgumentsStream()
                        stream.push(.toolCallStart(contentIndex: output.content.count - 1, partial: output))
                    default:
                        break
                    }
                case .contentBlockDelta:
                    if let index = event.index, let raw = decodedEvent.rawDelta?.value as? [String: Any] {
                        rawContent.apply(index: index, delta: raw)
                    }
                    guard let index = event.index, let contentIndex = indexMap[index] else { break }
                    if let deltaType = event.delta?.type {
                        switch deltaType {
                        case "text_delta":
                            if case .text(var textBlock) = output.content[contentIndex] {
                                let deltaText = event.delta?.text ?? ""
                                textBlock.text += deltaText
                                output.content[contentIndex] = .text(textBlock)
                                stream.push(.textDelta(contentIndex: contentIndex, delta: deltaText, partial: output))
                            }
                        case "thinking_delta":
                            if case .thinking(var thinkingBlock) = output.content[contentIndex] {
                                let deltaText = event.delta?.thinking ?? ""
                                thinkingBlock.thinking += deltaText
                                output.content[contentIndex] = .thinking(thinkingBlock)
                                stream.push(.thinkingDelta(contentIndex: contentIndex, delta: deltaText, partial: output))
                            }
                        case "input_json_delta":
                            if case .toolCall(var toolCall) = output.content[contentIndex] {
                                let deltaText = event.delta?.partialJson ?? ""
                                let arguments = toolCallPartials[index] ?? ToolCallArgumentsStream()
                                toolCallPartials[index] = arguments
                                toolCall.arguments = arguments.append(deltaText)
                                toolCall.argumentsJSON = nil
                                output.content[contentIndex] = .toolCall(toolCall)
                                stream.push(.toolCallDelta(contentIndex: contentIndex, delta: deltaText, partial: output))
                            }
                        case "signature_delta":
                            if case .thinking(var thinkingBlock) = output.content[contentIndex] {
                                let signature = event.delta?.signature ?? ""
                                thinkingBlock.thinkingSignature = (thinkingBlock.thinkingSignature ?? "") + signature
                                output.content[contentIndex] = .thinking(thinkingBlock)
                            }
                        default:
                            break
                        }
                    }
                case .contentBlockStop:
                    if let index = event.index { rawContent.stop(index: index) }
                    guard let index = event.index, let contentIndex = indexMap[index] else { break }
                    switch output.content[contentIndex] {
                    case .text(let textBlock):
                        stream.push(.textEnd(contentIndex: contentIndex, content: textBlock.text, partial: output))
                    case .thinking(let thinkingBlock):
                        stream.push(.thinkingEnd(contentIndex: contentIndex, content: thinkingBlock.thinking, partial: output))
                    case .toolCall(var toolCall):
                        toolCall.finalizeArguments(from: toolCallPartials.removeValue(forKey: index)?.text ?? "")
                        output.content[contentIndex] = .toolCall(toolCall)
                        stream.push(.toolCallEnd(contentIndex: contentIndex, toolCall: toolCall, partial: output))
                    default:
                        break
                    }
                case .messageDelta:
                    if let transformations = decodedEvent.inputTransformations { inputTransformations = transformations }
                    if let stopReason = event.delta?.stopReason {
                        output.rawStopReason = stopReason
                        let result = mapAnthropicStopReason(
                            stopReason,
                            refusalExplanation: decodedEvent.refusalExplanation
                        )
                        output.stopReason = result.stopReason
                        if let errorMessage = result.errorMessage {
                            output.errorMessage = errorMessage
                        }
                    }
                    if let usage = event.usage {
                        let input = usage.inputTokens ?? output.usage.input
                        let outputTokens = usage.outputTokens
                        let cacheRead = usage.cacheReadInputTokens ?? output.usage.cacheRead
                        let cacheWrite = usage.cacheCreationInputTokens ?? output.usage.cacheWrite
                        let cacheWrite1h = decodedEvent.cacheWrite1h ?? output.usage.cacheWrite1h
                        let previousImageOutput = output.usage.imageOutput
                        output.usage = makeAnthropicUsage(
                            input: input,
                            output: outputTokens,
                            cacheRead: cacheRead,
                            cacheWrite: cacheWrite,
                            reasoning: usage.thinkingTokens ?? output.usage.reasoning
                        )
                        output.usage.imageOutput = previousImageOutput
                        output.usage.cacheWrite1h = cacheWrite1h
                        calculateCost(model: usageModel, usage: &output.usage)
                    }
                case .messageStop:
                    break
                case .none:
                    break
                }
            }

            if options.signal?.isCancelled == true {
                throw AnthropicStreamError.aborted
            }

            if output.stopReason == .pending {
                throw AnthropicStreamError.apiError("Anthropic stream ended without a stop reason")
            }
            if output.stopReason == .aborted {
                throw AnthropicStreamError.aborted
            }
            if output.stopReason == .error {
                throw AnthropicStreamError.apiError(output.errorMessage ?? "An unknown error occurred")
            }

            if let content = rawContent.unmodeledContent
                ?? (keepsContent || output.rawStopReason == "pause_turn" ? rawContent.content : nil) {
                output.providerContent = AnyCodable(anthropicToolUseNames(content, assistant: output, claudeCodeToolNames: false))
            }

            if let recordedThread, let recordedFullBody, let replyId = output.responseId,
               output.responseModel == nil {
                let converted = convertAnthropicMessages(model: model, messages: [.assistant(output)],
                    claudeCodeToolNames: claudeCodeToolNames).0.filter { $0.role == "assistant" }
                let replyEncoder = JSONEncoder()
                replyEncoder.keyEncodingStrategy = .convertToSnakeCase
                if let reply = converted.first,
                   let data = try? replyEncoder.encode(reply),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let reply = restoreAnthropicProviderContent(json,
                        replies: anthropicProviderContentByResponse(model: model, messages: [.assistant(output)],
                            claudeCodeToolNames: claudeCodeToolNames))
                    try AnthropicMessageThreadStore.shared.record(recordedThread, model: model,
                        fullBody: recordedFullBody, betas: recordedBetas, reply: reply, replyId: replyId)
                }
            }

            if let inputTransformations, !inputTransformations.isEmpty {
                var diagnostics = output.diagnostics ?? []
                diagnostics.append(AssistantMessageDiagnostic(
                    type: "anthropic_input_transformations",
                    details: ["transformations": AnyCodable(inputTransformations.map { $0.mapValues(\.value) })]
                ))
                output.diagnostics = diagnostics
            }
            stream.push(.done(reason: output.stopReason, message: output))
            stream.end()
        } catch {
            logAnthropicDebug("anthropic error model=\(model.id) baseUrl=\(model.baseUrl) type=\(String(describing: type(of: error)))")
            if let apiError = error as? APIError {
                logAnthropicDebug("anthropic apiError=\(apiError.displayDescription)")
                if let debugService, let debugParameters {
                    await debugNonStreamingError(debugService, debugParameters)
                }
            } else {
                logAnthropicDebug("anthropic errorDescription=\(error.localizedDescription)")
            }
            output.stopReason = options.signal?.isCancelled == true ? .aborted : .error
            output.errorMessage = retryAwareErrorDescription(error)
            stream.push(.error(reason: output.stopReason, error: output))
            stream.end()
        }
    }

    return stream
}

private func buildAnthropicParameters(
    model: Model,
    context: TranscriptContext,
    options: AnthropicOptions,
    claudeCodeToolNames: Bool,
    compat: ResolvedAnthropicCompat,
    orderedTools: [AITool]
) -> (MessageParameter, [AnthropicSystemInsertion]) {
    let (messages, insertions) = convertAnthropicMessages(
        model: model,
        messages: withoutInitialSystemMessage(context.messages),
        claudeCodeToolNames: claudeCodeToolNames
    )
    let maxTokens = options.maxTokens ?? model.maxTokens

    var system: MessageParameter.System? = nil
    if let head = getInitialSystemMessage(context.messages) {
        let prompt = getSystemMessageText(head)
        if !prompt.isEmpty { system = .text(sanitizeSurrogates(prompt)) }
    }

    let tools = orderedTools.isEmpty ? nil : convertAnthropicTools(orderedTools, claudeCodeToolNames: claudeCodeToolNames)

    let thinkingEnabled = options.thinkingEnabled == true && model.reasoning
    let thinking: MessageParameter.Thinking? = {
        guard thinkingEnabled else { return nil }
        return MessageParameter.Thinking(budgetTokens: options.thinkingBudgetTokens ?? 1024)
    }()

    // Do NOT send temperature when thinking is enabled (incompatible with both
    // adaptive and budget-based thinking).
    let temperature = thinkingEnabled || !compat.supportsTemperature ? nil : options.temperature

    let toolChoice = options.toolChoice.map { convertAnthropicToolChoice($0, claudeCodeToolNames: claudeCodeToolNames) }

    let anthroModel = mapAnthropicModel(model.id)

    let parameters = MessageParameter(
        model: anthroModel,
        messages: messages,
        maxTokens: maxTokens,
        system: system,
        stream: true,
        temperature: temperature,
        tools: tools,
        toolChoice: toolChoice,
        thinking: thinking
    )
    return (parameters, insertions)
}

private let anthropicMessageSseEvents: Set<String> = [
    "message_start",
    "message_delta",
    "message_stop",
    "content_block_start",
    "content_block_delta",
    "content_block_stop",
]

struct AnthropicServerSentEvent {
    var event: String?
    var data: String
    var raw: [String]
}

private struct AnthropicSSEDecoder {
    var event: String?
    var data: [String] = []
    var raw: [String] = []

    mutating func decode(line: String) -> AnthropicServerSentEvent? {
        let normalized = line.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
        if normalized.isEmpty {
            return flush()
        }

        if normalized.hasPrefix(":") {
            raw.append(normalized)
            return nil
        }

        let parts = normalized.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let fieldName = parts.first.map(String.init) ?? normalized
        var value = parts.count > 1 ? String(parts[1]) : ""
        if value.hasPrefix(" ") {
            value.removeFirst()
        }

        if fieldName == "event" {
            // Line-based byte streams (AsyncLineSequence) swallow the blank
            // lines that delimit SSE events, so a new event field arriving
            // with data buffered means the previous event is complete.
            let pending = data.isEmpty ? nil : flush()
            raw.append(normalized)
            event = value
            return pending
        }
        raw.append(normalized)
        if fieldName == "data" {
            data.append(value)
        }
        return nil
    }

    mutating func flush() -> AnthropicServerSentEvent? {
        guard event != nil || !data.isEmpty else { return nil }
        let result = AnthropicServerSentEvent(event: event, data: data.joined(separator: "\n"), raw: raw)
        event = nil
        data = []
        raw = []
        return result
    }
}

func decodeAnthropicSSELines(_ lines: [String]) throws -> [MessageStreamResponse] {
    try decodeAnthropicSSEEvents(lines).map(\.response)
}

/// Same decode as `decodeAnthropicSSELines`, but preserves the fields that `MessageStreamResponse`
/// cannot carry (thinking signature, refusal explanation).
func decodeAnthropicSSEEvents(_ lines: [String]) throws -> [AnthropicDecodedMessageEvent] {
    var decoder = AnthropicSSEDecoder()
    var events: [AnthropicDecodedMessageEvent] = []
    var sawMessageStart = false
    var sawMessageStop = false

    func append(_ event: AnthropicDecodedMessageEvent) {
        if event.response.type == "message_start" {
            sawMessageStart = true
        } else if event.response.type == "message_stop" {
            sawMessageStop = true
        }
        events.append(event)
    }

    for line in lines {
        if let sse = decoder.decode(line: line),
           let event = try decodeAnthropicMessageEvent(sse) {
            append(event)
        }
    }
    if let sse = decoder.flush(),
       let event = try decodeAnthropicMessageEvent(sse) {
        append(event)
    }

    if sawMessageStart && !sawMessageStop {
        throw AnthropicTolerantStreamError.messageStopMissing
    }
    return events
}

struct AnthropicDecodedMessageEvent {
    let response: MessageStreamResponse
    let initialThinkingSignature: String?
    /// `delta.stop_details.explanation` from a `message_delta` event. `MessageStreamResponse.Delta`
    /// (vendored in SwiftAnthropic) has no `stop_details` field, so it is read out of the raw JSON.
    let refusalExplanation: String?
    let servingModel: String?
    let cacheWrite1h: Int?
    let inputTransformations: [[String: AnyCodable]]?
    let rawContentBlock: AnyCodable?
    let rawDelta: AnyCodable?
}

private func decodeAnthropicMessageEvent(_ sse: AnthropicServerSentEvent) throws -> AnthropicDecodedMessageEvent? {
    if sse.event == "error" {
        throw AnthropicTolerantStreamError.sseError(sse.data)
    }
    guard let eventName = sse.event, anthropicMessageSseEvents.contains(eventName) else {
        return nil
    }
    do {
        return try decodeAnthropicJSONEvent(sse.data)
    } catch {
        throw AnthropicTolerantStreamError.invalidEvent(eventName: eventName, data: sse.data, raw: sse.raw, underlying: error)
    }
}

private func decodeAnthropicJSONEvent(_ json: String) throws -> AnthropicDecodedMessageEvent {
    guard let data = repairedAnthropicJSON(json).data(using: .utf8) else {
        throw AnthropicTolerantStreamError.invalidUTF8
    }
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let response = try decoder.decode(MessageStreamResponse.self, from: data)
    let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    let contentBlock = root?["content_block"] as? [String: Any]
    let delta = root?["delta"] as? [String: Any]
    let stopDetails = delta?["stop_details"] as? [String: Any]
    let message = root?["message"] as? [String: Any]
    let usage = (message?["usage"] ?? root?["usage"]) as? [String: Any]
    let cacheCreation = usage?["cache_creation"] as? [String: Any]
    let transformationSource = response.type == "message_start" ? message : root
    let transformations = (transformationSource?["input_transformations"] as? [[String: Any]])?.map { item in
        var result: [String: AnyCodable] = [:]
        for key in ["type", "path", "reason"] {
            if let value = item[key], !(value is NSNull) { result[key] = AnyCodable(value) }
        }
        return result
    }
    return AnthropicDecodedMessageEvent(
        response: response,
        initialThinkingSignature: contentBlock?["signature"] as? String,
        refusalExplanation: stopDetails?["explanation"] as? String,
        servingModel: message?["model"] as? String,
        cacheWrite1h: cacheCreation?["ephemeral_1h_input_tokens"] as? Int,
        inputTransformations: transformations,
        rawContentBlock: contentBlock.map(AnyCodable.init),
        rawDelta: delta.map(AnyCodable.init)
    )
}

private func repairedAnthropicJSON(_ json: String) -> String {
    let validEscapes: Set<Character> = ["\"", "\\", "/", "b", "f", "n", "r", "t", "u"]
    var repaired = ""
    var inString = false
    var index = json.startIndex

    while index < json.endIndex {
        let char = json[index]
        if !inString {
            repaired.append(char)
            if char == "\"" {
                inString = true
            }
            index = json.index(after: index)
            continue
        }

        if char == "\"" {
            repaired.append(char)
            inString = false
            index = json.index(after: index)
            continue
        }

        if char == "\\" {
            let nextIndex = json.index(after: index)
            guard nextIndex < json.endIndex else {
                repaired.append("\\\\")
                index = nextIndex
                continue
            }
            let next = json[nextIndex]
            if next == "u" {
                let hexStart = json.index(after: nextIndex)
                let hexEnd = json.index(hexStart, offsetBy: 4, limitedBy: json.endIndex) ?? json.endIndex
                let digits = String(json[hexStart..<hexEnd])
                if digits.count == 4, digits.allSatisfy(\.isHexDigit) {
                    repaired.append("\\u\(digits)")
                    index = hexEnd
                    continue
                }
            }
            if validEscapes.contains(next) {
                repaired.append("\\")
                repaired.append(next)
                index = json.index(after: nextIndex)
                continue
            }
            repaired.append("\\\\")
            index = nextIndex
            continue
        }

        if char.isASCII, let scalar = char.unicodeScalars.first, scalar.value <= 0x1f {
            switch char {
            case "\u{08}":
                repaired.append("\\b")
            case "\u{0C}":
                repaired.append("\\f")
            case "\n":
                repaired.append("\\n")
            case "\r":
                repaired.append("\\r")
            case "\t":
                repaired.append("\\t")
            default:
                repaired.append(String(format: "\\u%04x", scalar.value))
            }
        } else {
            repaired.append(char)
        }
        index = json.index(after: index)
    }

    return repaired
}

private func streamAnthropicMessagesWithFederation(
    federation: AnthropicFederationConfig?,
    federationClient: any ProviderHTTPClient,
    apiKey: String,
    usesBearerTransport: Bool,
    baseUrl: String,
    betaHeaders: [String]?,
    httpClient: HTTPClient,
    parameters: MessageParameter,
    onResponse: ResponseHandler?,
    model: Model,
    onProviderStreamEvent: ProviderStreamEventHandler?
) async throws -> AsyncThrowingStream<AnthropicDecodedMessageEvent, Error> {
    var token = apiKey
    var betas = betaHeaders
    if let federation {
        token = try await anthropicFederationToken(config: federation, baseUrl: baseUrl, client: federationClient)
        var features = betas ?? []
        if !features.contains("oauth-2025-04-20") { features.append("oauth-2025-04-20") }
        betas = features
    }
    do {
        return try await streamAnthropicMessagesTolerant(
            apiKey: token, usesBearerTransport: federation != nil || usesBearerTransport,
            baseUrl: baseUrl, betaHeaders: betas, httpClient: httpClient, parameters: parameters,
            onResponse: onResponse, model: model, onProviderStreamEvent: onProviderStreamEvent
        )
    } catch StreamError.providerRequest(let status, _, _) where status == 401 && federation != nil {
        guard let federation else { throw StreamError.missingApiKey(model.provider) }
        token = try await anthropicFederationToken(
            config: federation, baseUrl: baseUrl, client: federationClient, forceRefresh: true
        )
        return try await streamAnthropicMessagesTolerant(
            apiKey: token, usesBearerTransport: true, baseUrl: baseUrl, betaHeaders: betas,
            httpClient: httpClient, parameters: parameters, onResponse: onResponse,
            model: model, onProviderStreamEvent: onProviderStreamEvent
        )
    }
}

private func streamAnthropicMessagesTolerant(
    apiKey: String,
    usesBearerTransport: Bool,
    baseUrl: String,
    betaHeaders: [String]?,
    httpClient: HTTPClient,
    parameters: MessageParameter,
    onResponse: ResponseHandler?,
    model: Model,
    onProviderStreamEvent: ProviderStreamEventHandler?
) async throws -> AsyncThrowingStream<AnthropicDecodedMessageEvent, Error> {
    var localParameters = parameters
    localParameters.stream = true
    let body = try anthropicJSONBody(localParameters)
    let url = try anthropicMessagesURL(baseUrl: baseUrl)
    var headers: [String: String] = [
        "Content-Type": "application/json",
        "anthropic-version": "2023-06-01",
    ]
    // OAuth access tokens must be sent as a bearer token (matching upstream
    // pi's authToken usage); x-api-key is rejected with a 401 for them.
    for (name, value) in anthropicAuthenticationHeaders(
        apiKey: apiKey,
        usesBearerTransport: usesBearerTransport
    ) {
        headers[name] = value
    }
    if let betaHeaders, !betaHeaders.isEmpty {
        headers["anthropic-beta"] = betaHeaders.joined(separator: ",")
    }
    let request = HTTPRequest(url: url, method: .post, headers: headers, body: body)
    let (byteStream, response) = try await httpClient.bytes(for: request)
    let snapshot = anthropicResponseSnapshot(response)
    guard snapshot.statusCode == 200 else {
        let body = try await collectAnthropicHTTPBody(byteStream)
        let message = String(data: body, encoding: .utf8) ?? "HTTP \(snapshot.statusCode)"
        throw StreamError.providerRequest(
            statusCode: snapshot.statusCode,
            headers: snapshot.headers,
            message: message
        )
    }
    onResponse?(snapshot)
    return decodeAnthropicSSEStream(byteStream, model: model, onProviderStreamEvent: onProviderStreamEvent)
}

private func anthropicJSONBody(_ parameters: MessageParameter) throws -> Data {
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    // Stable tool-input ordering keeps replayed history eligible for prompt caching.
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(parameters)
}

private func anthropicMessagesURL(baseUrl: String) throws -> URL {
    var trimmed = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
        trimmed = "https://api.anthropic.com"
    }
    if trimmed.hasSuffix("/") {
        trimmed.removeLast()
    }
    guard let url = URL(string: trimmed + "/v1/messages") else {
        throw AnthropicTolerantStreamError.invalidBaseUrl(baseUrl)
    }
    return url
}

private func anthropicResponseSnapshot(_ response: HTTPResponse) -> ResponseSnapshot {
    var statusCode = 0
    var headers: [String: String] = [:]
    for child in Mirror(reflecting: response).children {
        switch child.label {
        case "statusCode":
            statusCode = child.value as? Int ?? statusCode
        case "headers":
            headers = child.value as? [String: String] ?? headers
        default:
            continue
        }
    }
    return ResponseSnapshot(statusCode: statusCode, headers: headers)
}

private func decodeAnthropicSSEStream(
    _ stream: HTTPByteStream, model: Model, onProviderStreamEvent: ProviderStreamEventHandler?
) -> AsyncThrowingStream<AnthropicDecodedMessageEvent, Error> {
    let frames = anthropicSSEEvents(from: stream)
    return AsyncThrowingStream<AnthropicDecodedMessageEvent, Error> { continuation in
        let task = Task {
            var sawMessageStart = false
            var sawMessageStop = false

            do {
                for try await sse in frames {
                    if let data = repairedAnthropicJSON(sse.data).data(using: .utf8) {
                        try await emitProviderStreamEvent(json: data, model: model, handler: onProviderStreamEvent)
                    }
                    guard let event = try decodeAnthropicMessageEvent(sse) else { continue }
                    if event.response.type == "message_start" {
                        sawMessageStart = true
                    } else if event.response.type == "message_stop" {
                        sawMessageStop = true
                    }
                    continuation.yield(event)
                }
                if sawMessageStart && !sawMessageStop {
                    throw AnthropicTolerantStreamError.messageStopMissing
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { @Sendable _ in task.cancel() }
    }
}

private func anthropicSSEEvents(from stream: HTTPByteStream) -> AsyncThrowingStream<AnthropicServerSentEvent, Error> {
    AsyncThrowingStream { continuation in
        let task = Task {
            do {
                switch stream {
                case .bytes(let bytes):
                    for try await event in iterateSseEvents(bytes: bytes) {
                        continuation.yield(AnthropicServerSentEvent(event: event.event, data: event.data, raw: event.raw))
                    }
                case .lines(let lines):
                    // The SDK line sequence omits empty delimiters. A new event field ends a pending event.
                    var decoder = AnthropicSSEDecoder()
                    for try await line in lines {
                        if let event = decoder.decode(line: line) { continuation.yield(event) }
                    }
                    if let event = decoder.flush() { continuation.yield(event) }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { @Sendable _ in task.cancel() }
    }
}

private func mapAnthropicModel(_ id: String) -> SwiftAnthropic.Model {
    switch id {
    case "claude-3-5-haiku-latest":
        return .claude35Haiku
    default:
        return .other(id)
    }
}

/// Check if a model supports adaptive thinking.
/// These models have interleaved thinking built-in and don't need the beta header.
/// v0.67.5 added Opus 4.7 to this list.
private func supportsAdaptiveThinking(_ modelId: String) -> Bool {
    modelId.contains("opus-4-6") || modelId.contains("opus-4.6") ||
    modelId.contains("sonnet-4-6") || modelId.contains("sonnet-4.6") ||
    modelId.contains("opus-4-7") || modelId.contains("opus-4.7") ||
    modelId.contains("opus-4-8") || modelId.contains("opus-4.8") ||
    modelId.contains("sonnet-5") || modelId.contains("fable-5")
}

/// Maps an adaptive thinking effort level to a token budget.
private func adaptiveThinkingBudget(effort: ThinkingLevel, maxTokens: Int) -> Int {
    switch effort {
    case .minimal:
        return max(1024, maxTokens / 8)
    case .low:
        return max(1024, maxTokens / 4)
    case .medium:
        return max(2048, maxTokens / 2)
    case .high:
        return max(4096, maxTokens)
    case .xhigh:
        return max(8192, maxTokens * 2)
    case .max:
        return max(8192, maxTokens * 2)
    }
}

func buildAnthropicBetaHeaders(
    apiKey: String,
    interleavedThinking: Bool,
    provider: String,
    modelId: String = "",
    hasTools: Bool = true,
    supportsEagerToolInputStreaming: Bool = false
) -> [String]? {
    let env = ProcessInfo.processInfo.environment
    let disableFlag = (env["PI_DISABLE_ANTHROPIC_BETA"] ?? "").lowercased()
    if disableFlag == "1" || disableFlag == "true" || disableFlag == "yes" {
        return nil
    }
    if let override = env["PI_ANTHROPIC_BETA_HEADERS"] {
        let trimmed = override.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "none" {
            return nil
        }
        let items = trimmed.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return items.isEmpty ? nil : items
    }

    // Adaptive thinking models (Opus 4.6, Sonnet 4.6) have interleaved thinking built-in.
    // The beta header is deprecated/redundant for these models.
    let needsInterleavedBeta = interleavedThinking && !supportsAdaptiveThinking(modelId)

    var headers: [String] = []
    if provider == "github-copilot" {
        if needsInterleavedBeta {
            headers.append("interleaved-thinking-2025-05-14")
        }
    } else {
        if hasTools && !supportsEagerToolInputStreaming {
            headers.append("fine-grained-tool-streaming-2025-05-14")
        }
        if needsInterleavedBeta {
            headers.append("interleaved-thinking-2025-05-14")
        }
    }
    if isAnthropicOAuthToken(apiKey) {
        headers.insert("oauth-2025-04-20", at: 0)
        headers.insert("claude-code-20250219", at: 0)
    }
    return headers.isEmpty ? nil : headers
}

struct AnthropicSystemInsertion: Sendable {
    let index: Int
    let message: SystemMessage
    var toolDefinitions: [[String: AnyCodable]] = []
}

private func convertAnthropicMessages(
    model: Model,
    messages: [Message],
    claudeCodeToolNames: Bool
) -> ([MessageParameter.Message], [AnthropicSystemInsertion]) {
    let normalizeToolCallId: @Sendable (String, Model, AssistantMessage) -> String = { id, _, _ in
        let sanitized = id.replacingOccurrences(of: "[^a-zA-Z0-9_-]", with: "_", options: .regularExpression)
        return String(sanitized.prefix(64))
    }
    let transformed = transformMessages(messages, model: model, normalizeToolCallId: normalizeToolCallId)
    var params: [MessageParameter.Message] = []
    var insertions: [AnthropicSystemInsertion] = []
    var pendingSystemMessages: [SystemMessage] = []
    func flushSystemMessages() {
        insertions.append(contentsOf: pendingSystemMessages.map { AnthropicSystemInsertion(index: params.count, message: $0) })
        pendingSystemMessages.removeAll()
    }

    var index = 0
    while index < transformed.count {
        let msg = transformed[index]
        switch msg {
        case .system(let system):
            pendingSystemMessages.append(system)
        case .user(let user):
            let content = convertUserContent(model: model, content: user.content)
            if let content {
                params.append(MessageParameter.Message(role: .user, content: content))
            }
        case .assistant(let assistant):
            let contentObjects = anthropicProviderContent(assistant, model: model) != nil
                ? [.text(anthropicProviderContentPlaceholder(assistant))]
                : convertAssistantContent(assistant, claudeCodeToolNames: claudeCodeToolNames,
                    allowEmptySignature: model.compat?.allowEmptySignature == true)
            if !contentObjects.isEmpty {
                flushSystemMessages()
                params.append(MessageParameter.Message(role: .assistant, content: .list(contentObjects)))
            }
        case .toolResult:
            var toolResults: [MessageParameter.Message.Content.ContentObject] = []
            var errorImages: [MessageParameter.Message.Content.ContentObject] = []
            var lookahead = index
            while lookahead < transformed.count, case .toolResult(let tool) = transformed[lookahead] {
                let split = splitErrorToolResultImages(tool)
                var result = tool
                if let split { result.content = split.content }
                toolResults.append(convertToolResultContent(toolResult: result))
                if let split {
                    errorImages.append(.text(split.caption))
                    for image in split.images {
                        if let media = anthropicMediaType(from: image.mimeType) {
                            let source = MessageParameter.Message.Content.ImageSource(type: .base64, mediaType: media, data: image.data)
                            errorImages.append(.image(source))
                        }
                    }
                }
                lookahead += 1
            }
            index = lookahead - 1
            params.append(MessageParameter.Message(role: .user, content: .list(toolResults + errorImages)))
        }
        index += 1
    }
    flushSystemMessages()
    return (params, insertions)
}

private func convertUserContent(model: Model, content: UserContent) -> MessageParameter.Message.Content? {
    switch content {
    case .text(let text):
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        return .text(sanitizeSurrogates(text))
    case .blocks(let blocks):
        var objects: [MessageParameter.Message.Content.ContentObject] = []
        for block in blocks {
            switch block {
            case .text(let textBlock):
                let trimmed = textBlock.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                objects.append(.text(sanitizeSurrogates(textBlock.text)))
            case .image(let imageBlock):
                if model.input.contains(.image), let media = anthropicMediaType(from: imageBlock.mimeType) {
                    let source = MessageParameter.Message.Content.ImageSource(type: .base64, mediaType: media, data: imageBlock.data)
                    objects.append(.image(source))
                }
            default:
                continue
            }
        }
        if objects.isEmpty { return nil }
        return .list(objects)
    }
}

private func convertAssistantContent(_ assistant: AssistantMessage, claudeCodeToolNames: Bool,
                                     allowEmptySignature: Bool) -> [MessageParameter.Message.Content.ContentObject] {
    var objects: [MessageParameter.Message.Content.ContentObject] = []
    for block in assistant.content {
        switch block {
        case .text(let textBlock):
            let trimmed = textBlock.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            objects.append(.text(sanitizeSurrogates(textBlock.text)))
        case .thinking(let thinkingBlock):
            // Redacted thinking: pass the opaque payload back as redacted_thinking
            if thinkingBlock.redacted == true {
                if let signature = thinkingBlock.thinkingSignature {
                    objects.append(.redactedThinking(signature))
                }
                continue
            }
            let trimmed = thinkingBlock.thinking.trimmingCharacters(in: .whitespacesAndNewlines)
            let signature = thinkingBlock.thinkingSignature
            let hasSignature = signature?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            if trimmed.isEmpty && !hasSignature { continue }
            if hasSignature {
                objects.append(.thinking(sanitizeSurrogates(thinkingBlock.thinking), signature ?? ""))
            } else if allowEmptySignature {
                objects.append(.thinking(sanitizeSurrogates(thinkingBlock.thinking), ""))
            } else {
                objects.append(.text(sanitizeSurrogates(thinkingBlock.thinking)))
            }
        case .toolCall(let toolCall):
            let toolInput = convertToolArguments(toolCall.arguments)
            let toolName = claudeCodeToolNames ? toClaudeCodeName(toolCall.name) : toolCall.name
            objects.append(.toolUse(sanitizeToolCallId(toolCall.id), toolName, toolInput))
        default:
            continue
        }
    }
    return objects
}

private func convertToolResultContent(toolResult: ToolResultMessage) -> MessageParameter.Message.Content.ContentObject {
    let textResult = toolResult.content.compactMap { block -> String? in
        if case .text(let textBlock) = block { return textBlock.text }
        return nil
    }.joined(separator: "\n")
    let content = sanitizeSurrogates(textResult.isEmpty ? "(see attached image)" : textResult)
    let toolResultObject = MessageParameter.Message.Content.ContentObject.toolResult(
        sanitizeToolCallId(toolResult.toolCallId),
        content,
        isError: toolResult.isError
    )
    return toolResultObject
}

// The SDK permits only String tool-result content. Restore the image arrays in
// the encoded request before payload callbacks and transport use the body.
func restoreAnthropicToolResultContent(_ body: Data, model: Model, messages: [Message]) throws -> Data {
    let transformed = transformMessages(messages, model: model) { id, _, _ in
        String(id.replacingOccurrences(of: "[^a-zA-Z0-9_-]", with: "_", options: .regularExpression).prefix(64))
    }
    let results = transformed.compactMap { message -> ToolResultMessage? in
        if case .toolResult(let result) = message { return result }
        return nil
    }
    guard results.contains(where: { !$0.isError && $0.content.contains { if case .image = $0 { return true }; return false } }) else { return body }
    var payload = try JSONSerialization.jsonObject(with: body) as? [String: Any] ?? [:]
    guard var wireMessages = payload["messages"] as? [[String: Any]] else { return body }
    var resultIndex = 0
    for messageIndex in wireMessages.indices {
        guard var blocks = wireMessages[messageIndex]["content"] as? [[String: Any]] else { continue }
        for blockIndex in blocks.indices where blocks[blockIndex]["type"] as? String == "tool_result" {
            guard resultIndex < results.count else { continue }
            let result = results[resultIndex]
            resultIndex += 1
            guard !result.isError, result.content.contains(where: { if case .image = $0 { return true }; return false }) else { continue }
            var content: [[String: Any]] = result.content.compactMap { block in
                switch block {
                case .text(let text): return ["type": "text", "text": sanitizeSurrogates(text.text)]
                case .image(let image): return ["type": "image", "source": ["type": "base64", "media_type": image.mimeType, "data": image.data]]
                default: return nil
                }
            }
            if !content.contains(where: { $0["type"] as? String == "text" }) {
                content.insert(["type": "text", "text": "(see attached image)"], at: 0)
            }
            blocks[blockIndex]["content"] = content
        }
        wireMessages[messageIndex]["content"] = blocks
    }
    payload["messages"] = wireMessages
    return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
}

private func convertAnthropicTools(_ tools: [AITool], claudeCodeToolNames: Bool) -> [MessageParameter.Tool] {
    tools.compactMap { tool in
        let schema = anthropicJSONSchema(from: tool.parameters)
        let toolName = claudeCodeToolNames ? toClaudeCodeName(tool.name) : tool.name
        return .function(name: toolName, description: tool.description, inputSchema: schema)
    }
}

private func anthropicJSONSchema(from parameters: [String: AnyCodable]) -> JSONSchema? {
    let jsonObject = parameters.mapValues { $0.jsonValue }
    guard JSONSerialization.isValidJSONObject(jsonObject),
          let data = try? JSONSerialization.data(withJSONObject: jsonObject, options: []) else {
        return nil
    }
    return try? JSONDecoder().decode(JSONSchema.self, from: data)
}

private func convertAnthropicToolChoice(
    _ choice: AnthropicToolChoice, claudeCodeToolNames: Bool
) -> MessageParameter.ToolChoice {
    switch choice {
    case .auto:
        return .init(type: .auto)
    case .any:
        return .init(type: .any)
    case .none:
        return .init(type: .auto, disableParallelToolUse: true)
    case .tool(let name):
        // Swift-only (since 2dc0e13): a forced choice names the tool as the request declares it.
        // The tag passes the name unchanged (anthropic-messages.ts:1498-1502), which names an
        // undeclared tool when the declarations use Claude Code's names.
        return .init(type: .tool, name: claudeCodeToolNames ? toClaudeCodeName(name) : name)
    }
}

func anthropicCacheTtl(baseUrl: String, provider: String = "", supportsLongCacheRetention: Bool = true,
                       cacheRetention: CacheRetention? = nil, env: [String: String]? = nil) -> String? {
    let isLong: Bool
    if let cacheRetention {
        isLong = cacheRetention == .long
    } else {
        isLong = getProviderEnvValue("PI_CACHE_RETENTION", env: env)?.lowercased() == "long"
    }
    guard isLong else { return nil }
    guard supportsLongCacheRetention else { return nil }
    guard provider == "github-copilot" || baseUrl.contains("api.anthropic.com") else { return nil }
    return "1h"
}

private func buildAnthropicHttpClient(
    providerHTTPClient: (any ProviderHTTPClient)?,
    isOAuthToken: Bool,
    isFederated: Bool,
    extraHeaders: ProviderHeaders,
    metadataUserId: String?,
    cacheTtl: String?,
    cacheEnabled: Bool,
    supportsEagerToolInputStreaming: Bool,
    supportsCacheControlOnTools: Bool,
    thinkingDisabled: Bool,
    strictToolSchemas: [String: [String: AnyCodable]] = [:],
    rawRequestBody: Data? = nil
) -> HTTPClient {
    var merged = extraHeaders
    if isOAuthToken {
        if !providerHeadersContain(merged, name: "user-agent") {
            merged.updateValue("claude-cli/\(claudeCodeVersion)", forKey: "user-agent")
        }
        if !providerHeadersContain(merged, name: "x-app") {
            merged.updateValue("cli", forKey: "x-app")
        }
    }
    let base: any HTTPClient = if let providerHTTPClient {
        ProviderAnthropicHTTPClient(base: providerHTTPClient)
    } else {
        HTTPClientFactory.createDefault()
    }
    return AnthropicHeaderInjectingHTTPClient(
        base: base,
        extraHeaders: merged,
        cacheTtl: cacheTtl,
        cacheEnabled: cacheEnabled,
        metadataUserId: metadataUserId,
        supportsEagerToolInputStreaming: supportsEagerToolInputStreaming,
        supportsCacheControlOnTools: supportsCacheControlOnTools,
        thinkingDisabled: thinkingDisabled,
        strictToolSchemas: strictToolSchemas,
        isOAuthToken: isOAuthToken,
        isFederated: isFederated,
        rawRequestBody: rawRequestBody
    )
}

private struct ProviderAnthropicHTTPClient: HTTPClient {
    let base: any ProviderHTTPClient

    func data(for request: HTTPRequest) async throws -> (Data, HTTPResponse) {
        let response = try await base.send(try urlRequest(from: request))
        return (
            try await collectProviderHTTPBody(response.body),
            HTTPResponse(statusCode: response.statusCode, headers: response.headers)
        )
    }

    func bytes(for request: HTTPRequest) async throws -> (HTTPByteStream, HTTPResponse) {
        let response = try await base.send(try urlRequest(from: request))
        let stream = AsyncThrowingStream<UInt8, Error> { continuation in
            let task = Task {
                do {
                    for try await chunk in response.body {
                        for byte in chunk {
                            continuation.yield(byte)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (
            .bytes(stream),
            HTTPResponse(statusCode: response.statusCode, headers: response.headers)
        )
    }

    private func urlRequest(from request: HTTPRequest) throws -> URLRequest {
        let mirror = Mirror(reflecting: request)
        var url: URL?
        var method: HTTPMethod?
        var headers: [String: String] = [:]
        var body: Data?
        for child in mirror.children {
            switch child.label {
            case "url": url = child.value as? URL
            case "method": method = child.value as? HTTPMethod
            case "headers": headers = child.value as? [String: String] ?? [:]
            case "body": body = child.value as? Data
            default: break
            }
        }
        guard let url, let method else { throw StreamError.invalidHTTPResponse }
        var result = URLRequest(url: url)
        result.httpMethod = method.rawValue
        result.httpBody = body
        for (name, value) in headers {
            result.setValue(value, forHTTPHeaderField: name)
        }
        return result
    }
}

private func collectAnthropicHTTPBody(_ stream: HTTPByteStream) async throws -> Data {
    var data = Data()
    switch stream {
    case .bytes(let bytes):
        for try await byte in bytes { data.append(byte) }
    case .lines(let lines):
        for try await line in lines {
            data.append(Data(line.utf8))
            data.append(0x0A)
        }
    }
    return data
}

// MARK: - Copilot dynamic headers

/// Checks if any messages contain image content (for Copilot-Vision-Request header).
private func hasCopilotVisionInput(_ messages: [Message]) -> Bool {
    messages.contains { msg in
        switch msg {
        case .system:
            return false
        case .user(let user):
            if case .blocks(let blocks) = user.content {
                return blocks.contains { if case .image = $0 { return true } else { return false } }
            }
            return false
        case .toolResult(let toolResult):
            return toolResult.content.contains { if case .image = $0 { return true } else { return false } }
        case .assistant:
            return false
        }
    }
}

/// Infers X-Initiator value for Copilot requests.
private func inferCopilotInitiator(_ messages: [Message]) -> String {
    guard let last = messages.last else { return "user" }
    if case .user = last { return "user" }
    return "agent"
}

/// Builds dynamic headers for GitHub Copilot requests.
func buildCopilotDynamicHeaders(messages: [Message]) -> [String: String] {
    var headers: [String: String] = [
        "X-Initiator": inferCopilotInitiator(messages),
        "Openai-Intent": "conversation-edits",
    ]
    if hasCopilotVisionInput(messages) {
        headers["Copilot-Vision-Request"] = "true"
    }
    return headers
}

private struct AnthropicHeaderInjectingHTTPClient: HTTPClient {
    let base: HTTPClient
    let extraHeaders: ProviderHeaders
    let cacheTtl: String?
    let cacheEnabled: Bool
    let metadataUserId: String?
    let supportsEagerToolInputStreaming: Bool
    let supportsCacheControlOnTools: Bool
    let thinkingDisabled: Bool
    let strictToolSchemas: [String: [String: AnyCodable]]
    let isOAuthToken: Bool
    let isFederated: Bool
    let rawRequestBody: Data?

    func data(for request: HTTPRequest) async throws -> (Data, HTTPResponse) {
        let updated = injectingHeaders(request)
        return try await base.data(for: updated)
    }

    func bytes(for request: HTTPRequest) async throws -> (HTTPByteStream, HTTPResponse) {
        let updated = injectingHeaders(request)
        return try await base.bytes(for: updated)
    }

    private func injectingHeaders(_ request: HTTPRequest) -> HTTPRequest {
        // SwiftAnthropic doesn't expose HTTPRequest properties publicly; mirror to add headers when possible.
        let mirror = Mirror(reflecting: request)
        var url: URL?
        var method: HTTPMethod?
        var headers: [String: String]?
        var body: Data?

        for child in mirror.children {
            switch child.label {
            case "url":
                url = child.value as? URL
            case "method":
                method = child.value as? HTTPMethod
            case "headers":
                headers = child.value as? [String: String]
            case "body":
                if let data = child.value as? Data {
                    body = data
                } else if let data = child.value as? Data? {
                    body = data
                }
            default:
                continue
            }
        }

        guard let url, let method, let headers else { return request }
        var mergedHeaders = providerHeadersToRecord(
            mergeProviderHeaders(headers, extraHeaders)
        ) ?? [:]
        // A federation token needs this beta after all request header overrides.
        if isFederated {
            let betaName = mergedHeaders.keys.first { $0.lowercased() == "anthropic-beta" } ?? "anthropic-beta"
            var betas = (mergedHeaders[betaName] ?? "").split(separator: ",").map(String.init)
            if !betas.contains("oauth-2025-04-20") { betas.append("oauth-2025-04-20") }
            mergedHeaders[betaName] = betas.joined(separator: ",")
        }
        let updatedBody = injectAnthropicRequestBody(
            body: body,
            ttl: cacheTtl,
            metadataUserId: metadataUserId,
            cacheEnabled: cacheEnabled,
            supportsEagerToolInputStreaming: supportsEagerToolInputStreaming,
            supportsCacheControlOnTools: supportsCacheControlOnTools,
            thinkingDisabled: thinkingDisabled,
            isOAuthToken: isOAuthToken,
            strictToolSchemas: strictToolSchemas
        )
        return HTTPRequest(url: url, method: method, headers: mergedHeaders, body: rawRequestBody ?? updatedBody ?? body)
    }
}

private func extractAnthropicMetadataUserId(_ metadata: [String: AnyCodable]?) -> String? {
    guard let raw = metadata?["user_id"]?.value as? String else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

func injectAnthropicRequestBody(
    body: Data?,
    ttl: String?,
    metadataUserId: String?,
    cacheEnabled: Bool = true,
    supportsEagerToolInputStreaming: Bool = false,
    supportsCacheControlOnTools: Bool = true,
    thinkingDisabled: Bool = false,
    deferredToolNames: Set<String> = [],
    initialToolNames: Set<String> = [],
    nativeToolChanges: Bool = false,
    systemInsertions: [AnthropicSystemInsertion] = [],
    isOAuthToken: Bool = false,
    claudeCodeToolNames: Bool = false,
    strictToolSchemas: [String: [String: AnyCodable]] = [:],
    toolDefinitions: [[String: AnyCodable]]? = nil
) -> Data? {
    guard let body,
          var payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
        return nil
    }

    if cacheEnabled, let system = payload["system"] {
        if let text = system as? String {
            payload["system"] = [cacheTextObject(text: text, ttl: ttl)]
        } else if var list = system as? [[String: Any]] {
            for index in list.indices {
                list[index] = ensureCacheControl(in: list[index], ttl: ttl)
            }
            payload["system"] = list
        }
    }

    // Anthropic's OAuth endpoint only serves Claude Code-shaped requests: the
    // first system block must be its identity line (matching upstream pi).
    if isOAuthToken {
        var spoof: [String: Any] = ["type": "text", "text": "You are Claude Code, Anthropic's official CLI for Claude."]
        if cacheEnabled { spoof["cache_control"] = cacheControlPayload(ttl: ttl) }
        if var list = payload["system"] as? [[String: Any]] {
            list.insert(spoof, at: 0)
            payload["system"] = list
        } else if let system = payload["system"] as? String, !system.isEmpty {
            payload["system"] = [spoof, ["type": "text", "text": sanitizeSurrogates(system)]]
        } else {
            payload["system"] = [spoof]
        }
    }

    if !systemInsertions.isEmpty, var messages = payload["messages"] as? [[String: Any]] {
        var offset = 0
        for insertion in systemInsertions {
            var blocks: [[String: Any]] = []
            let text = renderSystemMessageUpdate(insertion.message)
            if !text.isEmpty { blocks.append(["type": "text", "text": sanitizeSurrogates(text)]) }
            if nativeToolChanges {
                let addedNames = Set((insertion.message.toolsAdded ?? []).map(\.name))
                for tool in insertion.message.toolsRemoved ?? [] where !addedNames.contains(tool.name) {
                    let name = claudeCodeToolNames ? toClaudeCodeName(tool.name) : tool.name
                    blocks.append(["type": "tool_removal", "tool": ["type": "tool_reference", "name": name]])
                }
                for definition in insertion.toolDefinitions {
                    blocks.append(["type": "tool_addition", "tool": ["type": "tool_definition",
                        "definition": definition.mapValues(\.value)]])
                }
            }
            guard !blocks.isEmpty else { continue }
            messages.insert(["role": "system", "content": blocks], at: min(insertion.index + offset, messages.count))
            offset += 1
        }
        payload["messages"] = messages
    }

    if cacheEnabled, var messages = payload["messages"] as? [[String: Any]],
       let lastIndex = messages.indices.last {
        var last = messages[lastIndex]
        if (last["role"] as? String) == "user" || (last["role"] as? String) == "system" {
            if let content = last["content"] as? String {
                last["content"] = [cacheTextObject(text: content, ttl: ttl)]
            } else if var list = last["content"] as? [[String: Any]] {
                if let contentIndex = list.indices.last {
                    let block = list[contentIndex]
                    if shouldAddCacheControl(block) {
                        list[contentIndex] = ensureCacheControl(in: block, ttl: ttl)
                    }
                }
                last["content"] = list
            }
            messages[lastIndex] = last
            payload["messages"] = messages
        }
    }

    if let toolDefinitions, !toolDefinitions.isEmpty {
        payload["tools"] = toolDefinitions.map { $0.mapValues(\.value) }
    }

    // v0.67.4: add a cache_control breakpoint on the last tool definition so tool schemas
    // can be cached independently from transcript updates while preserving existing cache
    // retention behavior.
    if var tools = payload["tools"] as? [[String: Any]], !tools.isEmpty {
        for index in tools.indices {
            if supportsEagerToolInputStreaming {
                tools[index]["eager_input_streaming"] = true
            }
            if let name = tools[index]["name"] as? String,
               deferredToolNames.contains(name) {
                tools[index]["defer_loading"] = true
            }
            if let name = tools[index]["name"] as? String,
               let schema = strictToolSchemas[name] {
                tools[index]["strict"] = true
                tools[index]["input_schema"] = schema.mapValues(\.value)
            }
        }

        if nativeToolChanges {
            let initialLastIndex = tools.indices.last { index in
                guard let name = tools[index]["name"] as? String else { return false }
                return initialToolNames.contains(name)
            }
            if cacheEnabled, supportsCacheControlOnTools, let initialLastIndex {
                tools[initialLastIndex] = ensureCacheControl(in: tools[initialLastIndex], ttl: ttl)
            }
            let placeholder: [String: Any] = [
                "name": "__pi_deferred_placeholder__",
                "description": "Reserved placeholder. Never available. Never call this.",
                "input_schema": ["type": "object", "properties": [:] as [String: Any], "required": [] as [String]],
                "defer_loading": true,
            ]
            tools.insert(placeholder, at: (initialLastIndex ?? -1) + 1)
        } else if cacheEnabled, supportsCacheControlOnTools, let lastToolIndex = tools.indices.last {
            let lastTool = tools[lastToolIndex]
            if lastTool["cache_control"] == nil {
                tools[lastToolIndex] = ensureCacheControl(in: lastTool, ttl: ttl)
            }
        }
        payload["tools"] = tools
    }

    if let metadataUserId {
        payload["metadata"] = ["user_id": metadataUserId]
    }
    if thinkingDisabled {
        payload["thinking"] = ["type": "disabled"]
    }

    return try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
}

private let anthropicStrictUnsupportedKeywords: Set<String> = [
    "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf",
    "maxItems", "uniqueItems", "minContains", "maxContains", "minProperties", "maxProperties",
]

private let anthropicStrictStringFormats: Set<String> = [
    "date-time", "time", "date", "duration", "email", "hostname", "uri", "ipv4", "ipv6", "uuid",
]

private let isAnthropicStrictUnsupportedKeyword: UnsupportedStrictSchemaKeywordCheck = { key, value in
    if anthropicStrictUnsupportedKeywords.contains(key) { return true }
    if key == "minItems" {
        // JSON booleans and strings must not compare equal to numeric 0 or 1.
        return value != AnyCodable(0) && value != AnyCodable(1)
            && value != AnyCodable(0.0) && value != AnyCodable(1.0)
    }
    if key == "format" {
        guard let format = value.value as? String else { return true }
        return !anthropicStrictStringFormats.contains(format)
    }
    return false
}

private func isAnthropicPreferredStrictTool(_ tool: AITool) -> Bool {
    if case .jsonSchema(strict: .prefer) = tool.constrainedSampling { return true }
    return false
}

private func anthropicStrictToolLimitErrorMessage(_ error: Error) -> String? {
    guard case StreamError.providerRequest(let status, _, let body) = error, status == 400,
          let data = body.data(using: .utf8),
          let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let providerError = payload["error"] as? [String: Any],
          providerError["type"] as? String == "invalid_request_error",
          let message = providerError["message"] as? String,
          ["The compiled grammar is too large", "Too many strict tools (",
           "Schemas contains too many parameters with union types ("].contains(where: message.contains)
    else { return nil }
    return message
}

private func anthropicToolDefinitionJSON(
    _ tool: AITool,
    claudeCodeToolNames: Bool,
    supportsEagerToolInputStreaming: Bool,
    supportsStrictTools: Bool,
    disablePreferredStrictTools: Bool = false
) throws -> [String: AnyCodable] {
    let strict: Bool
    if disablePreferredStrictTools && isAnthropicPreferredStrictTool(tool) {
        strict = false
    } else {
        strict = try resolveJsonSchemaStrictSampling(tool: tool, supportsStrictMode: supportsStrictTools,
            isUnsupportedKeyword: isAnthropicStrictUnsupportedKeyword) == true
    }
    let parameters = try getJsonSchemaToolParameters(tool, strict: strict)
    var schema: [String: AnyCodable] = strict ? parameters : [:]
    schema["type"] = AnyCodable("object")
    schema["properties"] = parameters["properties"] ?? AnyCodable([String: Any]())
    schema["required"] = parameters["required"] ?? AnyCodable([String]())
    if let additionalProperties = parameters["additionalProperties"] {
        schema["additionalProperties"] = additionalProperties
    }
    if let dialect = parameters["$schema"] { schema["$schema"] = dialect }
    if let definitions = parameters["$defs"] { schema["$defs"] = definitions }
    if let definitions = parameters["definitions"] { schema["definitions"] = definitions }
    var definition: [String: AnyCodable] = [
        "name": AnyCodable(claudeCodeToolNames ? toClaudeCodeName(tool.name) : tool.name),
        "description": AnyCodable(tool.description),
        "input_schema": AnyCodable(schema.mapValues(\.value)),
    ]
    if supportsEagerToolInputStreaming { definition["eager_input_streaming"] = AnyCodable(true) }
    if strict { definition["strict"] = AnyCodable(true) }
    return definition
}

func injectCacheControl(body: Data?, ttl: String?) -> Data? {
    injectAnthropicRequestBody(body: body, ttl: ttl, metadataUserId: nil)
}

private func cacheTextObject(text: String, ttl: String?) -> [String: Any] {
    var object: [String: Any] = [
        "type": "text",
        "text": text,
    ]
    object["cache_control"] = cacheControlPayload(ttl: ttl)
    return object
}

private func cacheControlPayload(ttl: String?) -> [String: Any] {
    var control: [String: Any] = ["type": "ephemeral"]
    if let ttl {
        control["ttl"] = ttl
    }
    return control
}

private func ensureCacheControl(in block: [String: Any], ttl: String?) -> [String: Any] {
    guard block["cache_control"] == nil else { return block }
    var updated = block
    updated["cache_control"] = cacheControlPayload(ttl: ttl)
    return updated
}

private func shouldAddCacheControl(_ block: [String: Any]) -> Bool {
    guard let type = block["type"] as? String else { return false }
    return type == "text" || type == "image" || type == "tool_result"
        || type == "tool_addition" || type == "tool_removal"
}

func mapAnthropicStopReason(_ reason: String, refusalExplanation: String? = nil) -> StopReasonResult {
    switch reason {
    case "end_turn":
        return StopReasonResult(stopReason: .stop)
    case "max_tokens":
        return StopReasonResult(stopReason: .length)
    case "tool_use":
        return StopReasonResult(stopReason: .toolUse)
    case "refusal":
        // Upstream uses `stopDetails?.explanation || "..."`, so an empty explanation also falls back.
        let explanation = refusalExplanation.flatMap { $0.isEmpty ? nil : $0 }
        return StopReasonResult(
            stopReason: .error,
            errorMessage: explanation ?? "The model refused to complete the request"
        )
    case "pause_turn":
        return StopReasonResult(stopReason: .stop)
    case "stop_sequence":
        return StopReasonResult(stopReason: .stop)
    case "sensitive":
        return StopReasonResult(stopReason: .error, errorMessage: "Provider stopped with: sensitive")
    default:
        return StopReasonResult(stopReason: .error, errorMessage: "Unhandled stop reason: \(reason)")
    }
}

private func sanitizeToolCallId(_ id: String) -> String {
    let allowed = id.map { char -> Character in
        if char.isLetter || char.isNumber || char == "_" || char == "-" {
            return char
        }
        return "_"
    }
    return String(allowed)
}

private func convertToolArguments(_ arguments: [String: AnyCodable]) -> MessageResponse.Content.Input {
    arguments.mapValues { convertDynamicContent($0.value) }
}

private func convertDynamicContent(_ value: Any) -> MessageResponse.Content.DynamicContent {
    switch value {
    case is NSNull:
        return .null
    case let intVal as Int:
        return .integer(intVal)
    case let doubleVal as Double:
        return .double(doubleVal)
    case let stringVal as String:
        return .string(stringVal)
    case let boolVal as Bool:
        return .bool(boolVal)
    case let arrayVal as [Any]:
        return .array(arrayVal.map { convertDynamicContent($0) })
    case let dictVal as [String: Any]:
        return .dictionary(dictVal.mapValues { convertDynamicContent($0) })
    default:
        return .string(String(describing: value))
    }
}

private func anthropicMediaType(from mimeType: String) -> MessageParameter.Message.Content.ImageSource.MediaType? {
    switch mimeType {
    case "image/jpeg", "image/jpg":
        return .jpeg
    case "image/png":
        return .png
    case "image/gif":
        return .gif
    case "image/webp":
        return .webp
    default:
        return nil
    }
}

private enum AnthropicStreamError: LocalizedError {
    case aborted
    case unknown
    case apiError(String)

    var errorDescription: String? {
        switch self {
        case .aborted:
            return "Request was aborted"
        case .unknown:
            return "An unknown error occurred"
        case .apiError(let message):
            return message
        }
    }
}

private enum AnthropicTolerantStreamError: Error, LocalizedError {
    case invalidBaseUrl(String)
    case invalidUTF8
    case sseError(String)
    case invalidEvent(eventName: String, data: String, raw: [String], underlying: Error)
    case messageStopMissing
    case unsuccessfulStatus(Int)

    var errorDescription: String? {
        switch self {
        case .invalidBaseUrl(let baseUrl):
            return "Invalid Anthropic base URL: \(baseUrl)"
        case .invalidUTF8:
            return "Anthropic SSE event was not valid UTF-8"
        case .sseError(let data):
            return data
        case .invalidEvent(let eventName, let data, let raw, let underlying):
            return "Could not parse Anthropic SSE event \(eventName): \(underlying.localizedDescription); data=\(data); raw=\(raw.joined(separator: "\\n"))"
        case .messageStopMissing:
            return "Anthropic stream ended before message_stop"
        case .unsuccessfulStatus(let status):
            return "Anthropic stream returned status code \(status)"
        }
    }
}

func anthropicBetaFeatures(
    model: Model, context: Context, options: AnthropicOptions, nativeToolChanges: Bool = false,
    messageThreads: Bool = false
) -> [String]? {
    var configured: String?? = nil
    for headers in [model.headers, options.headers] {
        for (name, value) in headers ?? [:] where name.lowercased() == "anthropic-beta" {
            configured = .some(value)
        }
    }
    if let configured {
        guard let configured else { return nil }
        var seen = Set<String>()
        let values = configured.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        return values.isEmpty ? nil : values
    }
    var features: [String] = []
    if isAnthropicOAuthToken(options.apiKey ?? "") {
        features += ["claude-code-20250219", "oauth-2025-04-20"]
    }
    if context.tools?.isEmpty == false && !resolveAnthropicCompat(model: model).supportsEagerToolInputStreaming {
        features.append("fine-grained-tool-streaming-2025-05-14")
    }
    if model.reasoning && options.thinkingEnabled == true && (options.interleavedThinking ?? true)
        && model.compat?.forceAdaptiveThinking != true {
        features.append("interleaved-thinking-2025-05-14")
    }
    if model.compat?.allowedFallbackModels?.isEmpty == false {
        features.append("server-side-fallback-2026-07-01")
    }
    if model.compat?.supportsMidConvoEffort == true {
        features += ["mid-conversation-output-config-2026-07-01", "thinking-binding-controls-2026-08-01"]
    }
    if nativeToolChanges {
        features.append("inline-tools-2026-09-15")
    }
    if messageThreads {
        features.append("message-threads-2026-08-12")
    }
    return features.isEmpty ? nil : features
}

private func anthropicThinkingDisabled(model: Model, options: AnthropicOptions) -> Bool {
    guard model.reasoning, options.thinkingEnabled == false else { return false }
    if case .some(nil) = model.thinkingLevelMap?[.off] { return false }
    return true
}

func prepareAnthropicRawPayload(_ data: Data, model: Model, context: Context, options: AnthropicOptions,
    claudeCodeToolNames: Bool = false) throws -> Data {
    var payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    payload["stream"] = true
    let thinkingDisabled = anthropicThinkingDisabled(model: model, options: options)
    let managed = model.compat?.supportsMidConvoEffort == true && !thinkingDisabled
    let display = options.thinkingDisplay?.rawValue ?? "summarized"
    if thinkingDisabled {
        payload["thinking"] = ["type": "disabled"]
        payload.removeValue(forKey: "output_config")
    } else if managed {
        payload["thinking"] = ["type": "adaptive", "display": display,
            "block_binding": ["prefix_mismatch_behavior": "drop_block"]]
        payload["output_config"] = ["effort": "low"]
        payload.removeValue(forKey: "temperature")
        let transformed = transformMessages(context.messages, model: model, normalizeToolCallId: { id, _, _ in
            String(id.replacingOccurrences(of: "[^a-zA-Z0-9_-]", with: "_", options: .regularExpression).prefix(64))
        })
        let levels: [String?] = transformed.compactMap { message -> [String?]? in
            // A replayed reply always has a wire message, also when `content` is empty.
            guard case .assistant(let assistant) = message,
                  anthropicProviderContent(assistant, model: model) != nil || !convertAssistantContent(assistant, claudeCodeToolNames: claudeCodeToolNames,
                      allowEmptySignature: model.compat?.allowEmptySignature == true).isEmpty else { return nil }
            let level = assistant.providerThinkingLevel
            let valid = assistant.api == .anthropicMessages && assistant.provider == model.provider
                && ["low", "medium", "high", "xhigh", "max"].contains(level ?? "")
            return [valid ? level : nil]
        }.flatMap { $0 }
        var messages: [[String: Any]] = []
        var assistantIndex = 0
        for message in payload["messages"] as? [[String: Any]] ?? [] {
            if message["role"] as? String == "assistant" {
                if assistantIndex < levels.count, let level = levels[assistantIndex] {
                    messages.append(anthropicEffortMarker(level))
                }
                assistantIndex += 1
            }
            messages.append(message)
        }
        messages.append(anthropicEffortMarker(options.effort?.rawValue ?? "high"))
        payload["messages"] = messages
    } else if model.reasoning && options.thinkingEnabled == true {
        if model.compat?.forceAdaptiveThinking == true {
            payload["thinking"] = ["type": "adaptive", "display": display]
            if let effort = options.effort { payload["output_config"] = ["effort": effort.rawValue] }
        } else {
            let budget = options.thinkingBudgetTokens ?? 1024
            payload["thinking"] = ["type": "enabled", "display": display, "budget_tokens": budget == 0 ? 1024 : budget]
        }
    }
    if let fallbacks = model.compat?.allowedFallbackModels, !fallbacks.isEmpty {
        payload["fallbacks"] = fallbacks.map { ["model": $0.model] }
    }
    return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
}

private func anthropicEffortMarker(_ level: String) -> [String: Any] {
    ["role": "system", "content": [Any](), "output_config": ["effort": level]]
}

func anthropicUsageModel(_ model: Model, servingModel: String) -> Model {
    guard servingModel != model.id,
          let fallback = model.compat?.allowedFallbackModels?.first(where: {
              $0.provider == model.provider && $0.model == servingModel
          }) else { return model }
    return Model(id: servingModel, name: model.name, api: model.api, provider: model.provider,
        baseUrl: model.baseUrl, reasoning: model.reasoning, input: model.input, cost: fallback.cost,
        contextWindow: model.contextWindow, maxTokens: model.maxTokens,
        samplingParams: model.samplingParams, headers: model.headers, compat: model.compat,
        thinkingLevelMap: model.thinkingLevelMap,
        samplingParamsByThinkingLevel: model.samplingParamsByThinkingLevel,
        rank: model.rank, label: model.label)
}
