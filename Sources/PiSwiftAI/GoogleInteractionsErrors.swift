import Foundation
import PiSwiftSchema

let googleExplainedAllowancePattern = #"reached (?:your monthly|today's) .*?(?:allowance|limit)"#

struct GoogleInteractionsError: Equatable {
    let message: String
    let final: Bool
}

private struct GoogleErrorBody {
    var message: String
    var reason: String?
    var allowance = false
    var limit: Double?
}

func classifyGoogleInteractionsError(
    status: Int, headers: [String: String], body: String, modelId: String
) -> GoogleInteractionsError {
    let error = parseGoogleErrorBody(body)
    let notOnPlan = "\(modelId) is not available on the Google AI Ultra plan. Choose another model."

    func result(_ hint: String? = nil, final: Bool = false) -> GoogleInteractionsError {
        let parts = [String(status), error.message, hint].compactMap { $0 }.filter { !$0.isEmpty }
        return GoogleInteractionsError(message: parts.joined(separator: " "), final: final)
    }

    if status == 429 {
        let rawWait = headers.first { $0.key.caseInsensitiveCompare("retry-after") == .orderedSame }?.value
        let wait = rawWait.flatMap(googleNumber).flatMap { $0 >= 0 ? $0 : nil }
        let explained = matches(error.message, googleExplainedAllowancePattern)
        let range = NSRange(error.message.startIndex..., in: error.message)
        let sanitized = sanitizedLimit.firstMatch(in: error.message, range: range)
        let limit = sanitized.flatMap { Range($0.range(at: 1), in: error.message) }.map { error.message[$0] }
        let upgradeOnly = error.message.contains("Please upgrade your tier")
            && !error.message.contains("Please retry in") && wait == nil
        if limit == "0" || (!explained && (error.limit == 0 || upgradeOnly)) {
            return result(notOnPlan, final: true)
        }
        let reset = wait.flatMap { $0 >= 300 ? googleResetDuration(seconds: $0) : nil }
        let guide = "Learn more: https://ai.dev/connect"
        if explained {
            let hint = reset.map { "Resets in \($0). \(guide)" } ?? guide
            return result(hint, final: true)
        }
        if sanitized != nil || error.allowance || reset != nil {
            let when = reset.map { " (resets in \($0))" } ?? ""
            return result("Monthly Google AI Ultra allowance reached\(when). Use a Gemini API key until then. \(guide)", final: true)
        }
        return result()
    }

    if status == 400 && matches(error.message, #"not supported for per-user quota|(?:isn't|aren't) supported for this request"#) {
        return result(notOnPlan)
    }
    if status == 401 || (status == 403 && (error.reason == "ACCESS_TOKEN_SCOPE_INSUFFICIENT"
        || matches(error.message, "insufficient authentication scopes"))) {
        return result("Run /login to sign in again.")
    }
    if status == 403 && (error.reason == "SERVICE_DISABLED" || matches(error.message, "oauth client is not authorized")) {
        return result("The Google AI Ultra plan is currently unavailable in Pi.")
    }
    if status == 402 || status == 403 {
        return result("Your Google account does not have an eligible Google AI Ultra plan. Upgrade at https://ai.dev/ultra, or use a Gemini API key.")
    }
    return result()
}

private let sanitizedLimit = try! NSRegularExpression(
    pattern: #"rate limit exceeded(?: for model \S+)? \((?:limit: ([0-9]+) )?(?:tokens|requests|usage|allowance) per (?:month|day)\)"#,
    options: .caseInsensitive
)

private func matches(_ text: String, _ pattern: String) -> Bool {
    text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
}

private func googleResetDuration(seconds: Double) -> String {
    let total = ceil(seconds / 60)
    let days = floor(total / 1440)
    let hours = Int(total.truncatingRemainder(dividingBy: 1440)) / 60
    let minutes = Int(total.truncatingRemainder(dividingBy: 60))
    if days > 0 {
        let count = javaScriptNumberText(days)
        return "\(count)d \(hours)h"
    }
    return hours > 0 ? "\(hours)h \(minutes)m" : "\(minutes)m"
}

private func parseGoogleErrorBody(_ body: String) -> GoogleErrorBody {
    let trimmed = trimJavaScriptWhitespace(body)
    let json: String
    if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
        json = trimmed
    } else if let line = trimmed.utf8.split(separator: 10).first(where: { $0.starts(with: "data:".utf8) }) {
        json = trimJavaScriptWhitespace(String(decoding: line.dropFirst(5), as: UTF8.self))
    } else {
        return GoogleErrorBody(message: trimmed)
    }

    let parsed = try? SchemaValue.parse(json: json)
    let first: SchemaValue?
    if case .array(let items) = parsed { first = items.first } else { first = parsed }
    guard case .object(let object) = first, case .object(let error) = object["error"],
          case .string(let message) = error["message"] else {
        return GoogleErrorBody(message: trimmed)
    }
    var body = GoogleErrorBody(message: message)
    guard case .array(let details) = error["details"] else { return body }
    func detail(_ suffix: String) -> SchemaObject? {
        for case .object(let fields) in details {
            if case .string(let type) = fields["@type"], type.hasSuffix(suffix) { return fields }
        }
        return nil
    }
    if case .string(let reason) = detail("google.rpc.ErrorInfo")?["reason"] {
        body.reason = reason
    }
    guard case .array(let violations) = detail("google.rpc.QuotaFailure")?["violations"] else { return body }
    let allowance = violations.first { violation in
        guard case .object(let fields) = violation, case .string(let id) = fields["quotaId"] else { return false }
        return id.range(of: "Month|Per30Days|Week|PerDay", options: .regularExpression) != nil
    }
    guard case .object(let violation) = allowance ?? violations.first else { return body }
    body.allowance = allowance != nil
    switch violation["quotaValue"] {
    case .number(let number) where number.isFinite:
        body.limit = number
    case .string(let text) where !trimJavaScriptWhitespace(text).isEmpty:
        body.limit = googleNumber(text)
    default:
        break
    }
    return body
}

private func googleNumber(_ value: String) -> Double? {
    let number = javaScriptNumber(from: value)
    return number.isFinite ? number : nil
}
