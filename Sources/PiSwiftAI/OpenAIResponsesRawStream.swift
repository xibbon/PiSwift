import Foundation

/// Record reasoning items that the Responses server removed while replaying input.
func appendOpenAIReasoningRemovals(_ transformations: Any?, to output: inout AssistantMessage) {
    guard let transformations = transformations as? [Any] else { return }
    let removals: [[String: Any]] = transformations.compactMap { value in
        guard let item = value as? [String: Any],
              item["type"] as? String == "reasoning",
              item["action"] as? String == "removed",
              item["reason"] as? String != "turn_boundary" else { return nil }
        var removal: [String: Any] = [:]
        for key in ["type", "id", "action", "reason"] {
            if let value = item[key] { removal[key] = value }
        }
        return removal
    }
    guard !removals.isEmpty else { return }
    var diagnostics = output.diagnostics ?? []
    diagnostics.append(AssistantMessageDiagnostic(
        type: "openai_input_transformations",
        details: ["transformations": AnyCodable(removals)]
    ))
    output.diagnostics = diagnostics
}

private enum RawResponsesSlotKind {
    case thinking
    case text
    case function
    case grammar
}

private final class RawResponsesSlot {
    let kind: RawResponsesSlotKind
    let contentIndex: Int
    var partialInput: String
    let inputProperty: String?
    var jsonBuffer: GrammarToolInputJsonBuffer
    var argumentStream: ToolCallArgumentsStream
    init(kind: RawResponsesSlotKind, contentIndex: Int, partialInput: String,
         inputProperty: String?, jsonBuffer: GrammarToolInputJsonBuffer,
         argumentStream: ToolCallArgumentsStream = ToolCallArgumentsStream()) {
        self.kind = kind
        self.contentIndex = contentIndex
        self.partialInput = partialInput
        self.inputProperty = inputProperty
        self.jsonBuffer = jsonBuffer
        self.argumentStream = argumentStream
    }
}

func processRawOpenAIResponsesStream(
    request: URLRequest,
    model: Model,
    httpClient: (any ProviderHTTPClient)?,
    signal: CancellationToken?,
    maxRetries: Int?,
    maxRetryDelayMs: Int?,
    onResponse: ResponseHandler?,
    onProviderStreamEvent: ProviderStreamEventHandler? = nil,
    serviceTier: OpenAIServiceTier?,
    grammarToolInputProperties: [String: String],
    stream: AssistantMessageEventStream,
    output: inout AssistantMessage
) async throws {
    let client = httpClient ?? DefaultProviderHTTPClient()
    let response = try await retryProviderRequest(
        maxRetries: maxRetries,
        maxRetryDelayMs: maxRetryDelayMs,
        signal: signal,
        onErrorResponse: { snapshot in onResponse?(snapshot) }
    ) {
        let response = try await client.send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw try await providerHTTPError(from: response)
        }
        return response
    }
    onResponse?(ResponseSnapshot(statusCode: response.statusCode, headers: response.headers))

    stream.push(.start(partial: output))
    var slots: [Int: RawResponsesSlot] = [:]
    var collidedToolCallIndices: Set<Int> = []

    func outputIndex(_ event: [String: Any]) -> Int { event["output_index"] as? Int ?? 0 }

    func startSlot(index: Int, item: [String: Any]) {
        guard slots[index] == nil, let type = item["type"] as? String else { return }
        let contentIndex = output.content.count
        switch type {
        case "reasoning":
            output.content.append(.thinking(ThinkingContent(thinking: "")))
            slots[index] = RawResponsesSlot(
                kind: .thinking,
                contentIndex: contentIndex,
                partialInput: "",
                inputProperty: nil,
                jsonBuffer: GrammarToolInputJsonBuffer()
            )
            stream.push(.thinkingStart(contentIndex: contentIndex, partial: output))
        case "message":
            output.content.append(.text(TextContent(text: "")))
            slots[index] = RawResponsesSlot(
                kind: .text,
                contentIndex: contentIndex,
                partialInput: "",
                inputProperty: nil,
                jsonBuffer: GrammarToolInputJsonBuffer()
            )
            stream.push(.textStart(contentIndex: contentIndex, partial: output))
        case "function_call":
            let callId = item["call_id"] as? String ?? ""
            let itemId = item["id"] as? String ?? ""
            let arguments = item["arguments"] as? String ?? ""
            let argumentStream = ToolCallArgumentsStream()
            var tool = ToolCall(
                id: "\(callId)|\(itemId)",
                name: item["name"] as? String ?? "",
                arguments: argumentStream.append(arguments),
                namespace: item["namespace"] as? String
            )
            tool.argumentsJSON = nil
            output.content.append(.toolCall(tool))
            slots[index] = RawResponsesSlot(
                kind: .function,
                contentIndex: contentIndex,
                partialInput: arguments,
                inputProperty: nil,
                jsonBuffer: GrammarToolInputJsonBuffer(),
                argumentStream: argumentStream
            )
            stream.push(.toolCallStart(contentIndex: contentIndex, partial: output))
        case "custom_tool_call":
            let callId = item["call_id"] as? String ?? ""
            let itemId = item["id"] as? String ?? ""
            let name = item["name"] as? String ?? ""
            let input = item["input"] as? String ?? ""
            let property = grammarToolInputProperties[name] ?? "input"
            var tool = ToolCall(
                id: "\(callId)|\(itemId)",
                name: name,
                arguments: [property: AnyCodable(input)],
                namespace: item["namespace"] as? String
            )
            tool.argumentsJSON = nil
            output.content.append(.toolCall(tool))
            slots[index] = RawResponsesSlot(
                kind: .grammar,
                contentIndex: contentIndex,
                partialInput: input,
                inputProperty: property,
                jsonBuffer: GrammarToolInputJsonBuffer()
            )
            stream.push(.toolCallStart(contentIndex: contentIndex, partial: output))
        default:
            break
        }
    }

    func appendGrammar(index: Int, nextInput: String, close: Bool, inputDelta: String? = nil) throws {
        guard var slot = slots[index], slot.kind == .grammar,
              let property = slot.inputProperty,
              case .toolCall(var tool) = output.content[slot.contentIndex] else { return }
        let delta: String?
        if close {
            delta = try closeGrammarToolInputJson(buffer: &slot.jsonBuffer, inputProperty: property, finalInput: nextInput)
            slot.partialInput = nextInput
        } else if let inputDelta {
            let piece = slot.jsonBuffer.input.isEmpty && !slot.partialInput.isEmpty
                ? slot.partialInput + inputDelta : inputDelta
            delta = try appendGrammarToolInputJsonDelta(buffer: &slot.jsonBuffer, inputProperty: property,
                                                       inputDelta: piece)
            slot.partialInput += inputDelta
        } else {
            return
        }
        tool.arguments = [property: AnyCodable(slot.partialInput)]
        tool.argumentsJSON = nil
        output.content[slot.contentIndex] = .toolCall(tool)
        slots[index] = slot
        if let delta {
            stream.push(.toolCallDelta(contentIndex: slot.contentIndex, delta: delta, partial: output))
        }
    }

    for try await frame in iterateSseEvents(body: response.body, signal: signal) {
        if signal?.isCancelled == true { throw CancellationError() }
        guard frame.data != "[DONE]", let data = frame.data.data(using: .utf8),
              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
        try await emitProviderStreamEvent(object: event, model: model, handler: onProviderStreamEvent)
        guard let type = event["type"] as? String else { continue }
        let index = outputIndex(event)

        switch type {
        case "response.created":
            output.responseId = (event["response"] as? [String: Any])?["id"] as? String
        case "response.output_item.added":
            if let item = event["item"] as? [String: Any] {
                // Without output_index, parallel calls share the fallback slot. Even if
                // later done events arrive, their arguments cannot be assigned safely.
                if event["output_index"] == nil,
                   let prior = slots[index],
                   case .toolCall = output.content[prior.contentIndex] {
                    collidedToolCallIndices.insert(prior.contentIndex)
                }
                startSlot(index: index, item: item)
            }
        case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
            guard let slot = slots[index], slot.kind == .thinking,
                  let delta = event["delta"] as? String,
                  case .thinking(var thinking) = output.content[slot.contentIndex] else { continue }
            thinking.thinking += delta
            output.content[slot.contentIndex] = .thinking(thinking)
            stream.push(.thinkingDelta(contentIndex: slot.contentIndex, delta: delta, partial: output))
        case "response.reasoning_summary_part.done":
            guard let slot = slots[index], slot.kind == .thinking,
                  case .thinking(var thinking) = output.content[slot.contentIndex] else { continue }
            thinking.thinking += "\n\n"
            output.content[slot.contentIndex] = .thinking(thinking)
            stream.push(.thinkingDelta(contentIndex: slot.contentIndex, delta: "\n\n", partial: output))
        case "response.output_text.delta", "response.refusal.delta":
            guard let slot = slots[index], slot.kind == .text,
                  let delta = event["delta"] as? String,
                  case .text(var text) = output.content[slot.contentIndex] else { continue }
            text.text += delta
            output.content[slot.contentIndex] = .text(text)
            stream.push(.textDelta(contentIndex: slot.contentIndex, delta: delta, partial: output))
        case "response.function_call_arguments.delta":
            guard var slot = slots[index], slot.kind == .function,
                  let delta = event["delta"] as? String,
                  case .toolCall(var tool) = output.content[slot.contentIndex] else { continue }
            tool.arguments = slot.argumentStream.append(delta)
            tool.argumentsJSON = nil
            output.content[slot.contentIndex] = .toolCall(tool)
            slots[index] = slot
            stream.push(.toolCallDelta(contentIndex: slot.contentIndex, delta: delta, partial: output))
        case "response.function_call_arguments.done":
            guard var slot = slots[index], slot.kind == .function,
                  let arguments = event["arguments"] as? String,
                  case .toolCall(var tool) = output.content[slot.contentIndex] else { continue }
            let delta = finalToolCallArgumentsDelta(previous: slot.argumentStream.text, final: arguments)
            slot.partialInput = arguments
            tool.arguments = slot.argumentStream.replace(arguments).arguments
            tool.argumentsJSON = nil
            output.content[slot.contentIndex] = .toolCall(tool)
            slots[index] = slot
            if let delta {
                stream.push(.toolCallDelta(contentIndex: slot.contentIndex, delta: delta, partial: output))
            }
        case "response.custom_tool_call_input.delta":
            guard let slot = slots[index], let delta = event["delta"] as? String else { continue }
            try appendGrammar(index: index, nextInput: "", close: false, inputDelta: delta)
        case "response.custom_tool_call_input.done":
            try appendGrammar(index: index, nextInput: event["input"] as? String ?? "", close: true)
        case "response.output_item.done":
            guard let item = event["item"] as? [String: Any] else { continue }
            startSlot(index: index, item: item)
            guard let slot = slots[index] else { continue }
            if case .toolCall(var tool) = output.content[slot.contentIndex],
               let namespace = item["namespace"] as? String {
                tool.namespace = namespace
                output.content[slot.contentIndex] = .toolCall(tool)
            }
            switch slot.kind {
            case .thinking:
                if case .thinking(var thinking) = output.content[slot.contentIndex] {
                    if let encoded = try? JSONSerialization.data(withJSONObject: item),
                       let signature = String(data: encoded, encoding: .utf8) {
                        thinking.thinkingSignature = signature
                    }
                    let summaryText = (item["summary"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n\n")
                    let contentText = (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n\n")
                    let finalText = summaryText.isEmpty ? contentText : summaryText
                    if !finalText.isEmpty { thinking.thinking = finalText }
                    output.content[slot.contentIndex] = .thinking(thinking)
                    stream.push(.thinkingEnd(contentIndex: slot.contentIndex, content: thinking.thinking, partial: output))
                }
            case .text:
                if case .text(var text) = output.content[slot.contentIndex] {
                    text.textSignature = (item["id"] as? String).map { encodeTextSignatureV1(id: $0, phase: item["phase"] as? String) }
                    if let parts = item["content"] as? [[String: Any]] {
                        text.text = parts.compactMap { $0["text"] as? String ?? $0["refusal"] as? String }.joined()
                    }
                    output.content[slot.contentIndex] = .text(text)
                    stream.push(.textEnd(contentIndex: slot.contentIndex, content: text.text, partial: output))
                }
            case .function:
                if case .toolCall(var tool) = output.content[slot.contentIndex] {
                    let finalArguments = item["arguments"] as? String ?? ""
                    let arguments = finalArguments.isEmpty ? slot.argumentStream.text : finalArguments
                    tool.finalizeArguments(from: arguments)
                    output.content[slot.contentIndex] = .toolCall(tool)
                    stream.push(.toolCallEnd(contentIndex: slot.contentIndex, toolCall: tool, partial: output))
                }
            case .grammar:
                try appendGrammar(
                    index: index,
                    nextInput: item["input"] as? String ?? slot.partialInput,
                    close: true
                )
                if case .toolCall(var tool) = output.content[slot.contentIndex] {
                    tool.argumentsJSON = toolArgumentsToOrderedJSON(tool.arguments)
                    output.content[slot.contentIndex] = .toolCall(tool)
                    stream.push(.toolCallEnd(contentIndex: slot.contentIndex, toolCall: tool, partial: output))
                }
            }
            slots.removeValue(forKey: index)
        case "response.completed", "response.incomplete":
            if let response = event["response"] as? [String: Any] {
                appendOpenAIReasoningRemovals(response["input_transformations"], to: &output)
                output.responseId = response["id"] as? String ?? output.responseId
                let actualTier = (response["service_tier"] as? String).flatMap(OpenAIServiceTier.init(rawValue:))
                applyRawResponsesUsage(response["usage"], model: model, serviceTier: actualTier ?? serviceTier, output: &output)
                let status = response["status"] as? String ?? (type == "response.completed" ? "completed" : "incomplete")
                let reason = (response["incomplete_details"] as? [String: Any])?["reason"] as? String
                output.rawStopReason = reason.map { "\(status).\($0)" } ?? status
                let result = mapResponsesStopReason(status, incompleteReason: reason)
                output.stopReason = result.stopReason
                output.errorMessage = result.errorMessage
                if output.stopReason == .stop,
                   output.content.contains(where: { if case .toolCall = $0 { true } else { false } }) {
                    output.stopReason = .toolUse
                }
                let unfinished = collidedToolCallIndices.union(slots.values.compactMap { slot in
                    if case .toolCall = output.content[slot.contentIndex] { slot.contentIndex } else { nil }
                })
                if let message = unfinishedResponsesToolCallMessage(output: output, contentIndices: unfinished) {
                    throw ValidationError.constrainedSampling(message)
                }
                return
            }
        case "response.failed":
            let response = event["response"] as? [String: Any] ?? [:]
            output.rawStopReason = response["status"] as? String
            let message: String
            if let error = response["error"] as? [String: Any] {
                message = "\(error["code"] as? String ?? "unknown"): \(error["message"] as? String ?? "no message")"
            } else if let reason = (response["incomplete_details"] as? [String: Any])?["reason"] as? String {
                message = "incomplete: \(reason)"
            } else {
                message = "Unknown error (no error details in response)"
            }
            throw ValidationError.constrainedSampling(message)
        case "error":
            throw ValidationError.constrainedSampling("Error Code \(event["code"] as? String ?? "undefined"): \(event["message"] as? String ?? "undefined")")
        default:
            break
        }
    }
}

func finishRawResponsesOutput(
    output: AssistantMessage,
    signal: CancellationToken?,
    providerName: String
) throws {
    if signal?.isCancelled == true { throw CancellationError() }
    if output.stopReason == .pending {
        throw ValidationError.constrainedSampling("\(providerName) stream ended without a stop reason")
    }
    if output.stopReason == .aborted { throw CancellationError() }
    if output.stopReason == .error {
        throw ValidationError.constrainedSampling(output.errorMessage ?? "Provider returned an error stop reason")
    }
}

private func applyRawResponsesUsage(
    _ value: Any?,
    model: Model,
    serviceTier: OpenAIServiceTier?,
    output: inout AssistantMessage
) {
    guard let usage = value as? [String: Any] else { return }
    let inputDetails = usage["input_tokens_details"] as? [String: Any]
    let outputDetails = usage["output_tokens_details"] as? [String: Any]
    let cached = inputDetails?["cached_tokens"] as? Int ?? 0
    let cacheWrite = inputDetails?["cache_write_tokens"] as? Int ?? 0
    let input = usage["input_tokens"] as? Int ?? 0
    let generated = usage["output_tokens"] as? Int ?? 0
    output.usage = Usage(
        input: max(0, input - cached - cacheWrite),
        output: generated,
        cacheRead: cached,
        cacheWrite: cacheWrite,
        reasoning: outputDetails?["reasoning_tokens"] as? Int,
        totalTokens: usage["total_tokens"] as? Int ?? input + generated
    )
    calculateCost(model: model, usage: &output.usage)
    applyServiceTierPricing(&output.usage, serviceTier: serviceTier, model: model)
}
