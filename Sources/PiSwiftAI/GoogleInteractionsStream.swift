import Foundation

/// Read the step events for one Interactions response. Keep the partial message on failure.
func consumeGoogleInteractions(
    body: AsyncThrowingStream<Data, Error>, model: Model, output: inout AssistantMessage,
    stream: AssistantMessageEventStream, signal: CancellationToken?,
    onProviderStreamEvent: ProviderStreamEventHandler?
) async throws {
    stream.push(.start(partial: output))
    var steps = GoogleInteractionSteps()
    var status: String?
    var chunks = body.makeAsyncIterator()
    var decoder = SseFrameDecoder()
    readBody: while true {
        let chunk = try await chunks.next()
        for frame in decoder.decode(chunk) {
            if signal?.isCancelled == true || Task.isCancelled { throw CancellationError() }
            guard !frame.data.isEmpty, frame.data != "[DONE]" else { continue }
            let value = try JSONSerialization.jsonObject(with: Data(frame.data.utf8), options: .fragmentsAllowed)
            if let onProviderStreamEvent { try await onProviderStreamEvent(AnyCodable(value), model) }
            guard let event = value as? [String: Any] else { continue }
            switch event["event_type"] as? String {
            case "interaction.completed":
                guard let interaction = event["interaction"] as? [String: Any] else { continue }
                if output.responseId?.isEmpty != false {
                    output.responseId = interaction["id"] as? String
                }
                if let usage = interaction["usage"] as? [String: Any] {
                    output.usage = try googleInteractionsUsage(usage, model: model)
                }
                status = interaction["status"] as? String
            case "error":
                let detail = event["error"] as? [String: Any]
                throw StreamError.providerRequest(statusCode: nil, headers: nil,
                    message: detail?["message"] as? String ?? "Google stream error")
            default:
                steps.apply(event, output: &output, stream: stream)
            }
            if status != nil { break readBody }
        }
        if chunk == nil { break }
    }
    if signal?.isCancelled == true || Task.isCancelled { throw CancellationError() }
    guard let status else {
        throw StreamError.providerRequest(statusCode: nil, headers: nil,
            message: "Google stream ended before interaction.completed")
    }
    output.rawStopReason = status
    switch status {
    case "completed": output.stopReason = .stop
    case "requires_action": output.stopReason = .toolUse
    case "incomplete": output.stopReason = .length
    default:
        throw StreamError.providerRequest(statusCode: nil, headers: nil,
            message: "Interaction ended with status \(status)")
    }
    stream.push(.done(reason: output.stopReason, message: output))
}

private func googleInteractionsUsage(_ counts: [String: Any], model: Model) throws -> Usage {
    let cached = counts["total_cached_tokens"] as? Int ?? 0
    let thought = counts["total_thought_tokens"] as? Int ?? 0
    let input = (counts["total_input_tokens"] as? Int ?? 0).subtractingReportingOverflow(cached)
    let output = (counts["total_output_tokens"] as? Int ?? 0).addingReportingOverflow(thought)
    guard !input.overflow, !output.overflow else { throw StreamError.invalidHTTPResponse }
    var usage = Usage(input: input.partialValue, output: output.partialValue,
                      cacheRead: cached, cacheWrite: 0, reasoning: thought,
                      totalTokens: counts["total_tokens"] as? Int ?? 0)
    calculateCost(model: model, usage: &usage)
    return usage
}

private struct GoogleInteractionSteps {
    private var contentIndices: [Int: Int] = [:]
    private var arguments: [Int: ToolCallArgumentsStream] = [:]

    mutating func apply(_ event: [String: Any], output: inout AssistantMessage,
                        stream: AssistantMessageEventStream) {
        guard let index = event["index"] as? Int else { return }
        switch event["event_type"] as? String {
        case "step.start":
            guard let step = event["step"] as? [String: Any] else { return }
            let slot = output.content.count
            switch step["type"] as? String {
            case "thought":
                let signature = step["signature"] as? String
                output.content.append(.thinking(ThinkingContent(thinking: "",
                    thinkingSignature: signature == "" ? nil : signature)))
                stream.push(.thinkingStart(contentIndex: slot, partial: output))
            case "model_output":
                output.content.append(.text(TextContent(text: "")))
                stream.push(.textStart(contentIndex: slot, partial: output))
            case "function_call":
                guard let id = step["id"] as? String, let name = step["name"] as? String else { return }
                output.content.append(.toolCall(ToolCall(id: id, name: name, arguments: [:])))
                arguments[index] = ToolCallArgumentsStream()
                stream.push(.toolCallStart(contentIndex: slot, partial: output))
            default: return
            }
            contentIndices[index] = slot
        case "step.delta":
            guard let slot = contentIndices[index], let delta = event["delta"] as? [String: Any] else { return }
            applyDelta(delta, slot: slot, index: index, output: &output, stream: stream)
        case "step.stop":
            guard let slot = contentIndices.removeValue(forKey: index) else { return }
            switch output.content[slot] {
            case .thinking(let thought):
                stream.push(.thinkingEnd(contentIndex: slot, content: thought.thinking, partial: output))
            case .text(let block):
                stream.push(.textEnd(contentIndex: slot, content: block.text, partial: output))
            case .toolCall(var call):
                call.finalizeArguments(from: arguments.removeValue(forKey: index)?.text ?? "")
                output.content[slot] = .toolCall(call)
                stream.push(.toolCallEnd(contentIndex: slot, toolCall: call, partial: output))
            case .image: break
            }
        default: break
        }
    }

    private func applyDelta(_ delta: [String: Any], slot: Int, index: Int,
                            output: inout AssistantMessage, stream: AssistantMessageEventStream) {
        switch (delta["type"] as? String, output.content[slot]) {
        case ("text", .text(var block)):
            guard let text = delta["text"] as? String else { return }
            block.text += text
            output.content[slot] = .text(block)
            stream.push(.textDelta(contentIndex: slot, delta: text, partial: output))
        case ("thought_summary", .thinking(var block)):
            guard let part = delta["content"] as? [String: Any], part["type"] as? String == "text",
                  let text = part["text"] as? String, !text.isEmpty else { return }
            block.thinking += text
            output.content[slot] = .thinking(block)
            stream.push(.thinkingDelta(contentIndex: slot, delta: text, partial: output))
        case ("thought_signature", .thinking(var block)):
            block.thinkingSignature = (block.thinkingSignature ?? "") + (delta["signature"] as? String ?? "")
            output.content[slot] = .thinking(block)
        case ("arguments_delta", .toolCall(var call)):
            guard let parser = arguments[index], let fragment = delta["arguments"] as? String,
                  !fragment.isEmpty else { return }
            call.arguments = parser.append(fragment)
            output.content[slot] = .toolCall(call)
            stream.push(.toolCallDelta(contentIndex: slot, delta: fragment, partial: output))
        default: break
        }
    }
}
