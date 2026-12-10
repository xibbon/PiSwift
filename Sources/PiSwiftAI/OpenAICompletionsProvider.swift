import Foundation
import OpenAI

private final class StreamingCompletionsToolCall {
    var streamIndex: Int?
    var arguments = ""
    var argumentStream = ToolCallArgumentsStream()
    var grammarInputProperty: String?
    var grammarInputBuffer = GrammarToolInputJsonBuffer()
    init(streamIndex: Int? = nil, grammarInputProperty: String? = nil) {
        self.streamIndex = streamIndex
        self.grammarInputProperty = grammarInputProperty
    }
}

public func streamOpenAICompletions(
    model: Model,
    context: TranscriptContext,
    options: OpenAICompletionsOptions
) -> AssistantMessageEventStream {
    let model = resolveCloudflareModel(model, env: providerEnvironment(options.env))
    let supportsSystem = model.compat?.supportsMidConvoSystemMessages == true
    let transcript = resolveTranscript(context, supportsMidConvoSystemMessages: supportsSystem)
    let toolPlan = resolveTranscriptTools(transcript.messages, support: supportsSystem && model.compat?.supportsMidConvoToolAdditions == true ? .additions : .none)
    let context = Context(systemPrompt: nil, messages: transcript.messages, tools: toolPlan.requestTools)
    var options = options
    options.samplingParams = resolveSamplingParams(
        model: model,
        thinkingLevel: options.reasoningEffort.map { ModelThinkingLevel($0) } ?? .off,
        request: options.samplingParams
    )
    options.headers = openCodeSessionHeaders(
        model: model,
        sessionId: options.sessionId,
        headers: mergeProviderHeaders(model.headers, options.headers)
    )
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

        var streamedReasoningDetails: [[String: AnyCodable]] = []
        var streamedReasoningField: String?
        var streamedReasoningOpaque: String?
        var thinkingBlockIndex: Int?
        func applyStreamedReplayData() {
            guard let index = thinkingBlockIndex,
                  case .thinking(var thinking) = output.content[index] else { return }
            if !streamedReasoningDetails.isEmpty {
                thinking.thinkingSignature = encodeThinkingSignature(.details(streamedReasoningDetails))
            } else if let streamedReasoningOpaque {
                thinking.thinkingSignature = encodeThinkingSignature(.opaque(field: streamedReasoningField, value: streamedReasoningOpaque))
            }
            output.content[index] = .thinking(thinking)
        }
        func ensureThinkingBlock(signature: String) -> Int {
            if let index = thinkingBlockIndex { return index }
            let index = output.content.count
            output.content.append(.thinking(ThinkingContent(thinking: "", thinkingSignature: signature)))
            thinkingBlockIndex = index
            stream.push(.thinkingStart(contentIndex: index, partial: output))
            return index
        }

        do {
            let model = model.provider == "azure"
                ? model.with(baseUrl: try resolveAzureBaseUrl(model: model, options: options))
                : model
            let compat = resolveCompat(model: model)
            let grammarToolInputProperties = try createGrammarToolInputProperties(
                tools: getDeclaredTools(context.messages),
                supportsOpenAIGrammarTools: compat.supportsOpenAIGrammarTools
            )
            try validateGrammarToolCallReplay(
                messages: context.messages,
                grammarToolInputProperties: grammarToolInputProperties
            )
            var requestOptions = options
            var openRouterCreditLimitRetried = false
            let openAIStream: AsyncThrowingStream<OpenAICompletionsStreamChunk, Error>
            while true {
                var replayFields: [Int: [String: AnyCodable]] = [:]
                let query = try buildCompletionsQuery(model: model, context: context, options: requestOptions, compat: compat, replayFields: &replayFields)
                do {
                    if compat.thinkingFormat == .zai {
                        openAIStream = try await streamZaiCompletions(model: model, context: context, options: requestOptions, query: query, compat: compat, replayFields: replayFields)
                    } else {
                        let middlewares = buildCompletionsMiddlewares(model: model, context: context, compat: compat, options: requestOptions)
                        openAIStream = try await streamManualOpenAICompletions(
                            model: model,
                            options: requestOptions,
                            query: query,
                            middlewares: [OpenAICompletionsReplayMiddleware(fields: replayFields)] + middlewares
                        )
                    }
                    break
                } catch {
                    guard requestOptions.signal?.isCancelled != true,
                          !openRouterCreditLimitRetried,
                          let fallback = parseOpenRouterCreditLimitError(
                              error,
                              model: model,
                              currentMaxTokens: requestOptions.maxTokens ?? model.maxTokens
                          ) else {
                        throw error
                    }
                    let previousMaxTokens = requestOptions.maxTokens ?? model.maxTokens
                    openRouterCreditLimitRetried = true
                    requestOptions.maxTokens = fallback.affordableMaxTokens
                    var diagnostics = output.diagnostics ?? []
                    diagnostics.append(openRouterCreditLimitDiagnostic(
                        requestedMaxTokens: previousMaxTokens,
                        fallback: fallback
                    ))
                    output.diagnostics = diagnostics
                }
            }
            stream.push(.start(partial: output))

            var textBlockIndex: Int?
            var toolCallBlocksByIndex: [Int: Int] = [:]
            var toolCallBlocksById: [String: Int] = [:]
            var streamingToolCalls: [Int: StreamingCompletionsToolCall] = [:]
            var hasFinishReason = false
            let isOpenRouter = isOpenRouterModel(provider: model.provider, baseUrl: model.baseUrl)
            var nativeFinishReason: String?

            func ensureToolCallBlock(streamIndex: Int?, id: String?, name: String, custom: Bool) -> Int {
                var contentIndex = streamIndex.flatMap { toolCallBlocksByIndex[$0] }
                if contentIndex == nil, let id, !id.isEmpty {
                    contentIndex = toolCallBlocksById[id]
                }
                if contentIndex == nil {
                    let index = output.content.count
                    let inputProperty = custom ? grammarToolInputProperties[name] ?? "input" : nil
                    var tool = ToolCall(
                        id: id ?? "",
                        name: name,
                        arguments: inputProperty.map { [$0: AnyCodable("")] } ?? [:]
                    )
                    tool.argumentsJSON = nil
                    output.content.append(.toolCall(tool))
                    streamingToolCalls[index] = StreamingCompletionsToolCall(
                        streamIndex: streamIndex,
                        grammarInputProperty: inputProperty
                    )
                    if let streamIndex { toolCallBlocksByIndex[streamIndex] = index }
                    if let id, !id.isEmpty { toolCallBlocksById[id] = index }
                    contentIndex = index
                    stream.push(.toolCallStart(contentIndex: index, partial: output))
                }
                let index = contentIndex!
                if let streamIndex, streamingToolCalls[index]?.streamIndex == nil {
                    streamingToolCalls[index]?.streamIndex = streamIndex
                    toolCallBlocksByIndex[streamIndex] = index
                }
                if let id, !id.isEmpty { toolCallBlocksById[id] = index }
                if case .toolCall(var tool) = output.content[index] {
                    if tool.id.isEmpty, let id, !id.isEmpty { tool.id = id }
                    if tool.name.isEmpty { tool.name = name }
                    if custom, streamingToolCalls[index]?.grammarInputProperty == nil {
                        let inputProperty = grammarToolInputProperties[tool.name] ?? "input"
                        streamingToolCalls[index]?.grammarInputProperty = inputProperty
                        streamingToolCalls[index]?.arguments = ""
                        tool.arguments = [inputProperty: AnyCodable("")]
                        tool.argumentsJSON = nil
                    }
                    output.content[index] = .toolCall(tool)
                }
                return index
            }

            for try await chunk in openAIStream {
                if options.signal?.isCancelled == true {
                    throw OpenAICompletionsStreamError.aborted
                }
                let result = chunk.result

                // Capture response ID from chunk
                if output.responseId == nil, !result.id.isEmpty {
                    output.responseId = result.id
                }

                if let rawUsage = chunk.rawUsage {
                    output.usage = parseCompletionsUsage(rawUsage)
                    calculateCost(model: model, usage: &output.usage)
                    if isOpenRouterModel(provider: model.provider, baseUrl: model.baseUrl) {
                        applyOpenRouterReportedCost(rawUsage.accounting, usage: &output.usage)
                    }
                } else if let usage = result.usage {
                    output.usage = parseCompletionsUsage(usage)
                    calculateCost(model: model, usage: &output.usage)
                }

                guard let choice = result.choices.first else { continue }
                if isOpenRouter, let nativeReason = chunk.rawNativeFinishReason {
                    nativeFinishReason = nativeReason
                }
                if let finishReason = chunk.rawFinishReason, !finishReason.isEmpty {
                    output.rawStopReason = finishReason
                    let result = mapStopReason(finishReason)
                    output.stopReason = result.stopReason
                    if let errorMessage = result.errorMessage {
                        output.errorMessage = errorMessage
                    }
                    if let nativeFinishReason {
                        applyOpenRouterNativeFinishReason(
                            &output, finishReason: finishReason, nativeReason: nativeFinishReason
                        )
                    }
                    hasFinishReason = true
                }

                let delta = choice.delta

                if let reasoning = chunk.reasoning, !reasoning.text.isEmpty {
                    let signature = model.provider == "opencode-go" && reasoning.field == "reasoning"
                        ? "reasoning_content" : reasoning.field
                    streamedReasoningField = signature
                    let index = ensureThinkingBlock(signature: signature)
                    if case .thinking(var thinking) = output.content[index] {
                        thinking.thinking += reasoning.text
                        output.content[index] = .thinking(thinking)
                        stream.push(.thinkingDelta(contentIndex: index, delta: reasoning.text, partial: output))
                    }
                }
                if let opaque = chunk.reasoningOpaque, !opaque.isEmpty {
                    _ = ensureThinkingBlock(signature: "")
                    streamedReasoningOpaque = opaque
                }
                for detail in chunk.reasoningDetails {
                    _ = ensureThinkingBlock(signature: "")
                    appendOpenAIReasoningDetail(detail, to: &streamedReasoningDetails)
                }

                if let content = delta.content, !content.isEmpty {
                    if textBlockIndex == nil {
                        let index = output.content.count
                        output.content.append(.text(TextContent(text: "")))
                        textBlockIndex = index
                        stream.push(.textStart(contentIndex: index, partial: output))
                    }
                    if let index = textBlockIndex, case .text(var textContent) = output.content[index] {
                        textContent.text += content
                        output.content[index] = .text(textContent)
                        stream.push(.textDelta(contentIndex: index, delta: content, partial: output))
                    }
                }

                for toolCall in delta.toolCalls ?? [] where toolCall.type != "custom" {
                    let index = ensureToolCallBlock(
                        streamIndex: toolCall.index,
                        id: toolCall.id,
                        name: toolCall.function?.name ?? "",
                        custom: false
                    )
                    if case .toolCall(var tool) = output.content[index],
                       var state = streamingToolCalls[index] {
                        let argsDelta = toolCall.function?.arguments ?? ""
                        if !argsDelta.isEmpty {
                            tool.arguments = state.argumentStream.append(argsDelta)
                            tool.argumentsJSON = nil
                        }
                        streamingToolCalls[index] = state
                        output.content[index] = .toolCall(tool)
                        stream.push(.toolCallDelta(contentIndex: index, delta: argsDelta, partial: output))
                    }
                }

                for customCall in chunk.customToolCalls {
                    let index = ensureToolCallBlock(
                        streamIndex: customCall.index,
                        id: customCall.id,
                        name: customCall.name,
                        custom: true
                    )
                    guard var state = streamingToolCalls[index],
                          let inputProperty = state.grammarInputProperty,
                          case .toolCall(var tool) = output.content[index] else { continue }
                    state.arguments += customCall.input
                    let jsonDelta = customCall.input.isEmpty ? nil : try appendGrammarToolInputJsonDelta(
                        buffer: &state.grammarInputBuffer,
                        inputProperty: inputProperty,
                        inputDelta: customCall.input
                    )
                    tool.arguments = [inputProperty: AnyCodable(state.arguments)]
                    tool.argumentsJSON = nil
                    streamingToolCalls[index] = state
                    output.content[index] = .toolCall(tool)
                    stream.push(.toolCallDelta(contentIndex: index, delta: jsonDelta ?? "", partial: output))
                }
            }

            applyStreamedReplayData()
            for index in output.content.indices {
                switch output.content[index] {
                case .text(let text):
                    stream.push(.textEnd(contentIndex: index, content: text.text, partial: output))
                case .thinking(let thinking):
                    stream.push(.thinkingEnd(contentIndex: index, content: thinking.thinking, partial: output))
                case .toolCall(var tool):
                    if var state = streamingToolCalls.removeValue(forKey: index) {
                        if let inputProperty = state.grammarInputProperty {
                            if let delta = try closeGrammarToolInputJson(
                                buffer: &state.grammarInputBuffer,
                                inputProperty: inputProperty,
                                finalInput: state.arguments
                            ) {
                                stream.push(.toolCallDelta(contentIndex: index, delta: delta, partial: output))
                            }
                            tool.arguments = [inputProperty: AnyCodable(state.arguments)]
                            tool.argumentsJSON = toolArgumentsToOrderedJSON(tool.arguments)
                        } else {
                            tool.finalizeArguments(from: state.argumentStream.text)
                        }
                        output.content[index] = .toolCall(tool)
                    }
                    stream.push(.toolCallEnd(contentIndex: index, toolCall: tool, partial: output))
                default:
                    break
                }
            }

            if options.signal?.isCancelled == true {
                throw OpenAICompletionsStreamError.aborted
            }

            if output.stopReason == .aborted {
                throw OpenAICompletionsStreamError.aborted
            }
            if !hasFinishReason && !compat.supportsFinishReason {
                output.stopReason = output.content.contains { block in
                    if case .toolCall = block { return true }
                    return false
                } ? .toolUse : .stop
            }
            if let nativeFinishReason {
                flagOpenRouterEmptyStop(&output, nativeReason: nativeFinishReason)
            }
            if output.stopReason == .error {
                throw OpenAICompletionsStreamError.apiError(output.errorMessage ?? "Provider returned an error stop reason")
            }
            if (compat.supportsFinishReason && !hasFinishReason) || output.stopReason == .pending {
                throw OpenAICompletionsStreamError.apiError("Stream ended without finish_reason")
            }

            stream.push(.done(reason: output.stopReason, message: output))
            stream.end()
        } catch {
            applyStreamedReplayData()
            output.stopReason = options.signal?.isCancelled == true ? .aborted : .error
            output.errorMessage = describeOpenAIError(error)
            stream.push(.error(reason: output.stopReason, error: output))
            stream.end()
        }
    }

    return stream
}

struct StopReasonResult: Sendable, Equatable {
    var stopReason: StopReason
    var errorMessage: String?
}

func mapStopReason(_ reason: String) -> StopReasonResult {
    switch reason {
    case "stop", "end":
        return StopReasonResult(stopReason: .stop)
    case "length":
        return StopReasonResult(stopReason: .length)
    case "tool_calls", "function_call":
        return StopReasonResult(stopReason: .toolUse)
    case "content_filter":
        return StopReasonResult(stopReason: .error, errorMessage: "Provider finish_reason: content_filter")
    case "network_error":
        return StopReasonResult(stopReason: .error, errorMessage: "Provider finish_reason: network_error")
    case "error":
        return StopReasonResult(stopReason: .error, errorMessage: "Provider finish_reason: error")
    default:
        return StopReasonResult(stopReason: .error, errorMessage: "Provider finish_reason: \(reason)")
    }
}

private struct ResolvedOpenAICompat: Sendable {
    let supportsStore: Bool
    let supportsDeveloperRole: Bool
    let supportsReasoningEffort: Bool
    let supportsUsageInStreaming: Bool
    let supportsFinishReason: Bool
    let maxTokensField: OpenAICompatMaxTokensField
    let requiresToolResultName: Bool
    let requiresAssistantAfterToolResult: Bool
    let requiresNonNullAssistantContent: Bool
    let requiresToolsWithToolHistory: Bool
    let requiresThinkingAsText: Bool
    let requiresMistralToolIds: Bool
    let thinkingFormat: OpenAICompatThinkingFormat
    let chatTemplateKwargs: [String: ChatTemplateKwargValue]
    let chatTemplateArgs: [String: ChatTemplateKwargValue]
    let supportsThinkingTokenBudget: Bool
    let thinkingTokenBudgetField: ThinkingTokenBudgetField?
    let vllmPriority: Int?
    let supportsStrictMode: Bool
    let supportsOpenAIGrammarTools: Bool
    let reasoningEffortMap: [ThinkingLevel: String]?
    let cacheControlFormat: OpenAICompatCacheControlFormat?
    let sendSessionAffinityHeaders: Bool
    let sessionAffinityFormat: SessionAffinityFormat
    let supportsLongCacheRetention: Bool
    let promptCacheKeyMode: PromptCacheKeyMode
    let supportsCacheControlOnTools: Bool
    let supportsMidConvoSystemMessages: Bool
    let supportsMidConvoToolAdditions: Bool
    /// v0.70.1: when true, replayed assistant messages must include a `reasoning_content` field
    /// (DeepSeek V4 requirement). Empty string is injected when no thinking content exists.
    let requiresReasoningContentOnAssistantMessages: Bool
}

private func detectCompat(model: Model) -> ResolvedOpenAICompat {
    let baseUrl = model.baseUrl.lowercased()
    let provider = model.provider.lowercased()
    let isCerebras = provider == "cerebras" || baseUrl.contains("cerebras.ai")
    let isGrok = provider == "xai" || baseUrl.contains("api.x.ai")
    let isGroq = provider == "groq" || baseUrl.contains("groq.com")
    let isChutes = baseUrl.contains("chutes.ai")
    let isZai = provider == "zai"
        || provider == "zai-coding-cn"
        || baseUrl.contains("api.z.ai")
        || baseUrl.contains("open.bigmodel.cn")
    let isDeepSeek = provider == "deepseek" || baseUrl.contains("deepseek.com")
    let isOpencode = provider == "opencode" || baseUrl.contains("opencode.ai")
    let isOpenRouter = provider == "openrouter" || baseUrl.contains("openrouter.ai")
    let isTogether = provider == "together" || baseUrl.contains("api.together.ai") || baseUrl.contains("api.together.xyz")
    let isCloudflareWorkersAI = provider == "cloudflare-workers-ai" || baseUrl.contains("api.cloudflare.com")
    let isCloudflareAiGateway = provider == "cloudflare-ai-gateway" || baseUrl.contains("gateway.ai.cloudflare.com")
    let isNvidia = provider == "nvidia" || baseUrl.contains("integrate.api.nvidia.com")
    let isAntLing = provider == "ant-ling" || baseUrl.contains("api.ant-ling.com")

    let isNonStandard = isCerebras || isGrok || isChutes || isDeepSeek || isZai || isOpencode || isOpenRouter || isAntLing
    let useMaxTokens = isChutes || isZai || isDeepSeek || isAntLing

    let thinkingFormat: OpenAICompatThinkingFormat
    if isZai {
        thinkingFormat = .zai
    } else if isDeepSeek || isAntLing {
        thinkingFormat = .deepseek
    } else if isOpenRouter {
        thinkingFormat = .openrouter
    } else {
        thinkingFormat = .openai
    }

    let reasoningEffortMap: [ThinkingLevel: String]?
    if isDeepSeek {
        reasoningEffortMap = [
            .minimal: "high",
            .low: "high",
            .medium: "high",
            .high: "high",
            .xhigh: "max",
            .max: "max",
        ]
    } else if isGroq {
        reasoningEffortMap = [
            .minimal: "default",
            .low: "default",
            .medium: "default",
            .high: "default",
            .xhigh: "default",
            .max: "default",
        ]
    } else {
        reasoningEffortMap = nil
    }

    return ResolvedOpenAICompat(
        supportsStore: !isNonStandard,
        supportsDeveloperRole: provider == "openai" || baseUrl.contains("api.openai.com"),
        supportsReasoningEffort: !isGrok && !isZai && !isAntLing,
        supportsUsageInStreaming: true,
        supportsFinishReason: true,
        maxTokensField: useMaxTokens ? .maxTokens : .maxCompletionTokens,
        requiresToolResultName: false,
        requiresAssistantAfterToolResult: false,
        requiresNonNullAssistantContent: false,
        requiresToolsWithToolHistory: false,
        requiresThinkingAsText: false,
        requiresMistralToolIds: false,
        thinkingFormat: thinkingFormat,
        chatTemplateKwargs: [:],
        chatTemplateArgs: [:],
        supportsThinkingTokenBudget: false,
        thinkingTokenBudgetField: nil,
        vllmPriority: nil,
        supportsStrictMode: false,
        supportsOpenAIGrammarTools: false,
        reasoningEffortMap: reasoningEffortMap,
        cacheControlFormat: isOpenRouter && model.id.range(
            of: #"^~?anthropic/"#,
            options: .regularExpression
        ) != nil ? .anthropic : nil,
        sendSessionAffinityHeaders: isOpenRouter,
        sessionAffinityFormat: isOpenRouter ? .openrouter : .openai,
        supportsLongCacheRetention: !(isTogether || isCloudflareWorkersAI || isCloudflareAiGateway || isNvidia || isAntLing),
        promptCacheKeyMode: .auto,
        supportsCacheControlOnTools: true,
        supportsMidConvoSystemMessages: false,
        supportsMidConvoToolAdditions: false,
        requiresReasoningContentOnAssistantMessages: isDeepSeek
    )
}

func detectedOpenAICompletionsMaxTokensField(model: Model) -> OpenAICompatMaxTokensField {
    detectCompat(model: model).maxTokensField
}

private func resolveCompat(model: Model) -> ResolvedOpenAICompat {
    let detected = detectCompat(model: model)
    guard let compat = model.compat else { return detected }

    return ResolvedOpenAICompat(
        supportsStore: compat.supportsStore ?? detected.supportsStore,
        supportsDeveloperRole: compat.supportsDeveloperRole ?? detected.supportsDeveloperRole,
        supportsReasoningEffort: compat.supportsReasoningEffort ?? detected.supportsReasoningEffort,
        supportsUsageInStreaming: compat.supportsUsageInStreaming ?? detected.supportsUsageInStreaming,
        supportsFinishReason: compat.supportsFinishReason ?? detected.supportsFinishReason,
        maxTokensField: compat.maxTokensField ?? detected.maxTokensField,
        requiresToolResultName: compat.requiresToolResultName ?? detected.requiresToolResultName,
        requiresAssistantAfterToolResult: compat.requiresAssistantAfterToolResult ?? detected.requiresAssistantAfterToolResult,
        requiresNonNullAssistantContent: compat.requiresNonNullAssistantContent ?? detected.requiresNonNullAssistantContent,
        requiresToolsWithToolHistory: compat.requiresToolsWithToolHistory ?? detected.requiresToolsWithToolHistory,
        requiresThinkingAsText: compat.requiresThinkingAsText ?? detected.requiresThinkingAsText,
        requiresMistralToolIds: compat.requiresMistralToolIds ?? detected.requiresMistralToolIds,
        thinkingFormat: compat.thinkingFormat == .antLing ? .deepseek : (compat.thinkingFormat ?? detected.thinkingFormat),
        chatTemplateKwargs: compat.chatTemplateKwargs ?? detected.chatTemplateKwargs,
        chatTemplateArgs: compat.chatTemplateArgs ?? detected.chatTemplateArgs,
        supportsThinkingTokenBudget: compat.supportsThinkingTokenBudget ?? detected.supportsThinkingTokenBudget,
        thinkingTokenBudgetField: compat.thinkingTokenBudgetField ?? detected.thinkingTokenBudgetField,
        vllmPriority: compat.vllmPriority,
        supportsStrictMode: compat.supportsStrictMode ?? detected.supportsStrictMode,
        supportsOpenAIGrammarTools: compat.supportsOpenAIGrammarTools ?? detected.supportsOpenAIGrammarTools,
        reasoningEffortMap: compat.reasoningEffortMap ?? detected.reasoningEffortMap,
        cacheControlFormat: compat.cacheControlFormat ?? detected.cacheControlFormat,
        sendSessionAffinityHeaders: compat.sendSessionAffinityHeaders ?? detected.sendSessionAffinityHeaders,
        sessionAffinityFormat: compat.sessionAffinityFormat ?? detected.sessionAffinityFormat,
        supportsLongCacheRetention: compat.supportsLongCacheRetention ?? detected.supportsLongCacheRetention,
        promptCacheKeyMode: compat.promptCacheKeyMode ?? detected.promptCacheKeyMode,
        supportsCacheControlOnTools: compat.supportsCacheControlOnTools ?? detected.supportsCacheControlOnTools,
        supportsMidConvoSystemMessages: compat.supportsMidConvoSystemMessages ?? detected.supportsMidConvoSystemMessages,
        supportsMidConvoToolAdditions: compat.supportsMidConvoToolAdditions ?? detected.supportsMidConvoToolAdditions,
        requiresReasoningContentOnAssistantMessages: compat.requiresReasoningContentOnAssistantMessages ?? detected.requiresReasoningContentOnAssistantMessages
    )
}

func resolveToolCallIdentity(
    toolCall: ChatStreamResult.Choice.ChoiceDelta.ChoiceDeltaToolCall,
    currentToolCallId: String?,
    currentToolCallIndex: Int?,
    toolCallIdByIndex: inout [Int: String],
    requiresMistral: Bool = false
) -> (id: String, index: Int) {
    let index = toolCall.index ?? currentToolCallIndex ?? 0
    if let existing = toolCallIdByIndex[index] {
        return (existing, index)
    }
    if let id = toolCall.id, !id.isEmpty {
        toolCallIdByIndex[index] = id
        return (id, index)
    }
    if let current = currentToolCallId, currentToolCallIndex == index {
        return (current, index)
    }
    let fallback = "toolcall_\(index)"
    toolCallIdByIndex[index] = fallback
    return (fallback, index)
}

private func hasToolHistory(_ messages: [Message]) -> Bool {
    for msg in messages {
        switch msg {
        case .toolResult:
            return true
        case .assistant(let assistant):
            if assistant.content.contains(where: { if case .toolCall = $0 { return true } else { return false } }) {
                return true
            }
        case .system, .user:
            continue
        }
    }
    return false
}

private func buildCompletionsQuery(
    model: Model,
    context: Context,
    options: OpenAICompletionsOptions,
    compat: ResolvedOpenAICompat,
    replayFields: inout [Int: [String: AnyCodable]]
) throws -> ChatQuery {
    let messages = convertCompletionsMessages(model: model, context: context, compat: compat, replayFields: &replayFields)
    let activeTools = context.tools

    let toolChoice = options.toolChoice.map { choice -> ChatQuery.ChatCompletionFunctionCallOptionParam in
        switch choice {
        case .auto:
            return .auto
        case .none:
            return .none
        case .required:
            return .required
        case .function(let name):
            return .function(name)
        }
    }

    let tools: [ChatQuery.ChatCompletionToolParam]? = try {
        // v0.70.3: omit `tools` field entirely when no tools are active. DashScope/Aliyun Qwen
        // reject `"tools": []` with HTTP 400 `"[] is too short - 'tools'"`. The legacy LiteLLM/
        // Anthropic-proxy workaround (sending `[]` to keep tool history coherent) is preserved
        // only when the conversation actually contains tool history.
        if let activeTools {
            let converted = try convertCompletionsTools(activeTools, compat: compat)
            if converted.isEmpty {
                return compat.requiresToolsWithToolHistory && hasToolHistory(context.messages) ? [] : nil
            }
            return converted
        } else if compat.requiresToolsWithToolHistory && hasToolHistory(context.messages) {
            return []
        }
        return nil
    }()

    let reasoningEffort: ChatQuery.ReasoningEffort? = {
        guard let effort = options.reasoningEffort,
              model.reasoning,
              compat.supportsReasoningEffort,
              compat.thinkingFormat == .openai else { return nil }
        // Use provider-specific reasoning effort map if available
        if let mapped = mappedThinkingLevel(model: model, level: effort) ?? compat.reasoningEffortMap?[effort] {
            return .customValue(mapped)
        }
        return mapChatReasoningEffort(effort)
    }()

    let maxCompletionTokens = options.maxTokens
    let streamOptions: ChatQuery.StreamOptions? = compat.supportsUsageInStreaming ? .init(includeUsage: true) : nil

    let query = ChatQuery(
        messages: messages,
        model: model.id,
        reasoningEffort: reasoningEffort,
        maxCompletionTokens: maxCompletionTokens,
        store: compat.supportsStore ? false : nil,
        temperature: options.temperature,
        toolChoice: toolChoice,
        tools: tools,
        stream: true,
        streamOptions: streamOptions
    )

    return query
}

private func mapChatReasoningEffort(_ effort: ThinkingLevel) -> ChatQuery.ReasoningEffort {
    switch effort {
    case .minimal:
        return .minimal
    case .low:
        return .low
    case .medium:
        return .medium
    case .high, .xhigh:
        return .high
    case .max:
        return .customValue("max")
    }
}

private func convertCompletionsMessages(
    model: Model,
    context: Context,
    compat: ResolvedOpenAICompat,
    replayFields: inout [Int: [String: AnyCodable]]
) -> [ChatQuery.ChatCompletionMessageParam] {
    var params: [ChatQuery.ChatCompletionMessageParam] = []

    let normalizeToolCallId: @Sendable (String, Model, AssistantMessage) -> String = { id, model, _ in
        normalizeCompletionsToolCallId(id, model: model)
    }

    let transformed = transformMessages(context.messages, model: model, normalizeToolCallId: normalizeToolCallId)

    var lastRole: String? = nil
    let toolPlan = resolveTranscriptTools(context.messages, support: compat.supportsMidConvoSystemMessages && compat.supportsMidConvoToolAdditions ? .additions : .none)
    var systemIndex = 0
    for (index, msg) in transformed.enumerated() {
        if compat.requiresAssistantAfterToolResult && lastRole == "toolResult" && msg.role == "user" {
            params.append(.assistant(.init(content: .textContent("I have processed the tool results."))))
        }
        switch msg {
        case .system(let system):
            let anchors = systemIndex >= toolPlan.foldedSystemMessages
            let toolIndex = systemIndex
            systemIndex += 1
            if anchors && system.toolsAdded?.isEmpty == false {
                params.append(.system(.init(content: .textContent("\u{0}__PI_TRANSCRIPT_TOOLS__:\(toolIndex)"))))
            }
            let text = index == 0 ? getSystemMessageText(system) : renderSystemMessageUpdate(system)
            if !text.isEmpty {
                let content = ChatQuery.ChatCompletionMessageParam.TextContent.textContent(sanitizeSurrogates(text))
                if model.reasoning && compat.supportsDeveloperRole { params.append(.developer(.init(content: content))) }
                else { params.append(.system(.init(content: content))) }
            }
        case .user(let user):
            switch user.content {
            case .text(let text):
                params.append(.user(.init(content: .string(sanitizeSurrogates(text)))))
            case .blocks(let blocks):
                let parts = blocks.compactMap { block -> ChatQuery.ChatCompletionMessageParam.UserMessageParam.Content.ContentPart? in
                    switch block {
                    case .text(let textContent):
                        guard !textContent.text.isEmpty else { return nil }
                        return .text(.init(text: sanitizeSurrogates(textContent.text)))
                    case .image(let imageContent):
                        return .image(.init(imageUrl: .init(url: "data:\(imageContent.mimeType);base64,\(imageContent.data)", detail: .auto)))
                    default:
                        return nil
                    }
                }
                let filtered = model.input.contains(.image) ? parts : parts.filter { part in
                    if case .image = part { return false }
                    return true
                }
                if !filtered.isEmpty {
                    params.append(.user(.init(content: .contentParts(filtered))))
                }
            }
        case .assistant(let assistant):
            var assistantMessage = ChatQuery.ChatCompletionMessageParam.AssistantMessageParam()
            let textBlocks = assistant.content.compactMap { block -> String? in
                if case .text(let textContent) = block {
                    let trimmed = trimJavaScriptWhitespace(textContent.text)
                    return trimmed.isEmpty ? nil : sanitizeSurrogates(textContent.text)
                }
                return nil
            }

            let contentText = textBlocks.joined()
            var assistantContent: ChatQuery.ChatCompletionMessageParam.TextOrRefusalContent? = nil

            let thinkingBlocks = assistant.content.compactMap { block -> ThinkingContent? in
                if case .thinking(let thinking) = block {
                    let trimmed = trimJavaScriptWhitespace(thinking.thinking)
                    return trimmed.isEmpty ? nil : thinking
                }
                return nil
            }

            if !thinkingBlocks.isEmpty && compat.requiresThinkingAsText {
                var contentParts: [ChatQuery.ChatCompletionMessageParam.TextOrRefusalContent.ContentPart] = [
                    .text(.init(text: sanitizeSurrogates(thinkingBlocks.map { $0.thinking }.joined(separator: "\n\n"))))
                ]
                contentParts.append(contentsOf: textBlocks.map { .text(.init(text: $0)) })
                assistantContent = .contentParts(contentParts)
            } else if !contentText.isEmpty {
                assistantContent = .textContent(contentText)
            }

            if let assistantContent {
                assistantMessage = ChatQuery.ChatCompletionMessageParam.AssistantMessageParam(content: assistantContent)
            }

            let toolCalls = assistant.content.compactMap { block -> ToolCall? in
                if case .toolCall(let toolCall) = block { return toolCall }
                return nil
            }

            if !toolCalls.isEmpty {
                assistantMessage = ChatQuery.ChatCompletionMessageParam.AssistantMessageParam(
                    content: assistantContent ?? ((compat.requiresAssistantAfterToolResult || compat.requiresNonNullAssistantContent)
                        ? .textContent("") : nil),
                    toolCalls: toolCalls.map {
                        .init(
                            id: $0.id,
                            function: .init(arguments: jsonString(from: $0.arguments), name: $0.name)
                        )
                    }
                )
            }

            if assistantMessage.content != nil || assistantMessage.toolCalls != nil {
                replayFields[params.count] = completionsReplayFields(assistant, model: model, requiresThinkingAsText: compat.requiresThinkingAsText)
                params.append(.assistant(assistantMessage))
            }
        case .toolResult(let toolResult):
            let text = toolResult.content.compactMap { block -> String? in
                if case .text(let textBlock) = block { return textBlock.text }
                return nil
            }.joined(separator: "\n")

            let hasImages = toolResult.content.contains { block in
                if case .image = block { return true }
                return false
            }

            // An empty text-only result is not an image attachment. Telling the model
            // otherwise causes it to invent an image that was never supplied.
            let emptyToolResult = hasImages ? "(see attached image)" : "(no tool output)"
            let toolText = sanitizeSurrogates(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? emptyToolResult : text)
            let toolMessage = ChatQuery.ChatCompletionMessageParam.ToolMessageParam(
                content: .textContent(toolText),
                toolCallId: toolResult.toolCallId
            )
            params.append(.tool(toolMessage))

            if hasImages && model.input.contains(.image) {
                var parts: [ChatQuery.ChatCompletionMessageParam.UserMessageParam.Content.ContentPart] = [
                    .text(.init(text: "Attached image(s) from tool result:"))
                ]
                for block in toolResult.content {
                    if case .image(let image) = block {
                        parts.append(.image(.init(imageUrl: .init(url: "data:\(image.mimeType);base64,\(image.data)", detail: .auto))))
                    }
                }
                params.append(.user(.init(content: .contentParts(parts))))
            }
        }

        lastRole = msg.role
    }

    return params
}

func normalizeCompletionsToolCallId(_ id: String, model: Model) -> String {
    if let separator = id.firstIndex(of: "|") {
        let callId = id[..<separator].map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" ? $0 : "_" }
        let itemStart = id.index(after: separator)
        let itemId = id[itemStart...].map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" ? $0 : "_" }
        let combined = String(callId) + (itemId.isEmpty ? "" : "_" + String(itemId))
        if combined.count <= 40 { return combined }
        let hash = String(shortHash(id).prefix(8))
        let prefixLength = max(1, 40 - hash.count - 1)
        return "\(String(callId.prefix(prefixLength)))_\(hash)"
    }
    if model.provider == "openai" { return id.count > 40 ? String(id.prefix(40)) : id }
    if model.provider == "github-copilot", model.id.lowercased().contains("claude") {
        return String(id.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }.prefix(64))
    }
    return id
}

private func convertCompletionsTools(_ tools: [AITool], compat: ResolvedOpenAICompat) throws -> [ChatQuery.ChatCompletionToolParam] {
    try tools.compactMap { tool in
        let constrainedStrict = try resolveJsonSchemaStrictSampling(
            tool: tool,
            supportsStrictMode: compat.supportsStrictMode
        )
        let schema = openAIJSONSchema(from: try getJsonSchemaToolParameters(tool, strict: constrainedStrict == true))
        let definition = ChatQuery.ChatCompletionToolParam.FunctionDefinition(
            name: tool.name,
            description: tool.description,
            parameters: schema,
            strict: compat.supportsStrictMode ? (constrainedStrict ?? false) : nil
        )
        return .init(function: definition)
    }
}

private func streamZaiCompletions(
    model: Model,
    context: Context,
    options: OpenAICompletionsOptions,
    query: ChatQuery,
    compat: ResolvedOpenAICompat,
    replayFields: [Int: [String: AnyCodable]]
) async throws -> AsyncThrowingStream<OpenAICompletionsStreamChunk, Error> {
    guard let apiKey = options.apiKey, !apiKey.isEmpty else {
        throw StreamError.missingApiKey(model.provider)
    }

    var request = URLRequest(url: try completionsRequestUrl(model: model))
    request.timeoutInterval = Double(options.timeoutMs ?? 60_000) / 1000.0
    request.httpMethod = "POST"
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    request.setValue("text/event-stream", forHTTPHeaderField: "accept")
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    applyProviderHeaders(
        identityHeaders(provider: model.provider, baseUrl: model.baseUrl, identity: options.identity),
        to: &request
    )

    request = applyOpenAICompletionsSessionAffinityHeaders(
        request: request,
        sessionId: resolveCacheRetention(options.cacheRetention, env: options.env) == .none ? nil : options.sessionId,
        sendSessionAffinityHeaders: compat.sendSessionAffinityHeaders,
        sessionAffinityFormat: compat.sessionAffinityFormat
    )
    applyProviderHeaders(
        mergeProviderHeaders(model.headers, options.headers),
        to: &request
    )

    request.httpBody = try buildZaiRequestBody(query: query, model: model, options: options)
    request = OpenAICompletionsReplayMiddleware(fields: replayFields).intercept(request: request)
    var body = requestBodyData(request)
    body = applyOpenAICompletionsMaxTokensField(data: body, field: compat.maxTokensField)
    body = applyOpenAICompletionsToolOnlyContent(data: body, nonNull: compat.requiresNonNullAssistantContent)
    if let updated = applyOpenAICompletionsPromptCache(
        data: body,
        baseUrl: model.baseUrl,
        sessionId: options.sessionId,
        cacheRetention: resolveCacheRetention(options.cacheRetention, env: options.env),
        supportsLongCacheRetention: compat.supportsLongCacheRetention,
        promptCacheKeyMode: compat.promptCacheKeyMode
    ) {
        body = updated
    }
    if let cacheControl = openAICompatCacheControl(compat: compat, cacheRetention: resolveCacheRetention(options.cacheRetention, env: options.env)),
       let updated = applyOpenAICompatCacheControl(
        data: body,
        cacheControl: cacheControl,
        supportsCacheControlOnTools: compat.supportsCacheControlOnTools
       ) {
        body = updated
    }
    if var payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
        applyCompletionsBudgetAndPriority(payload: &payload, model: model, options: options, compat: compat)
        body = try JSONSerialization.data(withJSONObject: payload)
    }
    // Keep this last so custom keys override all named request fields.
    body = applyOpenAISamplingParams(data: body, samplingParams: options.samplingParams)
    request.httpBody = body
    request = applyingAzureDeploymentName(request, model: model, options: options)
    request.httpBody = try await transformPayload(options.onPayload, data: requestBodyData(request))
    return try await streamChatCompletions(request: request, model: model, options: options)
}

private func buildZaiRequestBody(query: ChatQuery, model: Model, options: OpenAICompletionsOptions) throws -> Data {
    let encoded = try JSONEncoder().encode(query)
    guard var object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
        throw OpenAICompletionsStreamError.invalidResponse
    }

    if model.reasoning {
        let enabled = options.reasoningEffort != nil
        // Keep replayed reasoning_content so Z.AI can include it in its cache.
        object["thinking"] = enabled
            ? ["type": "enabled", "clear_thinking": false]
            : ["type": "disabled"]
    }

    return try JSONSerialization.data(withJSONObject: object, options: [])
}

private struct OpenAICompletionsStreamChunk {
    let result: ChatStreamResult
    let rawUsage: OpenAICompletionsRawUsage?
    let rawFinishReason: String?
    let rawNativeFinishReason: String?
    let customToolCalls: [OpenAICompletionsCustomToolCall]
    var reasoning: (field: String, text: String)? = nil
    var reasoningOpaque: String? = nil
    var reasoningDetails: [[String: AnyCodable]] = []
}

private struct OpenAICompletionsCustomToolCall {
    let index: Int?
    let id: String?
    let name: String
    let input: String
}

private struct OpenAICompletionsRawUsage: Decodable {
    let promptTokens: Int?
    let completionTokens: Int?
    let totalTokens: Int?
    let promptCacheHitTokens: Int?
    let cachedTokens: Int?
    let promptTokensDetails: PromptTokensDetails?
    let completionTokensDetails: CompletionTokensDetails?
    let reasoningTokens: Int?
    let cost: Double?
    let isBYOK: Bool?
    let costDetails: OpenRouterUsageAccounting.CostDetails?

    var accounting: OpenRouterUsageAccounting {
        OpenRouterUsageAccounting(cost: cost, isBYOK: isBYOK, costDetails: costDetails)
    }

    struct PromptTokensDetails: Decodable {
        let cachedTokens: Int?
        let cacheWriteTokens: Int?

        enum CodingKeys: String, CodingKey {
            case cachedTokens = "cached_tokens"
            case cacheWriteTokens = "cache_write_tokens"
        }
    }

    struct CompletionTokensDetails: Decodable {
        let reasoningTokens: Int?

        enum CodingKeys: String, CodingKey {
            case reasoningTokens = "reasoning_tokens"
        }
    }

    enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case totalTokens = "total_tokens"
        case promptCacheHitTokens = "prompt_cache_hit_tokens"
        case cachedTokens = "cached_tokens"
        case promptTokensDetails = "prompt_tokens_details"
        case completionTokensDetails = "completion_tokens_details"
        case reasoningTokens = "reasoning_tokens"
        case cost
        case isBYOK = "is_byok"
        case costDetails = "cost_details"
    }
}

private func parseCompletionsUsage(_ rawUsage: OpenAICompletionsRawUsage) -> Usage {
    let promptTokens = rawUsage.promptTokens ?? 0
    let cacheReadTokens = rawUsage.promptTokensDetails?.cachedTokens ?? rawUsage.promptCacheHitTokens ?? rawUsage.cachedTokens ?? 0
    let cacheWriteTokens = rawUsage.promptTokensDetails?.cacheWriteTokens ?? 0
    let input = max(0, promptTokens - cacheReadTokens - cacheWriteTokens)
    let outputTokens = rawUsage.completionTokens ?? 0
    return Usage(
        input: input,
        output: outputTokens,
        cacheRead: cacheReadTokens,
        cacheWrite: cacheWriteTokens,
        reasoning: (rawUsage.completionTokensDetails?.reasoningTokens).flatMap { $0 == 0 ? nil : $0 }
            ?? rawUsage.reasoningTokens ?? 0,
        totalTokens: input + outputTokens + cacheReadTokens + cacheWriteTokens
    )
}

private func parseCompletionsUsage(_ usage: ChatResult.CompletionUsage) -> Usage {
    let rawUsage = OpenAICompletionsRawUsage(
        promptTokens: usage.promptTokens,
        completionTokens: usage.completionTokens,
        totalTokens: usage.totalTokens,
        promptCacheHitTokens: nil,
        cachedTokens: nil,
        promptTokensDetails: usage.promptTokensDetails.map {
            OpenAICompletionsRawUsage.PromptTokensDetails(
                cachedTokens: $0.cachedTokens,
                cacheWriteTokens: nil
            )
        },
        completionTokensDetails: nil,
        reasoningTokens: nil,
        cost: nil,
        isBYOK: nil,
        costDetails: nil
    )
    return parseCompletionsUsage(rawUsage)
}

private func buildCompletionsMiddlewares(
    model: Model,
    context: Context,
    compat: ResolvedOpenAICompat,
    options: OpenAICompletionsOptions
) -> [OpenAIMiddleware] {
    let thinkingBudget = resolvedCompletionsThinkingBudget(model: model, options: options)
    var middlewares: [OpenAIMiddleware] = [
        OpenAICompletionsMaxTokensMiddleware(field: compat.maxTokensField),
        OpenAICompletionsToolOnlyContentMiddleware(nonNull: compat.requiresNonNullAssistantContent),
    ]
    if compat.sendSessionAffinityHeaders || shouldSendOpenAICompletionsPromptCache(baseUrl: model.baseUrl, cacheRetention: resolveCacheRetention(options.cacheRetention, env: options.env), compat: compat) {
        middlewares.append(OpenAICompletionsSessionMiddleware(
            baseUrl: model.baseUrl,
            sessionId: resolveCacheRetention(options.cacheRetention, env: options.env) == .none ? nil : options.sessionId,
            cacheRetention: resolveCacheRetention(options.cacheRetention, env: options.env),
            sendSessionAffinityHeaders: compat.sendSessionAffinityHeaders,
            sessionAffinityFormat: compat.sessionAffinityFormat,
            supportsLongCacheRetention: compat.supportsLongCacheRetention,
            promptCacheKeyMode: compat.promptCacheKeyMode
        ))
    }
    if let cacheControl = openAICompatCacheControl(compat: compat, cacheRetention: resolveCacheRetention(options.cacheRetention, env: options.env)) {
        middlewares.append(OpenAICompletionsCacheControlMiddleware(
            cacheControl: cacheControl.mapValues(AnyCodable.init),
            supportsCacheControlOnTools: compat.supportsCacheControlOnTools
        ))
    }
    middlewares.append(OpenAICompletionsBudgetAndPriorityMiddleware(
        budget: thinkingBudget,
        field: compat.thinkingTokenBudgetField ?? (compat.supportsThinkingTokenBudget ? .thinkingTokenBudget : nil),
        priority: compat.vllmPriority
    ))
    if compat.thinkingFormat == .qwen, model.reasoning {
        let enabled = options.reasoningEffort != nil
        let effort = compat.supportsReasoningEffort ? options.reasoningEffort.map {
            mappedThinkingLevel(model: model, level: $0) ?? $0.rawValue
        } : nil
        middlewares.append(OpenAICompletionsThinkingMiddleware(enableThinking: enabled, effort: effort))
    }
    if compat.thinkingFormat == .qwenChatTemplate, model.reasoning {
        let enabled = options.reasoningEffort != nil
        middlewares.append(OpenAICompletionsChatTemplateMiddleware(enableThinking: enabled))
    }
    if compat.thinkingFormat == .chatTemplate, model.reasoning {
        middlewares.append(OpenAICompletionsConfiguredChatTemplateMiddleware(
            model: model,
            effort: options.reasoningEffort,
            kwargs: compat.chatTemplateKwargs,
            thinkingBudget: thinkingBudget
        ))
    }
    if compat.thinkingFormat == .baseten, model.reasoning {
        middlewares.append(OpenAICompletionsBasetenThinkingMiddleware(
            model: model,
            effort: options.reasoningEffort,
            args: compat.chatTemplateArgs,
            supportsReasoningEffort: compat.supportsReasoningEffort,
            thinkingBudget: thinkingBudget
        ))
    }
    if compat.thinkingFormat == .openrouter, model.reasoning {
        middlewares.append(OpenAICompletionsOpenRouterReasoningMiddleware(model: model, effort: options.reasoningEffort))
    }
    if compat.thinkingFormat == .deepseek, model.reasoning {
        let enabled = options.reasoningEffort != nil
        let mappedEffort: String?
        if compat.supportsReasoningEffort, let effort = options.reasoningEffort {
            mappedEffort = mappedThinkingLevel(model: model, level: effort) ?? compat.reasoningEffortMap?[effort] ?? effort.rawValue
        } else {
            mappedEffort = nil
        }
        let sendDisabled: Bool
        if let map = model.thinkingLevelMap, case .some(nil) = map[.off] {
            sendDisabled = false
        } else {
            sendDisabled = true
        }
        middlewares.append(OpenAICompletionsDeepSeekMiddleware(
            enableThinking: enabled, sendDisabled: sendDisabled, mappedEffort: mappedEffort))
    }
    if compat.requiresReasoningContentOnAssistantMessages {
        middlewares.append(OpenAICompletionsReasoningContentInjectionMiddleware())
    }
    if model.compat?.openRouterRouting != nil || model.compat?.vercelGatewayRouting != nil {
        middlewares.append(OpenAICompletionsRoutingMiddleware(
            baseUrl: model.baseUrl,
            openRouterRouting: model.compat?.openRouterRouting,
            vercelGatewayRouting: model.compat?.vercelGatewayRouting
        ))
    }
    let plan = resolveTranscriptTools(context.messages, support: compat.supportsMidConvoSystemMessages && compat.supportsMidConvoToolAdditions ? .additions : .none)
    let systems = context.messages.compactMap(\.transcriptSystemMessage)
    let additions = Dictionary(uniqueKeysWithValues: systems.enumerated().compactMap { index, system -> (Int, [AITool])? in
        guard index >= plan.foldedSystemMessages, let tools = system.toolsAdded, !tools.isEmpty else { return nil }
        return (index, tools)
    })
    if !additions.isEmpty {
        middlewares.append(OpenAICompletionsTranscriptToolsMiddleware(additions: additions, compat: compat))
    }
    if compat.supportsOpenAIGrammarTools,
       let grammarTools = try? makeOpenAIGrammarToolPayloads(
           tools: getDeclaredTools(context.messages),
           supportsOpenAIGrammarTools: true
       ), !grammarTools.isEmpty,
       let properties = try? createGrammarToolInputProperties(
           tools: getDeclaredTools(context.messages),
           supportsOpenAIGrammarTools: true
       ) {
        middlewares.append(OpenAICompletionsGrammarToolsMiddleware(
            grammarTools: grammarTools,
            grammarToolInputProperties: properties
        ))
    }
    if let samplingParams = options.samplingParams, !samplingParams.isEmpty {
        // Keep this last so custom keys override all named request fields.
        middlewares.append(OpenAISamplingParamsMiddleware(samplingParams: samplingParams))
    }
    return middlewares
}

private func applyOpenAICompletionsToolOnlyContent(data: Data, nonNull: Bool) -> Data {
    guard var payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          var messages = payload["messages"] as? [[String: Any]] else { return data }
    for index in messages.indices where messages[index]["role"] as? String == "assistant" &&
        messages[index]["tool_calls"] != nil && messages[index]["content"] == nil {
        if nonNull {
            messages[index]["content"] = ""
        } else {
            messages[index]["content"] = NSNull()
        }
    }
    payload["messages"] = messages
    return (try? JSONSerialization.data(withJSONObject: payload)) ?? data
}

private struct OpenAICompletionsToolOnlyContentMiddleware: OpenAIMiddleware {
    let nonNull: Bool

    func intercept(request: URLRequest) -> URLRequest {
        rewritingOpenAIRequestBodyData(request) { body in
            applyOpenAICompletionsToolOnlyContent(data: body, nonNull: nonNull)
        }
    }
}

private struct OpenAICompletionsMaxTokensMiddleware: OpenAIMiddleware {
    let field: OpenAICompatMaxTokensField

    func intercept(request: URLRequest) -> URLRequest {
        guard request.httpBody != nil else { return request }
        return rewritingOpenAIRequestBodyData(request) { body in
            applyOpenAICompletionsMaxTokensField(data: body, field: field)
        }
    }
}

func applyOpenAICompletionsMaxTokensField(data: Data, field: OpenAICompatMaxTokensField) -> Data {
    guard field == .maxTokens,
          var payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let limit = payload.removeValue(forKey: OpenAICompatMaxTokensField.maxCompletionTokens.rawValue) else {
        return data
    }
    payload[OpenAICompatMaxTokensField.maxTokens.rawValue] = limit
    return (try? JSONSerialization.data(withJSONObject: payload)) ?? data
}

private struct OpenAICompletionsGrammarToolsMiddleware: OpenAIMiddleware {
    let grammarTools: [String: OpenAICompletionsGrammarTool]
    let grammarToolInputProperties: [String: String]

    func intercept(request: URLRequest) -> URLRequest {
        return rewritingOpenAIRequestBody(request) { payload in
            if var tools = payload["tools"] as? [[String: Any]] {
                for index in tools.indices {
                    guard let function = tools[index]["function"] as? [String: Any],
                          let name = function["name"] as? String,
                          let grammarTool = grammarTools[name] else { continue }
                    tools[index] = grammarTool.payload
                }
                payload["tools"] = tools
            }

            if var messages = payload["messages"] as? [[String: Any]] {
                for messageIndex in messages.indices {
                    guard var toolCalls = messages[messageIndex]["tool_calls"] as? [[String: Any]] else { continue }
                    for toolIndex in toolCalls.indices {
                        guard let function = toolCalls[toolIndex]["function"] as? [String: Any],
                              let name = function["name"] as? String,
                              let inputProperty = grammarToolInputProperties[name],
                              let arguments = function["arguments"] as? String,
                              let data = arguments.data(using: .utf8),
                              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let input = object[inputProperty] as? String else { continue }
                        toolCalls[toolIndex].removeValue(forKey: "function")
                        toolCalls[toolIndex]["type"] = "custom"
                        toolCalls[toolIndex]["custom"] = ["name": name, "input": sanitizeSurrogates(input)]
                    }
                    messages[messageIndex]["tool_calls"] = toolCalls
                }
                payload["messages"] = messages
            }
            return true
        }
    }
}

private struct OpenAICompletionsGrammarTool: Sendable {
    let name: String
    let description: String
    let format: GrammarConstrainedSampling.Format
    let definition: String

    var payload: [String: Any] {
        [
            "type": "custom",
            "custom": [
                "name": name,
                "description": description,
                "format": [
                    "type": "grammar",
                    "grammar": [
                        "syntax": format.rawValue,
                        "definition": definition,
                    ],
                ],
            ],
        ]
    }
}

private func makeOpenAIGrammarToolPayloads(
    tools: [AITool],
    supportsOpenAIGrammarTools: Bool
) throws -> [String: OpenAICompletionsGrammarTool] {
    var result: [String: OpenAICompletionsGrammarTool] = [:]
    for tool in tools {
        guard let grammar = try resolveGrammarConstrainedSampling(
            tool: tool,
            supportsOpenAIGrammarTools: supportsOpenAIGrammarTools
        ) else { continue }
        result[tool.name] = OpenAICompletionsGrammarTool(
            name: tool.name,
            description: tool.description,
            format: grammar.format,
            definition: grammar.definition
        )
    }
    return result
}

private func validateGrammarToolCallReplay(
    messages: [Message],
    grammarToolInputProperties: [String: String]
) throws {
    guard !grammarToolInputProperties.isEmpty else { return }
    for message in messages {
        guard case .assistant(let assistant) = message else { continue }
        for case .toolCall(let toolCall) in assistant.content {
            guard let inputProperty = grammarToolInputProperties[toolCall.name] else { continue }
            _ = try getGrammarToolInput(
                toolName: toolCall.name,
                arguments: toolCall.arguments,
                inputProperty: inputProperty
            )
        }
    }
}

private func shouldSendOpenAICompletionsPromptCache(
    baseUrl: String,
    cacheRetention: CacheRetention,
    compat: ResolvedOpenAICompat
) -> Bool {
    cacheRetention != .none && compat.promptCacheKeyMode != .disabled &&
        (compat.promptCacheKeyMode == .enabled || baseUrl.contains("api.openai.com") ||
            (cacheRetention == .long && compat.supportsLongCacheRetention))
}

func applyOpenAICompletionsSessionAffinityHeaders(
    request: URLRequest,
    sessionId: String?,
    sendSessionAffinityHeaders: Bool,
    sessionAffinityFormat: SessionAffinityFormat
) -> URLRequest {
    guard sendSessionAffinityHeaders, let sessionId, !sessionId.isEmpty else { return request }
    var updated = request
    if sessionAffinityFormat == .openrouter {
        updated.setValue(sessionId, forHTTPHeaderField: "x-session-id")
    } else {
        if sessionAffinityFormat == .openai {
            updated.setValue(sessionId, forHTTPHeaderField: "session_id")
        }
        updated.setValue(sessionId, forHTTPHeaderField: "x-client-request-id")
        updated.setValue(sessionId, forHTTPHeaderField: "x-session-affinity")
    }
    return updated
}

func applyOpenAICompletionsPromptCache(
    data: Data,
    baseUrl: String,
    sessionId: String?,
    cacheRetention: CacheRetention,
    supportsLongCacheRetention: Bool,
    promptCacheKeyMode: PromptCacheKeyMode = .auto
) -> Data? {
    guard var payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    let shouldSendPromptCacheKey = cacheRetention != .none && promptCacheKeyMode != .disabled &&
        (promptCacheKeyMode == .enabled || baseUrl.contains("api.openai.com") ||
            (cacheRetention == .long && supportsLongCacheRetention))
    if shouldSendPromptCacheKey, let key = clampOpenAIPromptCacheKey(sessionId) {
        payload["prompt_cache_key"] = key
    } else {
        payload.removeValue(forKey: "prompt_cache_key")
    }

    if cacheRetention == .long, supportsLongCacheRetention {
        payload["prompt_cache_retention"] = "24h"
    } else {
        payload.removeValue(forKey: "prompt_cache_retention")
    }

    return try? JSONSerialization.data(withJSONObject: payload, options: [])
}

private struct OpenAICompletionsTranscriptToolsMiddleware: OpenAIMiddleware {
    private let markerPrefix = "\u{0}__PI_TRANSCRIPT_TOOLS__:"
    let additions: [Int: [AITool]]
    let compat: ResolvedOpenAICompat

    func intercept(request: URLRequest) -> URLRequest {
        return rewritingOpenAIRequestBody(request) { payload in
            guard let messages = payload["messages"] as? [[String: Any]] else { return false }

            let rewrittenMessages: [[String: Any]] = messages.compactMap { message in
                guard message["role"] as? String == "system",
                      let content = message["content"] as? String,
                      content.hasPrefix(markerPrefix) else { return message }

                let index = Int(content.dropFirst(markerPrefix.count)) ?? -1
                let tools = additions[index].flatMap { try? convertCompletionsTools($0, compat: compat) }
                    .flatMap { try? JSONEncoder().encode($0) }
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
                guard !tools.isEmpty else { return nil }
                return ["role": "system", "tools": tools]
            }

            payload["messages"] = rewrittenMessages
            return true
        }
    }
}

private func openAICompatCacheControl(compat: ResolvedOpenAICompat, cacheRetention: CacheRetention) -> [String: Any]? {
    guard compat.cacheControlFormat == .anthropic, cacheRetention != .none else { return nil }
    var cacheControl: [String: Any] = ["type": "ephemeral"]
    if cacheRetention == .long, compat.supportsLongCacheRetention {
        cacheControl["ttl"] = "1h"
    }
    return cacheControl
}

func applyOpenAICompatCacheControl(
    data: Data,
    cacheControl: [String: Any],
    supportsCacheControlOnTools: Bool
) -> Data? {
    guard var payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    guard var messages = payload["messages"] as? [[String: Any]] else { return nil }

    addCacheControlToInstructionMessage(messages: &messages, cacheControl: cacheControl)
    addCacheControlToLastConversationMessage(messages: &messages, cacheControl: cacheControl)
    payload["messages"] = messages

    if supportsCacheControlOnTools, var tools = payload["tools"] as? [[String: Any]], !tools.isEmpty {
        tools[tools.count - 1]["cache_control"] = cacheControl
        payload["tools"] = tools
    }

    return try? JSONSerialization.data(withJSONObject: payload, options: [])
}

private struct OpenAICompletionsSessionMiddleware: OpenAIMiddleware {
    let baseUrl: String
    let sessionId: String?
    let cacheRetention: CacheRetention
    let sendSessionAffinityHeaders: Bool
    let sessionAffinityFormat: SessionAffinityFormat
    let supportsLongCacheRetention: Bool
    let promptCacheKeyMode: PromptCacheKeyMode

    func intercept(request: URLRequest) -> URLRequest {
        let updated = applyOpenAICompletionsSessionAffinityHeaders(
            request: request,
            sessionId: sessionId,
            sendSessionAffinityHeaders: sendSessionAffinityHeaders,
            sessionAffinityFormat: sessionAffinityFormat
        )
        return rewritingOpenAIRequestBodyData(updated) { body in
            applyOpenAICompletionsPromptCache(
                data: body,
                baseUrl: baseUrl,
                sessionId: sessionId,
                cacheRetention: cacheRetention,
                supportsLongCacheRetention: supportsLongCacheRetention,
                promptCacheKeyMode: promptCacheKeyMode
            )
        }
    }
}

private func addCacheControlToInstructionMessage(messages: inout [[String: Any]], cacheControl: [String: Any]) {
    for index in messages.indices {
        guard let role = messages[index]["role"] as? String, role == "system" || role == "developer" else {
            continue
        }
        if addCacheControlToTextContent(message: &messages[index], cacheControl: cacheControl) {
            return
        }
    }
}

private func addCacheControlToLastConversationMessage(messages: inout [[String: Any]], cacheControl: [String: Any]) {
    for index in messages.indices.reversed() {
        guard let role = messages[index]["role"] as? String,
              role == "user" || role == "assistant" || role == "tool" else {
            continue
        }
        if addCacheControlToTextContent(message: &messages[index], cacheControl: cacheControl) {
            return
        }
    }
}

@discardableResult
private func addCacheControlToTextContent(message: inout [String: Any], cacheControl: [String: Any]) -> Bool {
    if let content = message["content"] as? String {
        guard !content.isEmpty else { return false }
        message["content"] = [
            [
                "type": "text",
                "text": content,
                "cache_control": cacheControl,
            ]
        ]
        return true
    }

    guard var content = message["content"] as? [[String: Any]] else { return false }
    for index in content.indices.reversed() {
        guard content[index]["type"] as? String == "text" else { continue }
        content[index]["cache_control"] = cacheControl
        message["content"] = content
        return true
    }
    return false
}

private struct OpenAICompletionsCacheControlMiddleware: OpenAIMiddleware {
    let cacheControl: [String: AnyCodable]
    let supportsCacheControlOnTools: Bool

    func intercept(request: URLRequest) -> URLRequest {
        return rewritingOpenAIRequestBodyData(request) { body in
            applyOpenAICompatCacheControl(
                data: body,
                cacheControl: cacheControl.mapValues(\.value),
                supportsCacheControlOnTools: supportsCacheControlOnTools
            )
        }
    }
}

private func streamManualOpenAICompletions(
    model: Model,
    options: OpenAICompletionsOptions,
    query: ChatQuery,
    middlewares: [OpenAIMiddleware]
) async throws -> AsyncThrowingStream<OpenAICompletionsStreamChunk, Error> {
    guard let apiKey = options.apiKey, !apiKey.isEmpty else {
        throw StreamError.missingApiKey(model.provider)
    }

    var request = URLRequest(url: try completionsRequestUrl(model: model))
    request.timeoutInterval = Double(options.timeoutMs ?? 60_000) / 1000.0
    request.httpMethod = "POST"
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    request.setValue("text/event-stream", forHTTPHeaderField: "accept")
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    applyProviderHeaders(
        identityHeaders(provider: model.provider, baseUrl: model.baseUrl, identity: options.identity),
        to: &request
    )

    request.httpBody = try JSONEncoder().encode(query)
    request = middlewares.reduce(request) { current, middleware in
        middleware.intercept(request: current)
    }
    applyProviderHeaders(
        mergeProviderHeaders(model.headers, options.headers),
        to: &request
    )
    request = applyingAzureDeploymentName(request, model: model, options: options)
    request.httpBody = try await transformPayload(options.onPayload, data: requestBodyData(request))
    return try await streamChatCompletions(request: request, model: model, options: options)
}

private struct OpenAICompletionsThinkingMiddleware: OpenAIMiddleware {
    let enableThinking: Bool
    let effort: String?

    func intercept(request: URLRequest) -> URLRequest {
        return rewritingOpenAIRequestBody(request) { payload in
            payload["enable_thinking"] = enableThinking
            if let effort { payload["reasoning_effort"] = effort }
            return true
        }
    }
}

/// Middleware for Qwen models that use chat-template format for thinking control.
/// v0.67.67: also sets `preserve_thinking: true` so multi-turn tool-call arguments survive
/// across turns. Without this, Qwen chat-template models lose prior thinking state and
/// degrade to empty `{}` tool-call payloads on the second turn.
private struct OpenAICompletionsChatTemplateMiddleware: OpenAIMiddleware {
    let enableThinking: Bool

    func intercept(request: URLRequest) -> URLRequest {
        guard request.httpBody != nil else { return request }
        return rewritingOpenAIRequestBody(request) { payload in
            payload["chat_template_kwargs"] = [
                "enable_thinking": enableThinking,
                "preserve_thinking": true,
            ]
            return true
        }
    }
}

private struct OpenAICompletionsConfiguredChatTemplateMiddleware: OpenAIMiddleware {
    let model: Model
    let effort: ThinkingLevel?
    let kwargs: [String: ChatTemplateKwargValue]
    let thinkingBudget: Int?

    func intercept(request: URLRequest) -> URLRequest {
        guard request.httpBody != nil else { return request }
        return rewritingOpenAIRequestBodyData(request) { body in
            applyOpenAIChatTemplateKwargs(data: body, model: model, effort: effort, kwargs: kwargs, thinkingBudget: thinkingBudget)
        }
    }
}

func applyOpenAIChatTemplateKwargs(
    data: Data,
    model: Model,
    effort: ThinkingLevel?,
    kwargs: [String: ChatTemplateKwargValue],
    thinkingBudget: Int? = nil
) -> Data? {
    guard var payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        return nil
    }

    let resolved = resolveOpenAIChatTemplateValues(model: model, effort: effort, values: kwargs, thinkingBudget: thinkingBudget)
    guard !resolved.isEmpty else { return nil }
    payload["chat_template_kwargs"] = resolved
    return try? JSONSerialization.data(withJSONObject: payload)
}

private func resolveOpenAIChatTemplateValues(
    model: Model,
    effort: ThinkingLevel?,
    values: [String: ChatTemplateKwargValue],
    thinkingBudget: Int? = nil
) -> [String: Any] {
    var resolved: [String: Any] = [:]
    for (key, value) in values {
        if let value = resolveChatTemplateKwarg(value, model: model, effort: effort, thinkingBudget: thinkingBudget) {
            resolved[key] = value
        }
    }
    return resolved
}

private struct OpenAICompletionsBasetenThinkingMiddleware: OpenAIMiddleware {
    let model: Model
    let effort: ThinkingLevel?
    let args: [String: ChatTemplateKwargValue]
    let supportsReasoningEffort: Bool
    let thinkingBudget: Int?

    func intercept(request: URLRequest) -> URLRequest {
        return rewritingOpenAIRequestBody(request) { payload in
            let resolvedArgs = resolveOpenAIChatTemplateValues(model: model, effort: effort, values: args, thinkingBudget: thinkingBudget)
            if !resolvedArgs.isEmpty {
                payload["chat_template_args"] = resolvedArgs
            }

            if supportsReasoningEffort, let resolvedEffort = basetenReasoningEffort(model: model, requested: effort) {
                payload["reasoning_effort"] = resolvedEffort
            }
            return true
        }
    }
}

private func basetenReasoningEffort(model: Model, requested: ThinkingLevel?) -> String? {
    guard let requested else {
        guard let map = model.thinkingLevelMap else { return nil }
        return map[.off] ?? nil
    }
    guard let map = model.thinkingLevelMap else { return requested.rawValue }
    switch map[ModelThinkingLevel(requested)] {
    case nil:
        return requested.rawValue
    case .some(nil):
        return nil
    case .some(.some(let mapped)):
        return mapped
    }
}

private func resolvedCompletionsThinkingBudget(model: Model, options: OpenAICompletionsOptions) -> Int? {
    guard model.reasoning, let effort = options.reasoningEffort else { return nil }
    let budget = clampThinkingBudgetToAnswerRoom(
        thinkingBudgetForLevel(effort, custom: options.thinkingBudgets),
        ceiling: options.maxTokens ?? model.maxTokens
    )
    return budget > 0 ? budget : nil
}

private func applyCompletionsBudgetAndPriority(
    payload: inout [String: Any], model: Model, options: OpenAICompletionsOptions, compat: ResolvedOpenAICompat
) {
    if let priority = compat.vllmPriority { payload["priority"] = priority }
    let field = compat.thinkingTokenBudgetField ?? (compat.supportsThinkingTokenBudget ? .thinkingTokenBudget : nil)
    if let field, let budget = resolvedCompletionsThinkingBudget(model: model, options: options) {
        payload[field.rawValue] = budget
    }
}

private struct OpenAICompletionsBudgetAndPriorityMiddleware: OpenAIMiddleware {
    let budget: Int?
    let field: ThinkingTokenBudgetField?
    let priority: Int?

    func intercept(request: URLRequest) -> URLRequest {
        return rewritingOpenAIRequestBody(request) { payload in
            if let priority { payload["priority"] = priority }
            if let field, let budget { payload[field.rawValue] = budget }
            return true
        }
    }
}

private func resolveChatTemplateKwarg(
    _ value: ChatTemplateKwargValue,
    model: Model,
    effort: ThinkingLevel?,
    thinkingBudget: Int?
) -> Any? {
    switch value {
    case .string(let value):
        return value
    case .number(let value):
        return value
    case .bool(let value):
        return value
    case .null:
        return NSNull()
    case .variable(.thinkingEnabled, let omitWhenOff):
        return effort == nil && omitWhenOff ? nil : effort != nil
    case .variable(.thinkingBudget, _):
        return thinkingBudget
    case .variable(.thinkingEffort, let omitWhenOff):
        guard let effort else {
            guard !omitWhenOff else { return nil }
            return mappedOffThinkingLevel(model: model)
        }
        return mappedThinkingLevel(model: model, level: effort) ?? effort.rawValue
    }
}

/// v0.70.1: Middleware for DeepSeek V4 models. Sets `thinking: { type: "enabled"|"disabled" }`
/// and, when reasoning is enabled, `reasoning_effort` mapped via the compat reasoning effort map.
private struct OpenAICompletionsDeepSeekMiddleware: OpenAIMiddleware {
    let enableThinking: Bool
    let sendDisabled: Bool
    let mappedEffort: String?

    func intercept(request: URLRequest) -> URLRequest {
        return rewritingOpenAIRequestBody(request) { payload in
            if enableThinking || sendDisabled {
                payload["thinking"] = ["type": enableThinking ? "enabled" : "disabled"]
            }
            if enableThinking, let mappedEffort {
                payload["reasoning_effort"] = mappedEffort
            }
            return true
        }
    }
}

/// v0.70.1: Injects an empty `reasoning_content` field into replayed assistant messages that
/// don't already carry one. DeepSeek V4 rejects assistant turns missing this field even when
/// no thinking content was produced.
private struct OpenAICompletionsReasoningContentInjectionMiddleware: OpenAIMiddleware {
    func intercept(request: URLRequest) -> URLRequest {
        return rewritingOpenAIRequestBody(request) { payload in
            guard var messages = payload["messages"] as? [[String: Any]] else { return false }
            var changed = false
            for index in messages.indices {
                let message = messages[index]
                guard let role = message["role"] as? String, role == "assistant" else { continue }
                if message["reasoning_content"] == nil {
                    messages[index]["reasoning_content"] = ""
                    changed = true
                }
            }
            guard changed else { return false }
            payload["messages"] = messages
            return true
        }
    }
}

/// Middleware for OpenRouter models that injects reasoning effort via the nested `reasoning` object.
/// v0.61.0 / v0.62.0: OpenRouter normalizes reasoning as `{ "reasoning": { "effort": "<level>" } }`;
/// when no effort is requested, explicitly disable reasoning with `"none"`.
private struct OpenAICompletionsOpenRouterReasoningMiddleware: OpenAIMiddleware {
    let model: Model
    let effort: ThinkingLevel?

    func intercept(request: URLRequest) -> URLRequest {
        return rewritingOpenAIRequestBody(request) { payload in
            var reasoning = payload["reasoning"] as? [String: Any] ?? [:]
            if let effort {
                reasoning["effort"] = mappedThinkingLevel(model: model, level: effort) ?? effort.rawValue
            } else if model.thinkingLevelMap?[.off] != .some(nil) {
                reasoning["effort"] = mappedOffThinkingLevel(model: model) ?? "none"
            }
            if !reasoning.isEmpty { payload["reasoning"] = reasoning }
            return true
        }
    }
}

private func encodeRoutingPercentile(_ value: OpenRouterRoutingPercentile) -> Any {
    switch value {
    case .scalar(let n):
        return n
    case .percentiles(let p50, let p75, let p90, let p99):
        var dict: [String: Any] = [:]
        if let v = p50 { dict["p50"] = v }
        if let v = p75 { dict["p75"] = v }
        if let v = p90 { dict["p90"] = v }
        if let v = p99 { dict["p99"] = v }
        return dict
    }
}

private struct OpenAICompletionsRoutingMiddleware: OpenAIMiddleware {
    let baseUrl: String
    let openRouterRouting: OpenRouterRouting?
    let vercelGatewayRouting: VercelGatewayRouting?

    func intercept(request: URLRequest) -> URLRequest {
        return rewritingOpenAIRequestBody(request) { payload in
            if baseUrl.contains("openrouter.ai"), let routing = openRouterRouting {
                // v0.67.0: full OpenRouter routing field set. Only emit fields the caller set.
                var provider: [String: Any] = [:]
                if let v = routing.allowFallbacks { provider["allow_fallbacks"] = v }
                if let v = routing.requireParameters { provider["require_parameters"] = v }
                if let v = routing.dataCollection { provider["data_collection"] = v }
                if let v = routing.zdr { provider["zdr"] = v }
                if let v = routing.enforceDistillableText { provider["enforce_distillable_text"] = v }
                if let only = routing.only { provider["only"] = only }
                if let order = routing.order { provider["order"] = order }
                if let ignore = routing.ignore { provider["ignore"] = ignore }
                if let q = routing.quantizations { provider["quantizations"] = q }
                if let sort = routing.sort {
                    switch sort {
                    case .named(let s):
                        provider["sort"] = s
                    case .structured(let by, let partition):
                        var dict: [String: Any] = [:]
                        if let by { dict["by"] = by }
                        if let partition { dict["partition"] = partition }
                        if !dict.isEmpty { provider["sort"] = dict }
                    }
                }
                if let mp = routing.maxPrice {
                    var price: [String: Any] = [:]
                    if let v = mp.prompt { price["prompt"] = v }
                    if let v = mp.completion { price["completion"] = v }
                    if let v = mp.image { price["image"] = v }
                    if let v = mp.audio { price["audio"] = v }
                    if let v = mp.request { price["request"] = v }
                    if !price.isEmpty { provider["max_price"] = price }
                }
                if let tp = routing.preferredMinThroughput {
                    provider["preferred_min_throughput"] = encodeRoutingPercentile(tp)
                }
                if let lat = routing.preferredMaxLatency {
                    provider["preferred_max_latency"] = encodeRoutingPercentile(lat)
                }
                payload["provider"] = provider
            }

            if baseUrl.contains("ai-gateway.vercel.sh"), let routing = vercelGatewayRouting {
                var gateway: [String: Any] = [:]
                if let only = routing.only { gateway["only"] = only }
                if let order = routing.order { gateway["order"] = order }
                if let v = routing.allowFallbacks { gateway["allow_fallbacks"] = v }
                if !gateway.isEmpty {
                    payload["providerOptions"] = ["gateway": gateway]
                }
            }
            return true
        }
    }
}

private func applyingAzureDeploymentName(_ request: URLRequest, model: Model, options: OpenAICompletionsOptions) -> URLRequest {
    guard model.provider == "azure" else { return request }
    let deploymentName = resolveDeploymentName(model: model, options: options)
    guard deploymentName != model.id else { return request }
    return rewritingOpenAIRequestBody(request) { payload in
        payload["model"] = deploymentName
        return true
    }
}

private func completionsRequestUrl(model: Model) throws -> URL {
    guard model.provider == "azure" else { return chatCompletionsUrl(baseUrl: model.baseUrl) }
    guard var components = URLComponents(string: model.baseUrl) else {
        throw AzureOpenAIResponsesError.invalidBaseUrl(model.baseUrl)
    }
    // Append the route to the path so a preserved Azure query stays a query.
    var path = components.path
    while path.hasSuffix("/") { path.removeLast() }
    components.path = path + "/chat/completions"
    guard let url = components.url else {
        throw AzureOpenAIResponsesError.invalidBaseUrl(model.baseUrl)
    }
    return url
}

private func chatCompletionsUrl(baseUrl: String) -> URL {
    var trimmed = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
        trimmed = "https://api.openai.com/v1"
    }
    if trimmed.hasSuffix("/") {
        trimmed.removeLast()
    }
    if trimmed.hasSuffix("/chat/completions") {
        return URL(string: trimmed)!
    }
    return URL(string: trimmed + "/chat/completions")!
}

private func streamChatCompletions(
    request: URLRequest,
    model: Model,
    options: OpenAICompletionsOptions
) async throws -> AsyncThrowingStream<OpenAICompletionsStreamChunk, Error> {
    let client = options.httpClient ?? DefaultProviderHTTPClient(env: options.env)
    let response = try await retryProviderRequest(
        maxRetries: options.maxRetries,
        maxRetryDelayMs: options.maxRetryDelayMs,
        signal: options.signal,
        onErrorResponse: { snapshot in options.onResponse?(snapshot) }
    ) {
        let response = try await client.send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw try await providerHTTPError(from: response)
        }
        return response
    }
    options.onResponse?(ResponseSnapshot(statusCode: response.statusCode, headers: response.headers))

    return AsyncThrowingStream { continuation in
        Task {
            var buffer = Data()
            let delimiterCrlf = Data([13, 10, 13, 10])
            let delimiterLf = Data([10, 10])

            do {
                for try await chunkData in response.body {
                    if options.signal?.isCancelled == true {
                        throw OpenAICompletionsStreamError.aborted
                    }
                    buffer.append(chunkData)
                    while let range = findStreamDelimiter(in: buffer, crlf: delimiterCrlf, lf: delimiterLf) {
                        let chunk = buffer.subdata(in: 0..<range.lowerBound)
                        buffer.removeSubrange(0..<range.upperBound)
                        if let data = openAISseJSONData(from: chunk) {
                            try await emitProviderStreamEvent(json: data, model: model, handler: options.onProviderStreamEvent)
                        }
                        if let event = parseOpenAISseEvent(from: chunk) {
                            continuation.yield(event)
                        }
                    }
                }

                if !buffer.isEmpty {
                    if let data = openAISseJSONData(from: buffer) {
                        try await emitProviderStreamEvent(json: data, model: model, handler: options.onProviderStreamEvent)
                    }
                    if let event = parseOpenAISseEvent(from: buffer) { continuation.yield(event) }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }
}

private func findStreamDelimiter(in buffer: Data, crlf: Data, lf: Data) -> Range<Data.Index>? {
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

private func parseOpenAISseEvent(from chunk: Data) -> OpenAICompletionsStreamChunk? {
    guard let json = openAISseJSONData(from: chunk) else { return nil }
    if var object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] {
        preferFunctionToolCallsOverEmptyCustomPayloads(in: &object)
        let rawUsage = decodeOpenAICompletionsRawUsage(from: object["usage"]) ?? decodeFirstChoiceUsage(from: object["choices"])
        let rawFinishReason = decodeFirstChoiceFinishReason(from: object["choices"])
        let rawNativeFinishReason = (object["choices"] as? [[String: Any]])?.first
            .flatMap(readOpenRouterNativeFinishReason)
        normalizeUnknownFinishReason(in: &object, rawFinishReason: rawFinishReason)
        object["object"] = object["object"] ?? "chat.completion.chunk"
        if let normalized = try? JSONSerialization.data(withJSONObject: object, options: []) {
            guard let result = try? JSONDecoder().decode(ChatStreamResult.self, from: normalized) else { return nil }
            return OpenAICompletionsStreamChunk(
                result: result,
                rawUsage: rawUsage,
                rawFinishReason: rawFinishReason,
                rawNativeFinishReason: rawNativeFinishReason,
                customToolCalls: decodeCustomToolCalls(from: object["choices"]),
                reasoning: decodeCompletionsReasoning(from: object["choices"]),
                reasoningOpaque: decodeCompletionsReasoningOpaque(from: object["choices"]),
                reasoningDetails: decodeCompletionsReasoningDetails(from: object["choices"])
            )
        }
    }
    guard let result = try? JSONDecoder().decode(ChatStreamResult.self, from: json) else { return nil }
    return OpenAICompletionsStreamChunk(
        result: result,
        rawUsage: nil,
        rawFinishReason: result.choices.first?.finishReason?.rawValue,
        rawNativeFinishReason: nil,
        customToolCalls: []
    )
}

private func openAISseJSONData(from chunk: Data) -> Data? {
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
    return payload.data(using: .utf8)
}

private func preferFunctionToolCallsOverEmptyCustomPayloads(in object: inout [String: Any]) {
    guard var choices = object["choices"] as? [[String: Any]] else { return }
    for choiceIndex in choices.indices {
        guard var delta = choices[choiceIndex]["delta"] as? [String: Any],
              var toolCalls = delta["tool_calls"] as? [[String: Any]] else { continue }
        var changed = false
        for toolIndex in toolCalls.indices {
            guard toolCalls[toolIndex]["function"] is [String: Any],
                  toolCalls[toolIndex]["custom"] is [String: Any] else { continue }
            toolCalls[toolIndex].removeValue(forKey: "custom")
            toolCalls[toolIndex]["type"] = "function"
            changed = true
        }
        if changed {
            delta["tool_calls"] = toolCalls
            choices[choiceIndex]["delta"] = delta
        }
    }
    object["choices"] = choices
}

private func decodeCustomToolCalls(from choices: Any?) -> [OpenAICompletionsCustomToolCall] {
    guard let first = (choices as? [[String: Any]])?.first,
          let delta = first["delta"] as? [String: Any],
          let toolCalls = delta["tool_calls"] as? [[String: Any]] else { return [] }
    return toolCalls.compactMap { toolCall in
        guard (toolCall["type"] as? String) == "custom",
              let custom = toolCall["custom"] as? [String: Any] else { return nil }
        return OpenAICompletionsCustomToolCall(
            index: toolCall["index"] as? Int,
            id: toolCall["id"] as? String,
            name: custom["name"] as? String ?? "",
            input: custom["input"] as? String ?? ""
        )
    }
}

private func decodeFirstChoiceFinishReason(from choices: Any?) -> String? {
    guard let choices = choices as? [[String: Any]], let first = choices.first else { return nil }
    return first["finish_reason"] as? String
}

private func normalizeUnknownFinishReason(in object: inout [String: Any], rawFinishReason: String?) {
    guard let rawFinishReason,
          ChatStreamResult.Choice.FinishReason(rawValue: rawFinishReason) == nil,
          var choices = object["choices"] as? [[String: Any]],
          !choices.isEmpty else { return }
    choices[0]["finish_reason"] = NSNull()
    object["choices"] = choices
}

private func decodeFirstChoiceUsage(from choices: Any?) -> OpenAICompletionsRawUsage? {
    guard let choices = choices as? [[String: Any]], let first = choices.first else { return nil }
    return decodeOpenAICompletionsRawUsage(from: first["usage"])
}

private func decodeOpenAICompletionsRawUsage(from value: Any?) -> OpenAICompletionsRawUsage? {
    guard let value, !(value is NSNull) else { return nil }
    guard JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value, options: []) else { return nil }
    return try? JSONDecoder().decode(OpenAICompletionsRawUsage.self, from: data)
}

private func requestBodyData(_ request: URLRequest) -> Data {
    openAIRequestBodyData(request) ?? Data()
}

private func collectStreamData(from bytes: URLSession.AsyncBytes) async throws -> Data {
    var data = Data()
    for try await byte in bytes {
        data.append(byte)
    }
    return data
}

private enum OpenAICompletionsStreamError: Error, LocalizedError {
    case aborted
    case unknown
    case invalidResponse
    case apiError(String)

    var errorDescription: String? {
        switch self {
        case .aborted:
            return "Request was aborted"
        case .unknown:
            return "OpenAI request failed"
        case .invalidResponse:
            return "OpenAI request failed: invalid response"
        case .apiError(let message):
            return message
        }
    }
}

private func decodeCompletionsReasoning(from choices: Any?) -> (field: String, text: String)? {
    guard let choice = (choices as? [[String: Any]])?.first,
          let delta = choice["delta"] as? [String: Any] else { return nil }
    for field in openAICompletionsReasoningFields {
        if let text = delta[field] as? String, !text.isEmpty { return (field, text) }
    }
    return nil
}

private func decodeCompletionsReasoningOpaque(from choices: Any?) -> String? {
    guard let choice = (choices as? [[String: Any]])?.first,
          let delta = choice["delta"] as? [String: Any],
          let opaque = delta["reasoning_opaque"] as? String, !opaque.isEmpty else { return nil }
    return opaque
}

private func decodeCompletionsReasoningDetails(from choices: Any?) -> [[String: AnyCodable]] {
    guard let choice = (choices as? [[String: Any]])?.first,
          let delta = choice["delta"] as? [String: Any],
          let details = delta["reasoning_details"] as? [Any] else { return [] }
    return details.compactMap(parseOpenAIReasoningDetail)
}

private func completionsReplayFields(
    _ assistant: AssistantMessage, model: Model, requiresThinkingAsText: Bool
) -> [String: AnyCodable] {
    let thinkingBlocks = assistant.content.compactMap { block -> ThinkingContent? in
        if case .thinking(let thinking) = block { return thinking }
        return nil
    }
    let toolCalls = assistant.content.compactMap { block -> ToolCall? in
        if case .toolCall(let toolCall) = block { return toolCall }
        return nil
    }
    let replay = resolveReasoningReplay(thinkingBlocks: thinkingBlocks, toolCalls: toolCalls)
    if case .details(let details) = replay {
        return ["reasoning_details": AnyCodable(details.map { $0.mapValues(\.value) })]
    }
    var fields: [String: AnyCodable] = [:]
    if !requiresThinkingAsText {
        let nonEmpty = thinkingBlocks.filter { !trimJavaScriptWhitespace($0.thinking).isEmpty }
        let field: String?
        switch replay {
        case .field(let name): field = name
        case .opaque(let name, _): field = name
        default: field = nil
        }
        if var field, !nonEmpty.isEmpty {
            if model.provider == "opencode-go", field == "reasoning" { field = "reasoning_content" }
            fields[field] = AnyCodable(nonEmpty.map(\.thinking).joined(separator: "\n"))
        }
    }
    if case .opaque(_, let opaque) = replay {
        fields["reasoning_opaque"] = AnyCodable(opaque)
    }
    return fields
}

private struct OpenAICompletionsReplayMiddleware: OpenAIMiddleware {
    let fields: [Int: [String: AnyCodable]]

    func intercept(request: URLRequest) -> URLRequest {
        guard !fields.isEmpty else { return request }
        return rewritingOpenAIRequestBody(request) { payload in
            guard var messages = payload["messages"] as? [[String: Any]] else { return false }
            for (index, values) in fields where messages.indices.contains(index) {
                for (key, value) in values { messages[index][key] = value.value }
            }
            payload["messages"] = messages
            return true
        }
    }
}
