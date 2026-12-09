import Foundation
import CoreFoundation

// The three wire fields are ordered by preference. A stored field signature is
// the field name itself, as in earlier sessions.
let openAICompletionsReasoningFields = ["reasoning_content", "reasoning", "reasoning_text"]

enum CompletionsThinkingSignature: Sendable, Equatable {
    case field(String)
    case details([[String: AnyCodable]])
    case opaque(field: String?, value: String)
}

func decodeThinkingSignature(_ signature: String?) -> CompletionsThinkingSignature? {
    guard let signature, !signature.isEmpty else { return nil }
    if openAICompletionsReasoningFields.contains(signature) { return .field(signature) }
    guard let first = signature.first, first == "[" || first == "{",
          let data = signature.data(using: .utf8),
          let parsed = try? JSONSerialization.jsonObject(with: data) else { return nil }
    if first == "[" {
        guard let details = parsed as? [[String: Any]], !details.isEmpty,
              details.allSatisfy(isOpenAIReasoningDetail) else { return nil }
        return .details(details.map { $0.mapValues(AnyCodable.init) })
    }
    guard let object = parsed as? [String: Any],
          let opaque = object["reasoning_opaque"] as? String, !opaque.isEmpty else { return nil }
    if let field = object["field"] {
        guard let field = field as? String, openAICompletionsReasoningFields.contains(field) else { return nil }
        return .opaque(field: field, value: opaque)
    }
    return .opaque(field: nil, value: opaque)
}

func encodeThinkingSignature(_ signature: CompletionsThinkingSignature) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    switch signature {
    case .field(let field):
        return field
    case .details(let details):
        guard let data = try? encoder.encode(details), let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    case .opaque(let field, let value):
        // JSON.stringify omits an undefined field and writes field before reasoning_opaque.
        func jsonString(_ value: String) -> String {
            guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else { return "\"\"" }
            return text
        }
        if let field { return "{\"field\":\(jsonString(field)),\"reasoning_opaque\":\(jsonString(value))}" }
        return "{\"reasoning_opaque\":\(jsonString(value))}"
    }
}

private func isOpenAIReasoningDetail(_ detail: [String: Any]) -> Bool {
    if let id = detail["id"], !(id is NSNull), !(id is String) { return false }
    if let format = detail["format"], !(format is String) { return false }
    if let index = detail["index"] {
        guard let number = index as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
    }
    switch detail["type"] as? String {
    case "reasoning.summary": return detail["summary"] is String
    case "reasoning.encrypted": return detail["data"] is String
    case "reasoning.text":
        if let signature = detail["signature"], !(signature is NSNull), !(signature is String) { return false }
        return detail["text"] is String
    default: return false
    }
}

func parseOpenAIReasoningDetail(_ value: Any) -> [String: AnyCodable]? {
    guard var detail = value as? [String: Any] else { return nil }
    if detail["type"] as? String == "reasoning.text",
       detail["text"] == nil || detail["text"] is NSNull,
       let signature = detail["signature"] as? String, !signature.isEmpty {
        detail["text"] = ""
    }
    guard isOpenAIReasoningDetail(detail) else { return nil }
    return detail.mapValues(AnyCodable.init)
}

func appendOpenAIReasoningDetail(_ detail: [String: AnyCodable], to details: inout [[String: AnyCodable]]) {
    let type = detail["type"]?.value as? String
    let index = detail["index"]?.value as? NSNumber
    let lastIndex = details.last?["index"]?.value as? NSNumber
    if let last = details.indices.last, details[last]["type"]?.value as? String == type,
       index == nil || lastIndex == nil || index == lastIndex,
       type == "reasoning.text" || type == "reasoning.summary" {
        let field = type == "reasoning.text" ? "text" : "summary"
        details[last][field] = AnyCodable((details[last][field]?.value as? String ?? "") + (detail[field]?.value as? String ?? ""))
        if type == "reasoning.text", (details[last]["signature"]?.value as? String ?? "").isEmpty,
           let signature = detail["signature"]?.value as? String, !signature.isEmpty {
            details[last]["signature"] = AnyCodable(signature)
        }
        for key in ["id", "index"] where details[last][key] == nil || details[last][key]?.value is NSNull {
            details[last][key] = detail[key]
        }
        if (details[last]["format"]?.value as? String ?? "").isEmpty {
            details[last]["format"] = detail["format"]
        }
    } else {
        details.append(detail)
    }
}

func decodeLegacyToolCallReasoningDetail(_ signature: String?) -> [String: AnyCodable]? {
    guard let signature, signature.hasPrefix("{"), let data = signature.data(using: .utf8),
          let detail = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          isOpenAIReasoningDetail(detail), detail["type"] as? String == "reasoning.encrypted",
          let id = detail["id"] as? String, !id.isEmpty,
          let encrypted = detail["data"] as? String, !encrypted.isEmpty else { return nil }
    return detail.mapValues(AnyCodable.init)
}

func resolveReasoningReplay(thinkingBlocks: [ThinkingContent], toolCalls: [ToolCall]) -> CompletionsThinkingSignature? {
    let signatures = thinkingBlocks.map { decodeThinkingSignature($0.thinkingSignature) }
    if let details = signatures.compactMap({ signature -> CompletionsThinkingSignature? in
        if case .details = signature { return signature }; return nil
    }).first { return details }
    let legacy = toolCalls.compactMap { decodeLegacyToolCallReasoningDetail($0.thoughtSignature) }
    if !legacy.isEmpty { return .details(legacy) }
    if let opaque = signatures.reversed().compactMap({ signature -> CompletionsThinkingSignature? in
        if case .opaque = signature { return signature }; return nil
    }).first { return opaque }
    if let index = thinkingBlocks.firstIndex(where: { !trimJavaScriptWhitespace($0.thinking).isEmpty }),
       let signature = signatures[index], case .field = signature { return signature }
    return nil
}
