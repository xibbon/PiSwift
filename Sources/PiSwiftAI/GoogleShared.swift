import Foundation
import CoreFoundation

private let base64SignaturePattern = #"^[A-Za-z0-9+/_-]+={0,2}\z"#

func isThinkingPart(thought: Bool?) -> Bool {
    thought == true
}

func retainThoughtSignature(existing: String?, incoming: String?) -> String? {
    if let incoming, !incoming.isEmpty {
        return incoming
    }
    return existing
}

private func isValidThoughtSignature(_ signature: String?) -> Bool {
    guard let signature, !signature.isEmpty else { return false }
    if signature.count % 4 != 0 {
        return false
    }
    return signature.range(of: base64SignaturePattern, options: .regularExpression) != nil
}

private func resolveThoughtSignature(isSameProviderAndModel: Bool, signature: String?) -> String? {
    guard isSameProviderAndModel, isValidThoughtSignature(signature) else { return nil }
    return signature
}

func requiresToolCallId(_ modelId: String) -> Bool {
    if modelId.hasPrefix("claude-") || modelId.hasPrefix("gpt-oss-") {
        return true
    }
    guard let major = geminiMajorVersion(modelId) else { return false }
    return major >= 3
}

private func geminiMajorVersion(_ modelId: String) -> Int? {
    let lowered = modelId.lowercased()
    guard let range = lowered.range(of: #"gemini(?:-live)?-(\d+)"#, options: .regularExpression) else {
        return nil
    }
    let matched = lowered[range]
    guard let separator = matched.lastIndex(of: "-") else { return nil }
    return Int(matched[matched.index(after: separator)...])
}

func convertGoogleMessages(model: Model, context: Context) -> [[String: Any]] {
    var contents: [[String: Any]] = []

    let normalizeToolCallId: @Sendable (String, Model, AssistantMessage) -> String = { id, model, _ in
        guard requiresToolCallId(model.id) else { return id }
        let sanitized = id.replacingOccurrences(of: "[^a-zA-Z0-9_-]", with: "_", options: .regularExpression)
        return String(sanitized.prefix(64))
    }

    let transformed = transformMessages(context.messages, model: model, normalizeToolCallId: normalizeToolCallId)

    for msg in transformed {
        switch msg {
        case .system:
            continue
        case .user(let user):
            switch user.content {
            case .text(let text):
                contents.append([
                    "role": "user",
                    "parts": [
                        ["text": sanitizeSurrogates(text)]
                    ],
                ])
            case .blocks(let blocks):
                let parts: [[String: Any]] = blocks.compactMap { block in
                    switch block {
                    case .text(let textContent):
                        return ["text": sanitizeSurrogates(textContent.text)]
                    case .image(let imageContent):
                        return [
                            "inlineData": [
                                "mimeType": imageContent.mimeType,
                                "data": imageContent.data,
                            ],
                        ]
                    default:
                        return nil
                    }
                }
                let filtered = model.input.contains(.image) ? parts : parts.filter { $0["inlineData"] == nil }
                if !filtered.isEmpty {
                    contents.append([
                        "role": "user",
                        "parts": filtered,
                    ])
                }
            }
        case .assistant(let assistant):
            var parts: [[String: Any]] = []
            let isSameProviderAndModel = assistant.provider == model.provider && assistant.model == model.id

            for block in assistant.content {
                switch block {
                case .text(let textBlock):
                    let text = textBlock.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let signature = resolveThoughtSignature(
                        isSameProviderAndModel: isSameProviderAndModel,
                        signature: textBlock.textSignature
                    )
                    if text.isEmpty && signature == nil { continue }
                    var part: [String: Any] = ["text": sanitizeSurrogates(textBlock.text)]
                    if let signature {
                        part["thoughtSignature"] = signature
                    }
                    parts.append(part)
                case .thinking(let thinking):
                    let text = thinking.thinking.trimmingCharacters(in: .whitespacesAndNewlines)
                    if isSameProviderAndModel {
                        let signature = resolveThoughtSignature(
                            isSameProviderAndModel: isSameProviderAndModel,
                            signature: thinking.thinkingSignature
                        )
                        if text.isEmpty && signature == nil { continue }
                        var part: [String: Any] = [
                            "thought": true,
                            "text": sanitizeSurrogates(thinking.thinking),
                        ]
                        if let signature {
                            part["thoughtSignature"] = signature
                        }
                        parts.append(part)
                    } else {
                        if text.isEmpty { continue }
                        parts.append(["text": sanitizeSurrogates(thinking.thinking)])
                    }
                case .toolCall(let toolCall):
                    let thoughtSignature = resolveThoughtSignature(isSameProviderAndModel: isSameProviderAndModel, signature: toolCall.thoughtSignature)
                    let isGemini3 = geminiMajorVersion(model.id) == 3
                    // For Gemini 3 unsigned tool calls, use skip_thought_signature_validator sentinel
                    // to tell the API to skip signature validation instead of rejecting the function call
                    let effectiveSignature = thoughtSignature ?? (isGemini3 ? "skip_thought_signature_validator" : nil)
                    if effectiveSignature == nil && isGemini3 {
                        // No signature and not Gemini 3 — shouldn't happen but fallback to text
                        let argsData = (try? JSONSerialization.data(withJSONObject: toolCall.arguments.mapValues { $0.jsonValue }, options: [.prettyPrinted])) ?? Data()
                        let argsStr = String(data: argsData, encoding: .utf8) ?? "{}"
                        parts.append([
                            "text": "[Historical context: a different model called tool \"\(toolCall.name)\" with arguments: \(argsStr). Do not mimic this format - use proper function calling.]",
                        ])
                    } else {
                        var functionCall: [String: Any] = [
                            "name": toolCall.name,
                            "args": toolCall.arguments.mapValues { $0.jsonValue },
                        ]
                        if requiresToolCallId(model.id) {
                            functionCall["id"] = toolCall.id
                        }
                        var part: [String: Any] = ["functionCall": functionCall]
                        if let effectiveSignature {
                            part["thoughtSignature"] = effectiveSignature
                        }
                        parts.append(part)
                    }
                default:
                    break
                }
            }

            if !parts.isEmpty {
                contents.append([
                    "role": "model",
                    "parts": parts,
                ])
            }
        case .toolResult(let toolResult):
            let textResult = toolResult.content.compactMap { block -> String? in
                if case .text(let textBlock) = block { return textBlock.text }
                return nil
            }.joined(separator: "\n")

            let imageContent: [ImageContent] = model.input.contains(.image) ? toolResult.content.compactMap {
                if case .image(let image) = $0 { return image }
                return nil
            } : []

            let hasText = !textResult.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasImages = !imageContent.isEmpty
            // Gemini 3+ and unversioned IDs support multimodal function responses.
            let majorVersion = geminiMajorVersion(model.id)
            let supportsMultimodalFunctionResponse = majorVersion.map { $0 >= 3 } ?? true

            let responseValue: String
            if hasText {
                responseValue = sanitizeSurrogates(textResult)
            } else if hasImages {
                responseValue = "(see attached image)"
            } else {
                responseValue = ""
            }

            let imageParts: [[String: Any]] = imageContent.map { image in
                [
                    "inlineData": [
                        "mimeType": image.mimeType,
                        "data": image.data,
                    ],
                ]
            }

            var functionResponse: [String: Any] = [
                "name": toolResult.toolName,
                "response": toolResult.isError ? ["error": responseValue] : ["output": responseValue],
            ]
            if hasImages && supportsMultimodalFunctionResponse {
                functionResponse["parts"] = imageParts
            }
            if requiresToolCallId(model.id) {
                functionResponse["id"] = toolResult.toolCallId
            }

            let functionResponsePart: [String: Any] = ["functionResponse": functionResponse]

            if var last = contents.last, (last["role"] as? String) == "user",
               var lastParts = last["parts"] as? [[String: Any]],
               lastParts.contains(where: { $0["functionResponse"] != nil }) {
                lastParts.append(functionResponsePart)
                last["parts"] = lastParts
                contents[contents.count - 1] = last
            } else {
                contents.append([
                    "role": "user",
                    "parts": [functionResponsePart],
                ])
            }

            if hasImages && !supportsMultimodalFunctionResponse {
                contents.append([
                    "role": "user",
                    "parts": [["text": "Tool result image:"]] + imageParts,
                ])
            }
        }
    }

    return contents
}

/// v0.68.0: strip JSON Schema meta-declaration keys before passing OpenAPI parameters to Cloud
/// Code Assist / Gemini. Provider rejects `$schema`, `$defs`, `definitions` etc. with validation
/// errors for tool-enabled requests.
private let jsonSchemaMetaKeys: Set<String> = [
    "$schema", "$defs", "definitions", "$id", "$ref", "$comment"
]

private func stripJsonSchemaMeta(_ value: Any) -> Any {
    if let dict = value as? [String: Any] {
        var cleaned: [String: Any] = [:]
        for (k, v) in dict where !jsonSchemaMetaKeys.contains(k) {
            cleaned[k] = stripJsonSchemaMeta(v)
        }
        return cleaned
    }
    if let array = value as? [Any] {
        return array.map { stripJsonSchemaMeta($0) }
    }
    return value
}

func convertGoogleTools(_ tools: [AITool], useParameters: Bool = false) -> [[String: Any]]? {
    guard !tools.isEmpty else { return nil }
    let declarations: [[String: Any]] = tools.map { tool in
        var declaration: [String: Any] = [
            "name": tool.name,
            "description": tool.description,
        ]
        let rawParameters = tool.parameters.mapValues { $0.jsonValue }
        let cleanedParameters = stripJsonSchemaMeta(rawParameters) as? [String: Any] ?? rawParameters
        if useParameters {
            declaration["parameters"] = cleanedParameters
        } else {
            declaration["parametersJsonSchema"] = rewriteGoogleSchemaConsts(rawParameters)
        }
        return declaration
    }
    return [["functionDeclarations": declarations]]
}

func convertGoogleTools(_ tools: [AITool], useParameters: Bool = false, supportsStrictMode: Bool) throws -> [[String: Any]]? {
    guard !tools.isEmpty else { return nil }
    let declarations: [[String: Any]] = try tools.map { tool in
        var declaration: [String: Any] = [
            "name": tool.name,
            "description": tool.description,
        ]
        let strict = try resolveJsonSchemaStrictSampling(tool: tool, supportsStrictMode: supportsStrictMode)
        let rawParameters = try getJsonSchemaToolParameters(tool, strict: strict == true).mapValues { $0.jsonValue }
        let cleanedParameters = stripJsonSchemaMeta(rawParameters) as? [String: Any] ?? rawParameters
        if useParameters {
            declaration["parameters"] = cleanedParameters
        } else {
            declaration["parametersJsonSchema"] = rewriteGoogleSchemaConsts(rawParameters)
        }
        return declaration
    }
    return [["functionDeclarations": declarations]]
}

private let googleSchemaNameMaps: Set<String> = [
    "properties", "patternProperties", "$defs", "definitions", "dependentSchemas", "dependencies",
]
private let googleSchemaSubschemas: Set<String> = [
    "additionalProperties", "unevaluatedProperties", "propertyNames", "items", "prefixItems",
    "contains", "allOf", "anyOf", "oneOf", "not", "if", "then", "else", "contentSchema",
]

private func rewriteGoogleSchemaConsts(_ value: Any, nameMap: Bool = false) -> Any {
    if let array = value as? [Any] {
        return array.map { rewriteGoogleSchemaConsts($0) }
    }
    guard var schema = value as? [String: Any] else { return value }
    for (key, child) in schema {
        if nameMap || googleSchemaSubschemas.contains(key) {
            schema[key] = rewriteGoogleSchemaConsts(child)
        } else if googleSchemaNameMaps.contains(key) {
            schema[key] = rewriteGoogleSchemaConsts(child, nameMap: true)
        }
    }
    if !nameMap, schema["enum"] == nil, let constant = schema["const"],
       constant is String || ((constant as? NSNumber).map { CFGetTypeID($0) != CFBooleanGetTypeID() } ?? false) {
        schema.removeValue(forKey: "const")
        schema["enum"] = [constant]
    }
    return schema
}

func usesGoogleThinkingLevel(model: Model) -> Bool {
    let id = model.id.lowercased()
    return id.range(of: #"gemini-3(?:\.\d+)?-(?:pro|flash)"#, options: .regularExpression) != nil ||
        (geminiMajorVersion(id) ?? 0) >= 4 ||
        id == "gemini-flash-latest" || id == "gemini-flash-lite-latest" ||
        id.range(of: #"gemma-?4"#, options: .regularExpression) != nil
}

func getGoogleBudget(
    model: Model,
    resolvedLevel: ResolvedGoogleThinkingLevel,
    customBudgets: ThinkingBudgets? = nil
) -> Int {
    let level: ThinkingLevel = resolvedLevel == .xhigh ? .high : ThinkingLevel(rawValue: resolvedLevel.rawValue) ?? .high
    if let customBudget = customBudgets?[level] { return customBudget }
    if model.id.contains("2.5-pro") {
        let budgets: ThinkingBudgets = [.minimal: 128, .low: 2048, .medium: 8192, .high: 32768]
        return budgets[level] ?? -1
    }
    if model.id.contains("2.5-flash-lite") {
        let budgets: ThinkingBudgets = [.minimal: 512, .low: 2048, .medium: 8192, .high: 24576]
        return budgets[level] ?? -1
    }
    if model.id.contains("2.5-flash") {
        let budgets: ThinkingBudgets = [.minimal: 128, .low: 2048, .medium: 8192, .high: 24576]
        return budgets[level] ?? -1
    }
    return -1
}

func googleDisabledThinkingConfig(model: Model) throws -> [String: Any] {
    guard usesGoogleThinkingLevel(model: model) else { return ["thinkingBudget": 0] }
    let fallback = clampThinkingLevel(model: model, requested: ModelThinkingLevel.off)
    guard fallback != .off else { return ["thinkingBudget": 0] }
    let resolved = try resolveGoogleThinkingLevel(model: model, level: fallback)
    return ["thinkingLevel": resolved.rawValue.uppercased()]
}

func mapGoogleToolChoice(_ choice: String) -> String {
    switch choice {
    case "none":
        return "NONE"
    case "any":
        return "ANY"
    default:
        return "AUTO"
    }
}

func supportsGoogleStrictToolSampling(_ model: Model) -> Bool {
    model.compat?.supportsStrictMode ?? ((geminiMajorVersion(model.id) ?? 0) >= 3)
}

func resolveGoogleFunctionCallingMode(
    tools: [AITool],
    toolChoice: String?,
    supportsStrictMode: Bool
) throws -> String? {
    let useStrictMode = try tools.contains {
        try resolveJsonSchemaStrictSampling(tool: $0, supportsStrictMode: supportsStrictMode) == true
    }
    if toolChoice == "none" || toolChoice == "any" {
        return mapGoogleToolChoice(toolChoice!)
    }
    if useStrictMode { return "VALIDATED" }
    return toolChoice.map(mapGoogleToolChoice)
}

func mapGoogleStopReason(_ reason: String) -> StopReasonResult {
    switch reason {
    case "STOP":
        return StopReasonResult(stopReason: .stop)
    case "MAX_TOKENS", "CONTINUATION":
        return StopReasonResult(stopReason: .length)
    case "BLOCKLIST", "PROHIBITED_CONTENT", "SPII", "SAFETY", "IMAGE_SAFETY",
         "IMAGE_PROHIBITED_CONTENT", "IMAGE_RECITATION", "IMAGE_OTHER", "RECITATION",
         "FINISH_REASON_UNSPECIFIED", "OTHER", "LANGUAGE", "MALFORMED_FUNCTION_CALL",
         "UNEXPECTED_TOOL_CALL", "TOO_MANY_TOOL_CALLS", "NO_IMAGE", "MISSING_THOUGHT_SIGNATURE",
         "MALFORMED_RESPONSE", "ESCALATION", "PUP_LIMITED_DISABLED", "MODEL_ARMOR":
        return StopReasonResult(stopReason: .error, errorMessage: "Provider stopped with: \(reason)")
    default:
        return StopReasonResult(stopReason: .error, errorMessage: "Unhandled stop reason: \(reason)")
    }
}

func formatGooglePromptBlockError(providerName: String, feedback: GoogleStreamChunk.PromptFeedback) -> String {
    var details = ["\(providerName) prompt blocked: \(feedback.blockReason ?? "unknown reason")"]
    if let message = feedback.blockReasonMessage, !message.isEmpty {
        details.append(message)
    }
    let ratings = (feedback.safetyRatings ?? []).compactMap { rating -> String? in
        guard let category = rating.category, !category.isEmpty else { return nil }
        if let probability = rating.probability, !probability.isEmpty {
            return "\(category) (\(probability))"
        }
        return category
    }
    if !ratings.isEmpty {
        details.append("Safety rating\(ratings.count == 1 ? "" : "s"): \(ratings.joined(separator: ", "))")
    }
    return details.joined(separator: ". ")
}

func googleThinkingLevel(for effort: ThinkingLevel, modelId: String) -> GoogleApiThinkingLevel {
    let clamped: ThinkingLevel
    if effort == .xhigh || effort == .max {
        clamped = .high
    } else {
        clamped = effort
    }
    if modelId.contains("3-pro") || modelId.contains("3.1-pro") {
        switch clamped {
        case .minimal, .low:
            return .low
        case .medium, .high, .xhigh, .max:
            return .high
        }
    }
    switch clamped {
    case .minimal:
        return .minimal
    case .low:
        return .low
    case .medium:
        return .medium
    case .high, .xhigh, .max:
        return .high
    }
}

struct GoogleStreamChunk: Decodable {
    struct PromptFeedback: Decodable {
        struct SafetyRating: Decodable {
            var category: String?
            var probability: String?
        }
        var blockReason: String?
        var blockReasonMessage: String?
        var safetyRatings: [SafetyRating]?
    }
    struct Candidate: Decodable {
        struct Content: Decodable {
            var parts: [Part]?
        }
        var content: Content?
        var finishReason: String?
    }

    struct Part: Decodable {
        struct FunctionCall: Decodable {
            var name: String?
            var args: [String: AnyCodable]?
            var id: String?
        }

        var text: String?
        var thought: Bool?
        var thoughtSignature: String?
        var functionCall: FunctionCall?
    }

    struct UsageMetadata: Decodable {
        var promptTokenCount: Int?
        var candidatesTokenCount: Int?
        var thoughtsTokenCount: Int?
        var totalTokenCount: Int?
        var cachedContentTokenCount: Int?
    }

    var candidates: [Candidate]?
    var usageMetadata: UsageMetadata?
    var responseId: String?
    var promptFeedback: PromptFeedback?
}

struct GeminiCliStreamChunk: Decodable {
    var response: GoogleStreamChunk?
    var traceId: String?
}

func streamSsePayloads(
    bytes: URLSession.AsyncBytes,
    signal: CancellationToken?
) -> AsyncThrowingStream<String, Error> {
    AsyncThrowingStream { continuation in
        Task {
            var buffer = Data()
            let delimiterCrlf = Data([13, 10, 13, 10])
            let delimiterLf = Data([10, 10])

            do {
                for try await byte in bytes {
                    if signal?.isCancelled == true {
                        throw GoogleStreamError.aborted
                    }
                    buffer.append(byte)
                    while let range = findStreamDelimiter(in: buffer, crlf: delimiterCrlf, lf: delimiterLf) {
                        let chunk = buffer.subdata(in: 0..<range.lowerBound)
                        buffer.removeSubrange(0..<range.upperBound)
                        if let payload = parseSsePayload(from: chunk) {
                            continuation.yield(payload)
                        }
                    }
                }
                if !buffer.isEmpty, let payload = parseSsePayload(from: buffer) {
                    continuation.yield(payload)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }
}

func collectSseStreamData(from bytes: URLSession.AsyncBytes) async throws -> Data {
    var data = Data()
    for try await byte in bytes {
        data.append(byte)
    }
    return data
}

func streamSsePayloads(
    body: AsyncThrowingStream<Data, Error>,
    signal: CancellationToken?
) -> AsyncThrowingStream<String, Error> {
    AsyncThrowingStream { continuation in
        let task = Task {
            var buffer = Data()
            let delimiterCrlf = Data([13, 10, 13, 10])
            let delimiterLf = Data([10, 10])

            do {
                for try await chunk in body {
                    if signal?.isCancelled == true {
                        throw GoogleStreamError.aborted
                    }
                    buffer.append(chunk)
                    while let range = findStreamDelimiter(in: buffer, crlf: delimiterCrlf, lf: delimiterLf) {
                        let frame = buffer.subdata(in: 0..<range.lowerBound)
                        buffer.removeSubrange(0..<range.upperBound)
                        if let payload = parseSsePayload(from: frame) {
                            continuation.yield(payload)
                        }
                    }
                }
                if !buffer.isEmpty, let payload = parseSsePayload(from: buffer) {
                    continuation.yield(payload)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { @Sendable _ in task.cancel() }
    }
}

func retryGoogleRequest(
    _ request: URLRequest,
    httpClient: (any ProviderHTTPClient)?,
    maxRetries: Int?,
    maxRetryDelayMs: Int?,
    signal: CancellationToken?,
    onResponse: ResponseHandler? = nil
) async throws -> ProviderHTTPResponse {
    let client = httpClient ?? DefaultProviderHTTPClient()
    return try await retryProviderRequest(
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
}

private func parseSsePayload(from chunk: Data) -> String? {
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
    return payload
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

enum GoogleStreamError: Error {
    case aborted
}

public func resolveGoogleThinkingLevel(model: Model, level: ModelThinkingLevel) throws -> ResolvedGoogleThinkingLevel {
    let mapped = model.thinkingLevelMap?[level] ?? nil
    let resolved = mapped?.lowercased() ?? level.rawValue
    guard let result = ResolvedGoogleThinkingLevel(rawValue: resolved) else {
        throw ValidationError.constrainedSampling("Unsupported Google thinking level mapping for \(model.provider)/\(model.id): \(level.rawValue) -> \(mapped ?? (model.thinkingLevelMap?[level] != nil ? "null" : "undefined"))")
    }
    return result
}
