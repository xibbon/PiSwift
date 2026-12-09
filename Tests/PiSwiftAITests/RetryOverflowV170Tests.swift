import Testing
@testable import PiSwiftAI

private func v170Failure(_ text: String) -> AssistantMessage {
    AssistantMessage(
        content: [], api: .openAIResponses, provider: "test", model: "test",
        usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
        stopReason: .error, errorMessage: text
    )
}

@Suite("Retry and overflow v1.7.0")
struct RetryOverflowV170Tests {
    @Test(arguments: [
        "The provider is temporarily unavailable. Retry shortly.",
        "The upstream provider is temporarily unavailable. Try again shortly.",
        "The provider ended the response before it was complete.",
        "The connection to the provider was reset. Retry shortly.",
        "The provider reported a failure while generating the response.",
        "Your request rate increased too quickly",
        "Request rate increased too quickly. To ensure system stability, please adjust your client logic to scale requests more smoothly over time.",
        "525 <!DOCTYPE html><title>SSL handshake failed</title>",
        "Unable to process request. Repeat the request later.",
        "waited 73.4s in queue, reaching this model's admission ceiling of 60s; retry after the hinted delay",
        #"{"type":"error","error":{"details":null,"type":"api_error","message":"Unable to complete this request right now. Please try again."}}"#,
        "Provider finish_reason: error",
        "Provider stopped with: error",
        // v1.8.0 retry.test.ts:260–263, "retries temporary provider failures: %s".
        "Provider stopped with: MALFORMED_RESPONSE",
        "Provider returned an empty response",
        "Upstream error from Relace: The model stopped before completing the response.",
    ])
    func temporaryFailuresRetry(_ text: String) {
        #expect(isRetryableAssistantError(v170Failure(text)))
    }

    // v1.8.0 retry.test.ts:268–273, "retries Bedrock throttling: %s".
    @Test(arguments: [
        "Throttling error: Too many tokens, please wait before trying again.",
        "Throttling error: Too many requests, please wait before trying again.",
    ])
    func retriesBedrockThrottling(_ text: String) {
        let message = v170Failure(text)
        #expect(isRetryableAssistantError(message))
        #expect(!isContextOverflow(message))
    }

    @Test(arguments: [
        "Provider unavailable for this model",
        "The provider is unavailable in your region",
        "The operation was aborted",
        // v1.8.0 retry.test.ts:275–289, "does not retry: %s".
        "Validation error: unexpected Throttling error: prefix",
        "Provider stopped with: MALFORMED_FUNCTION_CALL",
        "Provider stopped with: SAFETY",
        #"{"type":"error","error":{"type":"invalid_request_error","message":"messages: at least one message is required"}}"#,
        "Provider finish_reason: content_filter",
        #"{"type":"error","error":{"type":"api_error","message":"Monthly quota exceeded"}}"#,
        "idA525", "525xyz", "1525", "5250",
    ])
    func lastingFailuresDoNotRetry(_ text: String) {
        #expect(!isRetryableAssistantError(v170Failure(text)))
    }

    @Test(arguments: [
        "request_too_large",
        #"400 {"error":{"type":"request_too_large","message":"Request exceeds the maximum size"}}"#,
        "Anthropic error: REQUEST_TOO_LARGE",
        #"413: {"code":"plugin_request_too_large","message":"request too large"}"#,
    ])
    func completeRequestSizeCodesOverflow(_ text: String) {
        #expect(isContextOverflow(v170Failure(text)))
    }

    @Test(arguments: [
        #"400 {"code":"plugin_request_too_large","message":"plugin input rejected"}"#,
        "400 invalid_request_error: my_plugin_request_too_large_flag was set",
        "Unknown error code xrequest_too_large",
        "Unknown error code request_too_large2",
        "Unknown error code request_too_large_flag",
    ])
    func nestedRequestSizeCodesDoNotOverflow(_ text: String) {
        #expect(!isContextOverflow(v170Failure(text), contextWindow: 200_000))
    }

    @Test(.timeLimit(.minutes(1)))
    func successfulRetriesRemoveBackoffCancellationHandlers() async {
        let signal = CancellationToken()
        let calls = LockedState(0)
        let finishes = LockedState<[(Bool, Int)]>([])
        let result = await retryAssistantCall(
            produce: {
                let call = calls.withLock { value -> Int in
                    value += 1
                    return value
                }
                if call < 4 { return v170Failure("terminated") }
                var recovered = v170Failure("recovered")
                recovered.stopReason = .stop
                recovered.errorMessage = nil
                return recovered
            },
            policy: RetryPolicy(enabled: true, maxRetries: 4, baseDelayMs: 0),
            signal: signal,
            callbacks: RetryCallbacks(onRetryFinished: { success, attempt, _ in
                finishes.withLock { $0.append((success, attempt)) }
            })
        )
        #expect(result.stopReason == .stop)
        #expect(calls.withLock { $0 } == 4)
        #expect(finishes.withLock { $0.count } == 1)
        #expect(finishes.withLock { $0.first?.0 } == true)
        #expect(finishes.withLock { $0.first?.1 } == 3)
        #expect(signal.activeCancellationHandlerCount == 0)
    }
}
