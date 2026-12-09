/// Read OpenRouter's provider finish reason from a streamed choice.
func readOpenRouterNativeFinishReason(_ choice: [String: Any]) -> String? {
    guard let reason = choice["native_finish_reason"] as? String, !reason.isEmpty else { return nil }
    return reason
}

/// Keep the mapped stop reason and record a different native reason for diagnostics.
func applyOpenRouterNativeFinishReason(
    _ message: inout AssistantMessage,
    finishReason: String,
    nativeReason: String
) {
    guard nativeReason != finishReason else { return }
    message.rawStopReason = "\(finishReason).\(nativeReason)"
    if message.stopReason == .error, let errorMessage = message.errorMessage, !errorMessage.isEmpty {
        message.errorMessage = "\(errorMessage) (native_finish_reason: \(nativeReason))"
    }
}

/// Flag a malformed response if it has no text or tool call to show.
func flagOpenRouterEmptyStop(_ message: inout AssistantMessage, nativeReason: String) {
    guard message.stopReason == .stop,
          nativeReason.lowercased() == "malformed_response" else { return }
    let hasVisibleOutput = message.content.contains { block in
        switch block {
        case .toolCall:
            return true
        case .text(let text):
            return !trimJavaScriptWhitespace(text.text).isEmpty
        default:
            return false
        }
    }
    guard !hasVisibleOutput else { return }
    message.stopReason = .error
    message.errorMessage = "OpenRouter returned an empty response (native_finish_reason: \(nativeReason))"
}

