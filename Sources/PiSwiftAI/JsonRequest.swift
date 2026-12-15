import Foundation
import CoreFoundation

/// HTTP metadata and body used by provider retry and error formatting.
struct JsonRequestHTTPError: LocalizedError, ProviderError, Sendable {
    let status: Int
    let headers: [String: String]
    let body: String
    let label: String
    var useStatusMessage = false
    var providerStatusCode: Int? { status }
    var providerHeaders: [String: String]? { headers }
    var errorDescription: String? { useStatusMessage ? "\(label) returned \(status)" : formattedMessage() }

    private var bodyExcerpt: String {
        let trimmed = trimJavaScriptWhitespace(body)
        let count = trimmed.utf16.count
        return count > 4000
            ? String(decoding: trimmed.utf16.prefix(4000), as: UTF16.self) + "... [truncated \(count - 4000) chars]"
            : trimmed
    }

    var unprefixedMessage: String {
        let message = "\(label) returned \(status)"
        let excerpt = bodyExcerpt
        return excerpt.isEmpty || message.contains(excerpt) ? message : "\(status): \(excerpt)"
    }

    func formattedMessage(preserveEmbeddedBody: Bool = false) -> String {
        let message = "\(label) returned \(status)"
        let excerpt = bodyExcerpt
        let detail = excerpt.isEmpty || (preserveEmbeddedBody && message.contains(excerpt)) ? message : excerpt
        return "\(label) error (\(status)): \(detail)"
    }
}

private struct JsonRequestTimeoutError: LocalizedError, ProviderError, Sendable {
    let timeoutMs: Int
    var providerStatusCode: Int? { nil }
    var providerHeaders: [String: String]? { nil }
    var errorDescription: String? { "Request timed out after \(timeoutMs)ms" }
}

protocol JsonRequestOptions: Sendable {
    var signal: CancellationToken? { get }
    var identity: ClientIdentity? { get }
    var apiKey: String? { get }
    var httpClient: (any ProviderHTTPClient)? { get }
    var env: [String: String]? { get }
    var headers: ProviderHeaders? { get }
    var timeoutMs: Int? { get }
    var maxRetries: Int? { get }
    var maxRetryDelayMs: Int? { get }
}

extension ClassifierOptions: JsonRequestOptions {}
extension ImagesOptions: JsonRequestOptions {}

/// Sends one JSON request. The payload hook runs once. Each retry gets a new timeout,
/// and the response hook runs when headers arrive, before the body is read.
func postJsonRequest(label: String, url: @Sendable () throws -> URL, model: ClassifierModel,
                     payload: OrderedJSON, options: ClassifierOptions,
                     noRetryStatuses: [Int] = [], escapeSlashes: Bool = true,
                     allowFragments: Bool = false, useStatusErrorMessage: Bool = false) async throws -> AnyCodable {
    try await postJsonRequest(label: label, url: url, model: model, options: options,
        defaultMaxRetries: 2, noRetryStatuses: noRetryStatuses, allowFragments: allowFragments,
        useStatusErrorMessage: useStatusErrorMessage, onResponse: { snapshot in
            try await options.onResponse?(snapshot, model)
        }, body: {
            let transformed = try await options.onPayload?(payload, model) ?? payload
            return Data(transformed.serialized(escapeSlashes: escapeSlashes).utf8)
        })
}

func postJsonRequest(label: String, url: @Sendable () throws -> URL, model: any CatalogModel,
                     options: any JsonRequestOptions, defaultMaxRetries: Int, noRetryStatuses: [Int] = [],
                     defaultTransportTimeoutMs: Int? = nil,
                     allowFragments: Bool = true, useStatusErrorMessage: Bool = false,
                     onResponse: @escaping @Sendable (ResponseSnapshot) async throws -> Void,
                     body: () async throws -> Data) async throws -> AnyCodable {
    guard let apiKey = options.apiKey, !apiKey.isEmpty else {
        throw ClassifierError(message: "No API key for provider: \(model.provider)")
    }
    let data = try await body()
    var request = URLRequest(url: try url())
    request.httpMethod = "POST"
    request.httpBody = data
    if let timeoutMs = options.timeoutMs ?? defaultTransportTimeoutMs {
        request.timeoutInterval = Double(timeoutMs) / 1000
    }
    applyProviderHeaders(
        identityHeaders(provider: model.provider, baseUrl: model.baseUrl, identity: options.identity),
        to: &request
    )
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    applyProviderHeaders(mergeProviderHeaders(model.headers, options.headers), to: &request)
    let finalRequest = request
    let client = options.httpClient ?? DefaultProviderHTTPClient(env: options.env)
    return try await retryProviderRequest(maxRetries: options.maxRetries ?? defaultMaxRetries,
        maxRetryDelayMs: options.maxRetryDelayMs, signal: options.signal, noRetryStatuses: noRetryStatuses) {
        let operation: @Sendable () async throws -> AnyCodable = {
            let response = try await client.send(finalRequest)
            try await onResponse(ResponseSnapshot(statusCode: response.statusCode, headers: response.headers))
            let data = try await collectProviderHTTPBody(response.body)
            guard (200..<300).contains(response.statusCode) else {
                throw JsonRequestHTTPError(status: response.statusCode, headers: response.headers,
                    body: String(decoding: data, as: UTF8.self), label: label,
                    useStatusMessage: useStatusErrorMessage)
            }
            return AnyCodable(try JSONSerialization.jsonObject(with: data,
                options: allowFragments ? [.fragmentsAllowed] : []))
        }
        guard let timeoutMs = options.timeoutMs else { return try await operation() }
        return try await withThrowingTaskGroup(of: AnyCodable.self) { group in
            group.addTask(operation: operation)
            group.addTask {
                try await Task.sleep(for: .milliseconds(timeoutMs))
                throw JsonRequestTimeoutError(timeoutMs: timeoutMs)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}

private func finiteNonNegativeDouble(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    let raw = number.doubleValue
    guard raw.isFinite, raw >= 0 else { return nil }
    return raw
}

private func finiteNonNegativeInt(_ value: Any?) -> Int? {
    guard let raw = finiteNonNegativeDouble(value) else { return nil }
    if raw >= Double(Int.max) { return Int.max }
    return Int(raw)
}

/// Parses a canonical pi `Usage` object returned by `pi-decision` / `pi-image` backends.
/// Trusts a provider-reported `cost.total` when present; otherwise computes cost from the model catalog.
func parsePiUsage(_ value: Any?, model: any CatalogModel) -> Usage? {
    guard let raw = value as? [String: Any] else { return nil }
    let hasTokens = finiteNonNegativeDouble(raw["input"]) != nil || finiteNonNegativeDouble(raw["output"]) != nil
    let rawCost = raw["cost"] as? [String: Any]
    let providerTotal = rawCost.flatMap { finiteNonNegativeDouble($0["total"]) }
    let hasProviderCost = providerTotal != nil
    guard hasTokens || hasProviderCost else { return nil }

    let input = finiteNonNegativeInt(raw["input"]) ?? 0
    let output = finiteNonNegativeInt(raw["output"]) ?? 0
    let cacheRead = finiteNonNegativeInt(raw["cacheRead"]) ?? 0
    let cacheWrite = finiteNonNegativeInt(raw["cacheWrite"]) ?? 0
    let totalTokens = finiteNonNegativeInt(raw["totalTokens"]) ?? (input + output + cacheRead + cacheWrite)
    let reasoning = finiteNonNegativeInt(raw["reasoning"])
    let imageOutput = finiteNonNegativeInt(raw["imageOutput"])
    let cacheWrite1h = finiteNonNegativeInt(raw["cacheWrite1h"])

    var usage = Usage(
        input: input,
        output: output,
        cacheRead: cacheRead,
        cacheWrite: cacheWrite,
        cacheWrite1h: cacheWrite1h,
        reasoning: reasoning,
        imageOutput: imageOutput,
        totalTokens: totalTokens
    )
    if let rawCost, hasProviderCost {
        usage.cost = UsageCost(
            input: finiteNonNegativeDouble(rawCost["input"]) ?? 0,
            output: finiteNonNegativeDouble(rawCost["output"]) ?? 0,
            cacheRead: finiteNonNegativeDouble(rawCost["cacheRead"]) ?? 0,
            cacheWrite: finiteNonNegativeDouble(rawCost["cacheWrite"]) ?? 0,
            total: providerTotal ?? 0,
            totalFromProvider: jsonBoolean(rawCost["totalFromProvider"])
        )
    } else {
        calculateCost(model: model, usage: &usage)
    }
    return usage
}
