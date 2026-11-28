import Foundation
import CoreFoundation

// MARK: - Canonical JSON-object codec for content blocks and usage
//
// Single source of truth for how a `ContentBlock` / `Usage` serializes to the JSON shape used by
// session persistence, session-event streaming, HTML export, and the proxy transport. Every
// consumer delegates here so a new or changed field can never be covered by one encoder and
// silently dropped by another (the class of bug that made redacted-thinking / reasoning-signature
// sessions unresumable). These emit/accept Foundation `[String: Any]` objects (JSONSerialization
// shape); Codable consumers bridge through `AnyCodable`.

public func contentBlockToJSONObject(_ block: ContentBlock) -> [String: Any] {
    switch block {
    case .text(let text):
        // `textSignature` carries provider reasoning-item references (OpenAI Responses
        // item ids, Gemini thought signatures). Dropping it corrupts resume for those
        // providers, so persist it whenever present.
        var dict: [String: Any] = ["type": "text", "text": text.text]
        if let signature = text.textSignature { dict["textSignature"] = signature }
        return dict
    case .thinking(let thinking):
        // `redacted` marks a `redacted_thinking` block whose `thinkingSignature` holds an
        // opaque encrypted payload (NOT a normal thinking signature). Losing the flag on
        // round-trip makes the outbound Anthropic path emit an invalid `thinking` block,
        // so the whole resumed conversation is rejected. Persist it.
        var dict: [String: Any] = ["type": "thinking", "thinking": thinking.thinking]
        if let signature = thinking.thinkingSignature { dict["thinkingSignature"] = signature }
        if let redacted = thinking.redacted { dict["redacted"] = redacted }
        return dict
    case .image(let image):
        return ["type": "image", "data": image.data, "mimeType": image.mimeType]
    case .toolCall(let call):
        var dict: [String: Any] = ["type": "toolCall", "id": call.id, "name": call.name, "arguments": call.arguments.mapValues { $0.value }]
        if let error = call.argumentsError { dict["argumentsError"] = error }
        if let namespace = call.namespace { dict["namespace"] = namespace }
        if let signature = call.thoughtSignature { dict["thoughtSignature"] = signature }
        return dict
    }
}

public func contentBlockFromJSONObject(_ dict: [String: Any]) -> ContentBlock? {
    contentBlockFromJSONObject(dict, ordered: nil)
}

public func contentBlockFromJSONObject(_ dict: [String: Any], ordered: OrderedJSON?) -> ContentBlock? {
    guard let type = dict["type"] as? String else { return nil }
    switch type {
    case "text":
        return .text(TextContent(
            text: dict["text"] as? String ?? "",
            textSignature: dict["textSignature"] as? String
        ))
    case "thinking":
        return .thinking(ThinkingContent(
            thinking: dict["thinking"] as? String ?? "",
            thinkingSignature: dict["thinkingSignature"] as? String,
            redacted: jsonBoolean(dict["redacted"])
        ))
    case "image":
        guard let data = dict["data"] as? String else { return nil }
        return .image(ImageContent(data: data, mimeType: dict["mimeType"] as? String ?? ""))
    case "toolCall":
        guard let id = dict["id"] as? String, let name = dict["name"] as? String else { return nil }
        let args = dict["arguments"] as? [String: Any] ?? [:]
        let anyArgs = args.mapValues { AnyCodable($0) }
        let hasArgumentsError = (dict["argumentsError"] as? String)?.isEmpty == false
        let source = hasArgumentsError ? nil : ordered?["arguments"].map(javascriptPropertyOrder)
        return .toolCall(ToolCall(id: id, name: name, arguments: anyArgs, thoughtSignature: dict["thoughtSignature"] as? String, namespace: dict["namespace"] as? String, argumentsJSON: source, argumentsError: dict["argumentsError"] as? String))
    default:
        return nil
    }
}

public func usageToJSONObject(_ usage: Usage) -> [String: Any] {
    var result: [String: Any] = [
        "input": usage.input,
        "output": usage.output,
        "cacheRead": usage.cacheRead,
        "cacheWrite": usage.cacheWrite,
        "totalTokens": usage.totalTokens,
        "cost": [
            "input": usage.cost.input,
            "output": usage.cost.output,
            "cacheRead": usage.cost.cacheRead,
            "cacheWrite": usage.cost.cacheWrite,
            "total": usage.cost.total,
        ],
    ]
    if let totalFromProvider = usage.cost.totalFromProvider {
        var cost = result["cost"] as? [String: Any] ?? [:]
        cost["totalFromProvider"] = totalFromProvider
        result["cost"] = cost
    }
    if let reasoning = usage.reasoning { result["reasoning"] = reasoning }
    if let imageOutput = usage.imageOutput { result["imageOutput"] = imageOutput }
    if let cacheWrite1h = usage.cacheWrite1h { result["cacheWrite1h"] = cacheWrite1h }
    return result
}

public func usageFromJSONObject(_ dict: [String: Any]) -> Usage {
    let input = dict["input"] as? Int ?? 0
    let output = dict["output"] as? Int ?? 0
    let cacheRead = dict["cacheRead"] as? Int ?? 0
    let cacheWrite = dict["cacheWrite"] as? Int ?? 0
    let totalTokens = dict["totalTokens"] as? Int ?? (input + output + cacheRead + cacheWrite)
    var usage = Usage(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite,
        cacheWrite1h: dict["cacheWrite1h"] as? Int, reasoning: dict["reasoning"] as? Int,
        imageOutput: dict["imageOutput"] as? Int, totalTokens: totalTokens)
    if let cost = dict["cost"] as? [String: Any] {
        usage.cost.input = cost["input"] as? Double ?? 0
        usage.cost.output = cost["output"] as? Double ?? 0
        usage.cost.cacheRead = cost["cacheRead"] as? Double ?? 0
        usage.cost.cacheWrite = cost["cacheWrite"] as? Double ?? 0
        usage.cost.total = cost["total"] as? Double ?? 0
        usage.cost.totalFromProvider = cost["totalFromProvider"] as? Bool
    }
    return usage
}

public func assistantMessageToJSONObject(_ message: AssistantMessage) -> [String: Any] {
    var result: [String: Any] = [
        "role": "assistant", "content": message.content.map(contentBlockToJSONObject),
        "api": message.api.rawValue, "provider": message.provider, "model": message.model,
        "usage": usageToJSONObject(message.usage), "stopReason": message.stopReason.rawValue,
        "timestamp": Int(message.timestamp),
    ]
    if let value = message.responseId { result["responseId"] = value }
    if let value = message.responseModel { result["responseModel"] = value }
    if let value = message.providerThinkingLevel { result["providerThinkingLevel"] = value }
    if let value = message.thinkingLevel { result["thinkingLevel"] = value.rawValue }
    if let value = message.endTurn { result["endTurn"] = value }
    if let value = message.errorMessage { result["errorMessage"] = value }
    if let value = message.rawStopReason { result["rawStopReason"] = value }
    if let values = message.diagnostics {
        result["diagnostics"] = values.map { diagnostic -> [String: Any] in
            var value: [String: Any] = ["type": diagnostic.type, "timestamp": Int(diagnostic.timestamp),
                "details": diagnostic.details.mapValues(\.value)]
            if let error = diagnostic.error {
                var info: [String: Any] = ["message": error.message]
                if let name = error.name { info["name"] = name }
                if let stack = error.stack { info["stack"] = stack }
                if let code = error.code {
                    switch code {
                    case .string(let code): info["code"] = code
                    case .number(let code): info["code"] = code
                    }
                }
                value["error"] = info
            }
            return value
        }
    }
    if let value = message.deferred {
        var deferred: [String: Any] = ["provider": value.provider, "modelId": value.modelId, "api": value.api, "id": value.id]
        if let expiresAt = value.expiresAt { deferred["expiresAt"] = expiresAt }
        if let pollAfterMs = value.pollAfterMs { deferred["pollAfterMs"] = pollAfterMs }
        if let data = value.data { deferred["data"] = data.value }
        result["deferred"] = deferred
    }
    if let value = message.durationMs { result["durationMs"] = value }
    if let value = message.providerContent { result["providerContent"] = value.value }
    return result
}

private func durationMillisecondsFromJSON(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    let value = number.doubleValue
    guard value.isFinite else { return nil }
    let rounded = max(0, value.rounded())
    return rounded >= Double(Int.max) ? Int.max : Int(rounded)
}

public func assistantMessageFromJSONObject(_ dict: [String: Any]) -> AssistantMessage {
    assistantMessageFromJSONObject(dict, ordered: nil)
}

public func assistantMessageFromJSONObject(_ dict: [String: Any], ordered: OrderedJSON?) -> AssistantMessage {
    var message = AssistantMessage(
        content: (dict["content"] as? [[String: Any]] ?? []).enumerated().compactMap { index, block in
            contentBlockFromJSONObject(block, ordered: ordered?["content"]?[index])
        },
        api: Api(rawValue: dict["api"] as? String ?? "") ?? .openAIResponses,
        provider: dict["provider"] as? String ?? "", model: dict["model"] as? String ?? "",
        responseModel: dict["responseModel"] as? String,
        responseId: dict["responseId"] as? String,
        usage: usageFromJSONObject(dict["usage"] as? [String: Any] ?? [:]),
        stopReason: StopReason(rawValue: dict["stopReason"] as? String ?? "stop") ?? .stop,
        errorMessage: dict["errorMessage"] as? String,
        timestamp: (dict["timestamp"] as? NSNumber)?.int64Value ?? 0,
        rawStopReason: dict["rawStopReason"] as? String,
        diagnostics: (dict["diagnostics"] as? [[String: Any]])?.compactMap {
            guard let type = $0["type"] as? String else { return nil }
            return AssistantMessageDiagnostic(type: type, timestamp: ($0["timestamp"] as? NSNumber)?.int64Value ?? 0,
                details: ($0["details"] as? [String: Any] ?? [:]).mapValues(AnyCodable.init),
                error: ($0["error"] as? [String: Any]).flatMap { info in
                    guard let message = info["message"] as? String else { return nil }
                    let code: DiagnosticErrorCode?
                    if let value = info["code"] as? String {
                        code = .string(value)
                    } else if let value = info["code"] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() {
                        code = .number(value.doubleValue)
                    } else {
                        code = nil
                    }
                    return DiagnosticErrorInfo(name: info["name"] as? String, message: message,
                        stack: info["stack"] as? String, code: code)
                })
        },
        providerThinkingLevel: dict["providerThinkingLevel"] as? String,
        thinkingLevel: (dict["thinkingLevel"] as? String).flatMap(ModelThinkingLevel.init(rawValue:)),
        endTurn: jsonBoolean(dict["endTurn"]),
        durationMs: durationMillisecondsFromJSON(dict["durationMs"])
    )
    if let value = dict["providerContent"], !(value is NSNull) { message.providerContent = AnyCodable(value) }
    if let value = dict["deferred"] as? [String: Any], let provider = value["provider"] as? String,
       let modelId = value["modelId"] as? String, let api = value["api"] as? String, let id = value["id"] as? String {
        message.deferred = DeferredHandle(provider: provider, modelId: modelId, api: api, id: id,
            expiresAt: (value["expiresAt"] as? NSNumber)?.int64Value, pollAfterMs: value["pollAfterMs"] as? Int,
            data: value["data"].map(AnyCodable.init))
    }
    return message
}

public func nestedToolCallsToJSONObject(_ nested: NestedToolCalls) -> [String: Any] {
    ["complete": nested.complete, "calls": nested.calls.map { call in
        var value: [String: Any] = ["id": call.id, "name": call.name, "status": call.status.rawValue]
        if let arguments = call.arguments { value["arguments"] = arguments.mapValues(\.value) }
        if let bytes = call.argumentsBytes { value["argumentsBytes"] = bytes }
        if let duration = call.durationMs { value["durationMs"] = duration }
        if let error = call.error { value["error"] = error }
        return value
    }]
}

public func nestedToolCallsFromJSONObject(_ object: [String: Any]) -> NestedToolCalls? {
    nestedToolCallsFromJSONObject(object, ordered: nil)
}

public func nestedToolCallsFromJSONObject(_ object: [String: Any], ordered: OrderedJSON?) -> NestedToolCalls? {
    guard let complete = jsonBoolean(object["complete"]),
          let rawCalls = object["calls"] as? [[String: Any]] else { return nil }
    var calls: [NestedToolCallRecord] = []
    for (index, raw) in rawCalls.enumerated() {
        guard let id = raw["id"] as? String,
              let name = raw["name"] as? String,
              let statusText = raw["status"] as? String,
              let status = NestedToolCallStatus(rawValue: statusText) else { return nil }
        calls.append(NestedToolCallRecord(
            id: id, name: name,
            arguments: (raw["arguments"] as? [String: Any])?.mapValues(AnyCodable.init),
            argumentsBytes: raw["argumentsBytes"] as? Int,
            status: status, durationMs: (raw["durationMs"] as? NSNumber)?.doubleValue,
            error: raw["error"] as? String,
            argumentsJSON: ordered?["calls"]?[index]?["arguments"].map(javascriptPropertyOrder)
        ))
    }
    return NestedToolCalls(calls: calls, complete: complete)
}

/// Text codecs replace only typed argument objects. Dictionary codecs have no key order.
public func contentBlockToOrderedJSON(_ block: ContentBlock) -> OrderedJSON {
    var value = OrderedJSON.fromFoundation(contentBlockToJSONObject(block))
    if case .toolCall(let call) = block {
        value = replacingJSONMembers(value, with: ["arguments": toolArgumentsToOrderedJSON(call.arguments, argumentsJSON: call.argumentsJSON)])
    }
    return value
}

public func assistantMessageToOrderedJSON(_ message: AssistantMessage) -> OrderedJSON {
    var object = assistantMessageToJSONObject(message)
    object.removeValue(forKey: "durationMs")
    let base = replacingJSONMembers(OrderedJSON.fromFoundation(object),
                                    with: ["content": .array(message.content.map(contentBlockToOrderedJSON))])
    guard let durationMs = message.durationMs, case .object(var members) = base else { return base }
    members.append(("durationMs", .number(String(durationMs))))
    return .object(members)
}

public func nestedToolCallsToOrderedJSON(_ nested: NestedToolCalls) -> OrderedJSON {
    let base = OrderedJSON.fromFoundation(nestedToolCallsToJSONObject(nested))
    let calls = nested.calls.enumerated().map { index, call in
        let value = base["calls"]![index]!
        guard let arguments = call.arguments else { return value }
        return replacingJSONMembers(value, with: ["arguments": toolArgumentsToOrderedJSON(arguments, argumentsJSON: call.argumentsJSON)])
    }
    return replacingJSONMembers(base, with: ["calls": .array(calls)])
}
