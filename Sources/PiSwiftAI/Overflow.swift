import Foundation

private let overflowPatterns: [NSRegularExpression] = [
    try! NSRegularExpression(pattern: "prompt (is )?too long", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "prompt exceeds max length", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "input is too long for requested model", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "exceeds the context window", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "context window exceeded", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "input is too long", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "input token count.*exceeds the maximum", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "maximum prompt length is \\d+", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "reduce the length of the messages", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "maximum context length is \\d+ tokens", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "exceeds the limit of \\d+", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "exceeds the available context size", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "greater than the context length", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "context window exceeds limit", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "exceeded model token limit", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "context[_ ]length[_ ]exceeded", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "too many tokens", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "token limit exceeded", options: [.caseInsensitive]),
    // HTTP 413 is a request-size overflow. Match the status only at the start.
    try! NSRegularExpression(pattern: "^(?:[\\w -]+ API error \\(413\\):|413(?:\\s|:|$))", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "model_context_window_exceeded", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "too large for model with \\d+ maximum context length", options: [.caseInsensitive]),
    // Match the complete Anthropic error code, not a longer plugin identifier.
    try! NSRegularExpression(pattern: "(?<![a-z0-9_])request_too_large(?![a-z0-9_])", options: [.caseInsensitive]),
    // OpenCode Go returns HTTP 400 when the decoded request body exceeds its byte limit.
    try! NSRegularExpression(pattern: "decoded body exceeds [0-9]+ bytes", options: [.caseInsensitive]),
    // v0.63.1: Ollama explicit overflow when prompt exceeds max context length.
    try! NSRegularExpression(pattern: "prompt too long; exceeded max context length", options: [.caseInsensitive]),
    // DS4: "Prompt has X tokens, but the configured context size is Y tokens".
    try! NSRegularExpression(pattern: "prompt has [\\d,]+ tokens?, but the configured context size is [\\d,]+ tokens?", options: [.caseInsensitive]),
]

/// v0.65.0: error patterns that LOOK like overflow on a casual regex match (e.g.,
/// AWS Bedrock prefixes "Throttling error: Too many tokens...") but are actually transient
/// failures. Without this exclusion, retry/compaction logic incorrectly treats rate-limit
/// errors as context overflow and gives up instead of backing off.
private let nonOverflowPatterns: [NSRegularExpression] = [
    // AWS Bedrock human-readable error prefixes from formatBedrockError().
    try! NSRegularExpression(pattern: "^(Throttling error|Service unavailable):", options: [.caseInsensitive]),
    // Generic rate limiting (e.g., upstream provider returning a 429 wrapped).
    try! NSRegularExpression(pattern: "rate limit", options: [.caseInsensitive]),
    try! NSRegularExpression(pattern: "too many requests", options: [.caseInsensitive]),
]

public func isContextOverflow(_ message: AssistantMessage, contextWindow: Int? = nil) -> Bool {
    if message.stopReason == .error, let errorMessage = message.errorMessage {
        let range = NSRange(errorMessage.startIndex..., in: errorMessage)

        // v0.65.0: bail out of overflow detection when the error matches a known non-overflow
        // pattern (rate-limit, throttling). Otherwise the generic "too many tokens" wording
        // would false-positive and trigger compaction instead of a retry.
        for pattern in nonOverflowPatterns {
            if pattern.firstMatch(in: errorMessage, options: [], range: range) != nil {
                return false
            }
        }

        for pattern in overflowPatterns {
            if pattern.firstMatch(in: errorMessage, options: [], range: range) != nil {
                return true
            }
        }

        if message.provider == "cerebras", let codeMatch = try? NSRegularExpression(pattern: "^4(00|13)\\s*(status code)?\\s*\\(no body\\)", options: [.caseInsensitive]) {
            if codeMatch.firstMatch(in: errorMessage, options: [], range: range) != nil {
                return true
            }
        }
    }

    if let contextWindow, message.stopReason == .stop {
        let inputTokens = message.usage.input + message.usage.cacheRead
        if inputTokens > contextWindow {
            return true
        }
    }

    return false
}

/// Returns true when a length stop ended below the output limit that the caller requested.
/// Callers can use this hook for one bounded recovery attempt.
public func isRecoverableLength(_ message: AssistantMessage, desiredMaxOutput: Int) -> Bool {
    message.stopReason == .length && desiredMaxOutput > 0 && message.usage.output < desiredMaxOutput
}

public func getOverflowPatterns() -> [NSRegularExpression] {
    overflowPatterns
}
