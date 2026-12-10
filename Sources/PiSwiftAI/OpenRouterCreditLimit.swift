import Foundation
import SwiftAnthropic

struct OpenRouterCreditLimitFallback: Sendable, Equatable {
    let requestedMaxTokens: Int?
    let affordableMaxTokens: Int
    let message: String
}

/// Parses OpenRouter HTTP 402 credit/max_tokens rejections such as:
/// "This request requires more credits, or fewer max_tokens. You requested up to 128000 tokens, but can only afford 2188."
/// Returns `nil` for non-OpenRouter models, non-402 errors, or budgets that cannot reduce the request ceiling.
func parseOpenRouterCreditLimitError(
    _ error: Error,
    model: Model,
    currentMaxTokens: Int?,
    minimumAffordableTokens: Int = 1
) -> OpenRouterCreditLimitFallback? {
    guard isOpenRouterModel(provider: model.provider, baseUrl: model.baseUrl) else {
        return nil
    }
    guard let rawBody = openRouter402ErrorBody(error) else {
        return nil
    }
    let message = extractOpenRouterErrorMessage(from: rawBody)
    guard let parsed = parseOpenRouterAffordableTokens(in: message) else {
        return nil
    }
    guard parsed.affordable >= max(1, minimumAffordableTokens) else {
        return nil
    }
    if let currentMaxTokens, currentMaxTokens > 0, parsed.affordable >= currentMaxTokens {
        return nil
    }
    return OpenRouterCreditLimitFallback(
        requestedMaxTokens: parsed.requested,
        affordableMaxTokens: parsed.affordable,
        message: message
    )
}

func openRouterCreditLimitDiagnostic(
    requestedMaxTokens: Int,
    fallback: OpenRouterCreditLimitFallback
) -> AssistantMessageDiagnostic {
    AssistantMessageDiagnostic(
        type: "openrouter_credit_limit_fallback",
        details: [
            "requestedMaxTokens": AnyCodable(fallback.requestedMaxTokens ?? requestedMaxTokens),
            "affordableMaxTokens": AnyCodable(fallback.affordableMaxTokens),
            "appliedMaxTokens": AnyCodable(fallback.affordableMaxTokens),
        ],
        error: DiagnosticErrorInfo(message: fallback.message)
    )
}

/// Clamps Anthropic `max_tokens` (and explicit thinking budget when active) to fit OpenRouter's affordable limit.
func applyOpenRouterCreditLimitToAnthropicOptions(
    _ options: inout AnthropicOptions,
    model: Model,
    affordableMaxTokens: Int
) {
    options.maxTokens = affordableMaxTokens
    guard options.thinkingEnabled == true,
          model.reasoning,
          model.compat?.forceAdaptiveThinking != true else {
        return
    }
    let minimumThinkingBudget = 1_024
    if affordableMaxTokens >= minimumThinkingBudget + minimumAnswerTokens {
        let currentBudget = options.thinkingBudgetTokens ?? minimumThinkingBudget
        options.thinkingBudgetTokens = max(
            minimumThinkingBudget,
            min(currentBudget, affordableMaxTokens - minimumAnswerTokens)
        )
    } else {
        options.thinkingEnabled = false
        options.thinkingBudgetTokens = nil
    }
}

private func openRouter402ErrorBody(_ error: Error) -> String? {
    if case StreamError.providerRequest(let statusCode, _, let body) = error {
        guard statusCode == 402 else { return nil }
        return body
    }
    if let apiError = error as? APIError,
       case .responseUnsuccessful(let description) = apiError {
        let lower = description.lowercased()
        guard lower.contains("402") || lower.contains("payment_required") || lower.contains("billing_error") else {
            return nil
        }
        return description
    }
    return nil
}

private func extractOpenRouterErrorMessage(from body: String) -> String {
    let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
    if let data = trimmed.data(using: .utf8),
       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        if let errorObj = json["error"] as? [String: Any],
           let message = errorObj["message"] as? String,
           !message.isEmpty {
            return message
        }
        if let message = json["message"] as? String, !message.isEmpty {
            return message
        }
    }
    return trimmed
}

private func parseOpenRouterAffordableTokens(in message: String) -> (requested: Int?, affordable: Int)? {
    let primaryPattern = #"requested\s+up\s+to\s+([0-9][0-9,]*)\s+tokens.*?can\s+only\s+afford\s+([0-9][0-9,]*)"#
    if let match = firstRegexCaptures(pattern: primaryPattern, in: message),
       match.count == 2,
       let affordable = parseFormattedPositiveInt(match[1]) {
        return (requested: parseFormattedPositiveInt(match[0]), affordable: affordable)
    }

    let lower = message.lowercased()
    guard lower.contains("max_tokens") || lower.contains("max_completion_tokens") || lower.contains("credits") else {
        return nil
    }
    let fallbackPattern = #"can\s+only\s+afford\s+([0-9][0-9,]*)"#
    if let match = firstRegexCaptures(pattern: fallbackPattern, in: message),
       match.count == 1,
       let affordable = parseFormattedPositiveInt(match[0]) {
        return (requested: nil, affordable: affordable)
    }
    return nil
}

private func firstRegexCaptures(pattern: String, in text: String) -> [String]? {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
        return nil
    }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    guard let match = regex.firstMatch(in: text, options: [], range: range) else {
        return nil
    }
    var captures: [String] = []
    for index in 1..<match.numberOfRanges {
        let captureRange = match.range(at: index)
        guard captureRange.location != NSNotFound,
              let swiftRange = Range(captureRange, in: text) else {
            return nil
        }
        captures.append(String(text[swiftRange]))
    }
    return captures
}

private func parseFormattedPositiveInt(_ raw: String) -> Int? {
    let digits = raw.replacingOccurrences(of: ",", with: "")
    guard let value = Int(digits), value > 0 else { return nil }
    return value
}
