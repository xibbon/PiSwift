import Foundation

private let nonRetryableProviderLimitErrorPatterns = [
    // OpenCode Go/free-tier limits returned as 429 JSON error types by OpenCode's
    // Zen API. These are subscription/account limits, not transient throttles.
    "GoUsageLimitError",
    "FreeUsageLimitError",

    // OpenCode Go subscription-limit text asks users to enable available-balance
    // usage after rolling/weekly/monthly limits are reached.
    "Monthly usage limit reached",
    "available balance",

    // Generic quota/budget/billing exhaustion. `insufficient_quota` is OpenAI's
    // quota/billing error code; the other strings cover common gateway wording.
    "insufficient_quota",
    "out of budget",
    "quota exceeded",
    "billing",
    "subscription_sharing_usage_limit_exceeded",
    // A ChatGPT Business workspace admin must raise this limit.
    "subscription_sharing_workplace_individual_usage_limit_exceeded",
    #""code"\s*:\s*"?1308(?![0-9])"#,
    googleExplainedAllowancePattern,
    "Monthly Google AI Ultra allowance reached",
    "is not available on the Google AI Ultra plan",
]

private let retryableProviderErrorPatterns = [
    // Generic provider load, HTTP status, and server-side transient failures.
    "overloaded",
    "server_busy",
    "servers are currently busy",
    "currently experiencing high demand",
    "model is at capacity",
    "admission ceiling",
    "rate.?limit",
    "too many requests",
    "^throttling error:",
    "rate increased too quickly",
    // Do not match status codes inside request IDs or byte counts.
    "(?<![a-z0-9])(?:429|500|502|503|504|520|524|525)(?![a-z0-9])",
    "service.?(?:is.?)?(?:temporarily.?)?unavailable",
    "provider.?(?:is.?)?temporarily.?unavailable",
    "server.?error",
    "internal.?error",

    // Wrapper/provider text for transient upstream failures.
    "provider.?returned.?(?:an.?)?error",
    #""type"\s*:\s*"api_error""#,
    "returned an empty response",
    "stopped before completing the response",
    "exceeded request buffer limit while retrying upstream",
    "unable to forward upstream",
    "upstream.?request.?failed",
    "upstream_stream_read_error",
    "stream was interrupted",
    "http/?2 stream failed",
    "upstream.?sse.?stream.?failed",
    "provider finish_reason: error",
    "provider stopped with: error",
    "provider stopped with: malformed_response",

    // Network, proxy, and fetch transport failures.
    "network.?error",
    "connection.?error",
    "connection.?refused",
    "connection.?lost",
    "connection.?closed",
    "other side closed",
    "fetch failed",
    "request to \\S+ failed, reason:",
    "getaddrinfo",
    "(?<![a-z0-9_])(?:ECONNRESET|ECONNABORTED|ECONNREFUSED|ETIMEDOUT|EPIPE)(?![a-z0-9_])",
    "connection reset by peer",
    "ENOTFOUND",
    "EAI_AGAIN",
    "upstream.?connect",
    "reset before headers",
    "socket hang up",
    "socket connection was closed",
    // Foundation can surface POSIX ENOTCONN as "Socket is not connected".
    "socket is not connected",
    "enotconn",
    "timed? out",
    "timeout",
    "terminated",

    // WebSocket transports can report close/error text instead of HTTP/fetch text.
    "websocket.?closed",
    "websocket.?error",
    "websocket.?connection.?limit.?reached",

    // Premature stream endings from SDKs and transports.
    "ended without",
    "stream ended before message_stop",
    "stream ended before a terminal response event",
    "http2 request did not get a response",
    "stream disconnected before completion",
    "cut short after the reply had begun",
    "ended the response before it was complete",
    "connection to the provider was reset",
    "reported a failure while generating the response",
    // Node ERR_HTTP2_STREAM_CANCEL: the HTTP/2 session died before the request was
    // sent, e.g. after the Bedrock SDK's 5-minute session timeout (#10379).
    "pending stream has been canceled",
    "http/2 request did not get a response",

    // Provider-requested retry delay cap failures should flow through the outer
    // retry policy so callers can surface or abort the backoff.
    "retry delay",

    // Explicit retry guidance emitted mid-stream by providers.
    "you can retry your request",
    "try your request again",
    "please retry your request",
    "repeat the request later",

    // gRPC-based providers (for example NVIDIA NIM).
    "ResourceExhausted",
    "subscription_sharing_usage_unavailable",
    "subscription_sharing_user_unavailable",
]

private let retryableTransportErrorPatterns = [
    "getaddrinfo",
    "enotfound",
    "eai_again",
    "http2 request did not get a response",
    "http/2 request did not get a response",
    "resourceexhausted",
    "network connection was lost",
    "socket connection was closed",
    "socket is not connected",
    "enotconn",
    "connection reset",
    "timed out",
    "temporarily unavailable",
    "you can retry your request",
    "try your request again",
    "please retry your request",
    "stream ended before a terminal response event",
]

private let retryableSocketTextPatterns = [
    "connection.?closed",
    "(?<![a-z0-9_])(?:ECONNRESET|ECONNABORTED|ECONNREFUSED|ETIMEDOUT|EPIPE)(?![a-z0-9_])",
    "connection reset by peer",
    "websocket.?connection.?limit.?reached",
]

private let retryableURLErrorCodes: Set<Int> = [
    URLError.timedOut.rawValue,
    URLError.cannotFindHost.rawValue,
    URLError.cannotConnectToHost.rawValue,
    URLError.networkConnectionLost.rawValue,
    URLError.dnsLookupFailed.rawValue,
    URLError.notConnectedToInternet.rawValue,
]

private let retryablePOSIXErrorCodes: Set<Int32> = [
    POSIXErrorCode.ECONNRESET.rawValue,
    POSIXErrorCode.ECONNABORTED.rawValue,
    POSIXErrorCode.ECONNREFUSED.rawValue,
    POSIXErrorCode.ETIMEDOUT.rawValue,
    POSIXErrorCode.EPIPE.rawValue,
    POSIXErrorCode.ENOTCONN.rawValue,
]

/// Bounded retry policy for assistant-producing calls.
public struct RetryPolicy: Sendable {
    public var enabled: Bool
    /// Maximum retry count. The initial call does not count as a retry.
    public var maxRetries: Int
    /// Base delay in milliseconds. Each retry doubles this value.
    public var baseDelayMs: Double
    /// Maximum delay for agent retries. Nil uses 60 seconds.
    public var maxAgentDelayMs: Double?

    public init(enabled: Bool, maxRetries: Int, baseDelayMs: Double, maxAgentDelayMs: Double? = nil) {
        self.enabled = enabled
        self.maxRetries = maxRetries
        self.baseDelayMs = baseDelayMs
        self.maxAgentDelayMs = maxAgentDelayMs
    }
}

public let DEFAULT_MAX_AGENT_RETRY_DELAY_MS: Double = 60_000
private let MAX_SAFE_INTEGER: Double = 9_007_199_254_740_991

/// Compute one agent retry delay without changing provider retry delays.
public func retryDelayMs(policy: RetryPolicy, attempt: Int) -> Double {
    let delay = policy.baseDelayMs * pow(2, Double(max(0, attempt - 1)))
    let safeDelay = delay.isFinite && delay.rounded(.towardZero) == delay && abs(delay) <= MAX_SAFE_INTEGER
        ? delay : MAX_SAFE_INTEGER
    return min(safeDelay, policy.maxAgentDelayMs ?? DEFAULT_MAX_AGENT_RETRY_DELAY_MS)
}

/// Lifecycle callbacks for `retryAssistantCall`.
public struct RetryCallbacks: Sendable {
    public var onRetryScheduled: (@Sendable (
        _ attempt: Int,
        _ maxAttempts: Int,
        _ delayMs: Double,
        _ errorMessage: String
    ) async -> Void)?
    public var onRetryAttemptStart: (@Sendable () async -> Void)?
    public var onRetryFinished: (@Sendable (
        _ success: Bool,
        _ attempt: Int,
        _ finalError: String?
    ) async -> Void)?

    public init(
        onRetryScheduled: (@Sendable (Int, Int, Double, String) async -> Void)? = nil,
        onRetryAttemptStart: (@Sendable () async -> Void)? = nil,
        onRetryFinished: (@Sendable (Bool, Int, String?) async -> Void)? = nil
    ) {
        self.onRetryScheduled = onRetryScheduled
        self.onRetryAttemptStart = onRetryAttemptStart
        self.onRetryFinished = onRetryFinished
    }
}

/// Classifies whether a failed assistant message looks like a transient provider
/// or transport error. Callers remain responsible for context-overflow handling,
/// retry budgets, backoff, and restarting the assistant turn.
public func isRetryableAssistantError(_ message: AssistantMessage) -> Bool {
    guard message.stopReason == .error, let errorMessage = message.errorMessage else {
        return false
    }
    if matchesAnyPattern(errorMessage, patterns: nonRetryableProviderLimitErrorPatterns) {
        return false
    }
    return matchesAnyPattern(errorMessage, patterns: retryableProviderErrorPatterns)
}

/// Classifies transport errors before providers flatten them into assistant-message
/// text. Foundation frequently wraps POSIX socket failures in one or more NSError
/// layers, so inspect the complete underlying-error chain before using text fallback.
func isRetryableTransportError(_ error: Error) -> Bool {
    if hasRetryableTransportCode(error as NSError, depth: 0) {
        return true
    }

    let text = "\(error.localizedDescription) \(String(describing: error))"
    if retryableTransportErrorPatterns.contains(where: {
        text.range(of: $0, options: [.caseInsensitive, .literal]) != nil
    }) {
        return true
    }
    if matchesAnyPattern(text, patterns: retryableSocketTextPatterns) {
        return true
    }
    return text.range(of: "http2", options: .caseInsensitive) != nil &&
        text.range(of: "did not get a response", options: .caseInsensitive) != nil
}

/// Keeps structured Foundation retry information available after an Error is
/// flattened into AssistantMessage.errorMessage. The stable prefix is intentional:
/// localized POSIX descriptions alone cannot be classified reliably on mobile.
func retryAwareErrorDescription(_ error: Error) -> String {
    let description = providerErrorWithCause(error)
    guard hasRetryableTransportCode(error as NSError, depth: 0) else {
        return description
    }
    return "Network error: \(description)"
}

private func hasRetryableTransportCode(_ error: NSError, depth: Int) -> Bool {
    // Prevent malformed NSError chains from recursing indefinitely.
    guard depth < 8 else { return false }

    if error.domain == NSURLErrorDomain, retryableURLErrorCodes.contains(error.code) {
        return true
    }
    if error.domain == NSPOSIXErrorDomain, retryablePOSIXErrorCodes.contains(Int32(error.code)) {
        return true
    }

    if let underlyingError = error.userInfo[NSUnderlyingErrorKey] as? Error {
        return hasRetryableTransportCode(underlyingError as NSError, depth: depth + 1)
    }
    return false
}

private func matchesAnyPattern(_ text: String, patterns: [String]) -> Bool {
    let pattern = patterns.joined(separator: "|")
    return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
}
