import Foundation
import CoreFoundation

struct ClassifierError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

typealias ClassifierHTTPError = JsonRequestHTTPError

func requiredNumber(_ value: Any?, label: String, field: String) throws -> Double {
    guard let number = value as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else {
        throw ClassifierError(message: "\(label) returned an invalid \(field)")
    }
    return number.doubleValue
}

/// Parses classifier token usage. Cached and cache-write tokens are included in
/// `input_tokens`, so they are split out of uncached input before pricing.
/// Missing or malformed usage leaves the result without usage.
func parseClassifierUsage(_ value: Any?, model: ClassifierModel) -> Usage? {
    guard let raw = value as? [String: Any],
          raw["input_tokens"] != nil || raw["output_tokens"] != nil else { return nil }
    func count(_ value: Any?) -> Int {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue > 0 else { return 0 }
        return Int(clamping: number.int64Value)
    }
    let totalInput = count(raw["input_tokens"])
    let output = count(raw["output_tokens"])
    let details = raw["input_tokens_details"] as? [String: Any]
    let cacheRead = min(count(details?["cached_tokens"]), totalInput)
    let cacheWrite = min(count(details?["cache_write_tokens"]), totalInput - cacheRead)
    var usage = Usage(input: totalInput - cacheRead - cacheWrite, output: output,
                      cacheRead: cacheRead, cacheWrite: cacheWrite,
                      totalTokens: totalInput + output)
    calculateCost(model: model, usage: &usage)
    return usage
}

/// Posts one classifier payload through the shared JSON request path.
func postClassifierRequest(label: String, url: @Sendable () throws -> URL, model: ClassifierModel,
                           payload: OrderedJSON, options: ClassifierOptions,
                           noRetryStatuses: [Int] = [], escapeSlashes: Bool = true,
                           allowFragments: Bool = false, useStatusErrorMessage: Bool = false) async throws -> AnyCodable {
    try await postJsonRequest(label: label, url: url, model: model, payload: payload,
        options: options, noRetryStatuses: noRetryStatuses, escapeSlashes: escapeSlashes,
        allowFragments: allowFragments, useStatusErrorMessage: useStatusErrorMessage)
}
