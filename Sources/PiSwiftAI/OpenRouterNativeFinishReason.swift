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

// OpenRouter can report an upstream failure as finish_reason "stop". This
// allowlist accepts native reasons that indicate a clean stop.
private let cleanOpenRouterNativeStopReasons: Set<String> = [
    "stop", "end_turn", "stop_sequence", "eos", "complete", "completed",
    "pause_turn", "compaction", "end_of_stream",
]

/// Make an empty failed stop retryable. Thinking is not visible output.
func flagOpenRouterEmptyStop(_ message: inout AssistantMessage, nativeReason: String) {
    guard message.stopReason == .stop,
          !cleanOpenRouterNativeStopReasons.contains(nativeReason.lowercased()) else { return }
    let hasVisibleOutput = message.content.contains { block in
        switch block {
        case .toolCall:
            return true
        case .text(let text):
            return !text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default:
            return false
        }
    }
    guard !hasVisibleOutput else { return }
    message.stopReason = .error
    message.errorMessage = "OpenRouter returned an empty response (native_finish_reason: \(nativeReason))"
}
import Foundation

