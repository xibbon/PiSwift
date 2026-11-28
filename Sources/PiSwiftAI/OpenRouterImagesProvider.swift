import Foundation
import CoreFoundation

private let openRouterImagesSessionFactory = LockedState<(@Sendable (URL?) -> URLSession)?>(nil)

func setOpenRouterImagesURLSessionFactory(_ factory: @escaping @Sendable (URL?) -> URLSession) {
    openRouterImagesSessionFactory.withLock { $0 = factory }
}

func resetOpenRouterImagesURLSessionFactory() {
    openRouterImagesSessionFactory.withLock { $0 = nil }
}

private enum OpenRouterImagesError: Error, LocalizedError {
    case missingApiKey(String)
    case invalidBaseUrl(String)
    case invalidResponse
    case httpError(Int, String)
    case aborted

    var errorDescription: String? {
        switch self {
        case .missingApiKey(let provider):
            return "No API key for provider: \(provider)"
        case .invalidBaseUrl(let url):
            return "Invalid base URL: \(url)"
        case .invalidResponse:
            return "Invalid response"
        case .httpError(let status, let body):
            return body.isEmpty ? "HTTP \(status)" : "HTTP \(status): \(body)"
        case .aborted:
            return "Request was aborted"
        }
    }
}

public func generateImagesOpenRouter(
    model: ImageModel,
    context: ImagesContext,
    options: ImagesOptions? = nil
) async -> AssistantImages {
    var output = AssistantImages(
        api: model.api,
        provider: model.provider,
        model: model.id,
        output: [],
        stopReason: .stop
    )

    do {
        let options = options ?? ImagesOptions()
        if options.signal?.isCancelled == true {
            throw OpenRouterImagesError.aborted
        }
        guard let apiKey = options.apiKey, !apiKey.isEmpty else {
            throw OpenRouterImagesError.missingApiKey(model.provider)
        }

        let payload = try buildOpenRouterImagesPayload(model: model, context: context, options: options)
        let body = try await transformPayload(options.onPayload, jsonObject: payload)

        let request = try buildOpenRouterImagesRequest(model: model, apiKey: apiKey, options: options, body: body)
        let (data, response) = try await performOpenRouterImagesRequest(
            request,
            options: options
        )

        options.onResponse?(ResponseSnapshot(statusCode: response.statusCode, headers: response.headers))

        try parseOpenRouterImagesResponse(data, model: model, output: &output)
        return output
    } catch {
        output.stopReason = options?.signal?.isCancelled == true ? .aborted : .error
        if case OpenRouterImagesError.aborted = error {
            output.stopReason = .aborted
        }
        output.errorMessage = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        return output
    }
}

private func buildOpenRouterImagesPayload(model: ImageModel, context: ImagesContext, options: ImagesOptions) throws -> [String: Any] {
    let content = context.input.compactMap { item -> [String: Any]? in
        switch item {
        case .text(let text):
            return [
                "type": "text",
                "text": sanitizeSurrogates(text.text),
            ]
        case .image(let image):
            return [
                "type": "image_url",
                "image_url": [
                    "url": "data:\(image.mimeType);base64,\(image.data)",
                ],
            ]
        case .thinking, .toolCall:
            return nil
        }
    }

    var payload: [String: Any] = [
        "model": model.id,
        "messages": [
            [
                "role": "user",
                "content": content,
            ],
        ],
        "stream": false,
        "modalities": model.output.contains(.text) ? ["image", "text"] : ["image"],
    ]
    var imageConfig: [String: String] = [:]
    if let aspectRatio = options.aspectRatio, !aspectRatio.isEmpty { imageConfig["aspect_ratio"] = aspectRatio }
    if let size = options.size, !size.isEmpty { imageConfig["image_size"] = size }
    if !imageConfig.isEmpty { payload["image_config"] = imageConfig }
    return payload
}

private func buildOpenRouterImagesRequest(
    model: ImageModel,
    apiKey: String,
    options: ImagesOptions,
    body: Data
) throws -> URLRequest {
    guard let baseUrl = URL(string: model.baseUrl) else {
        throw OpenRouterImagesError.invalidBaseUrl(model.baseUrl)
    }
    let url = baseUrl.appendingPathComponent("chat/completions")
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = Double(options.timeoutMs ?? 600_000) / 1000.0
    request.httpBody = body
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    applyProviderHeaders(
        identityHeaders(provider: model.provider, baseUrl: model.baseUrl, identity: options.identity),
        to: &request
    )
    request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

    applyProviderHeaders(
        mergeProviderHeaders(model.headers, options.headers),
        to: &request
    )
    return request
}

private func performOpenRouterImagesRequest(
    _ request: URLRequest,
    options: ImagesOptions
) async throws -> (Data, ProviderHTTPResponse) {
    let client = options.httpClient ?? OpenRouterImagesDefaultHTTPClient(env: options.env)
    return try await retryProviderRequest(
        maxRetries: options.maxRetries,
        maxRetryDelayMs: options.maxRetryDelayMs,
        signal: options.signal,
        onErrorResponse: { snapshot in options.onResponse?(snapshot) }
    ) {
        let response = try await client.send(request)
        let data = try await collectProviderHTTPBody(response.body)
        guard (200..<300).contains(response.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? "HTTP \(response.statusCode)"
            throw StreamError.providerRequest(
                statusCode: response.statusCode,
                headers: response.headers,
                message: message
            )
        }
        return (data, response)
    }
}

private struct OpenRouterImagesDefaultHTTPClient: ProviderHTTPClient {
    let env: [String: String]?
    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        let session = openRouterImagesSessionFactory.withLock { $0 }?(request.url) ?? proxySession(for: request.url, env: env)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw StreamError.invalidHTTPResponse
        }
        return ProviderHTTPResponse(
            statusCode: http.statusCode,
            headers: responseHeaders(http),
            body: data
        )
    }
}

private func parseOpenRouterImagesResponse(_ data: Data, model: ImageModel, output: inout AssistantImages) throws {
    guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw OpenRouterImagesError.invalidResponse
    }
    output.responseId = root["id"] as? String
    if let rawUsage = root["usage"] as? [String: Any] {
        output.usage = parseOpenRouterImagesUsage(rawUsage, model: model)
    }

    guard let choice = (root["choices"] as? [[String: Any]])?.first else {
        output.stopReason = .error
        output.errorMessage = formatOpenRouterImagesError(root["error"]) ?? "Provider returned no choices"
        return
    }
    if let choiceError = formatOpenRouterImagesError(choice["error"]) ?? formatOpenRouterImagesError(root["error"]) {
        output.stopReason = .error
        output.errorMessage = choiceError
        return
    }
    if let reason = choice["finish_reason"] as? String, !reason.isEmpty, reason != "stop", reason != "end" {
        output.stopReason = .error
        let native = readOpenRouterNativeFinishReason(choice)
        output.errorMessage = "Provider finish_reason: \(reason)" +
            (native != nil && native != reason ? " (native_finish_reason: \(native!))" : "")
        return
    }
    guard let rawMessage = choice["message"], !(rawMessage is NSNull) else {
        output.stopReason = .error
        let kind = choice["message"] == nil ? "undefined" : "null"
        output.errorMessage = "Cannot read properties of \(kind) (reading 'content')"
        return
    }
    let message = rawMessage as? [String: Any] ?? [:]

    if let content = message["content"] as? String, !content.isEmpty {
        output.output.append(.text(TextContent(text: content)))
    }

    guard let images = message["images"] as? [[String: Any]] else {
        return
    }
    for image in images {
        let imageUrl: String?
        if let string = image["image_url"] as? String {
            imageUrl = string
        } else if let object = image["image_url"] as? [String: Any] {
            imageUrl = object["url"] as? String
        } else {
            imageUrl = nil
        }
        guard let imageUrl, imageUrl.hasPrefix("data:"),
              let parsed = parseDataImageUrl(imageUrl) else {
            continue
        }
        output.output.append(.image(ImageContent(data: parsed.data, mimeType: parsed.mimeType)))
    }
}

private func formatOpenRouterImagesError(_ value: Any?) -> String? {
    guard let error = value as? [String: Any] else { return nil }
    if let message = error["message"] as? String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
    }
    if let code = error["code"], !(code is NSNull) {
        let trimmed = String(describing: code).trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return "Provider error (\(trimmed))" }
    }
    return nil
}

private func parseOpenRouterImagesUsage(_ rawUsage: [String: Any], model: ImageModel) -> Usage {
    let promptTokens = intValue(rawUsage["prompt_tokens"])
    let outputTokens = intValue(rawUsage["completion_tokens"])
    let details = rawUsage["prompt_tokens_details"] as? [String: Any]
    let reportedCachedTokens = intValue(details?["cached_tokens"])
    let cacheWriteTokens = intValue(details?["cache_write_tokens"])
    let cacheReadTokens = cacheWriteTokens > 0 ? max(0, reportedCachedTokens - cacheWriteTokens) : reportedCachedTokens
    let input = max(0, promptTokens - cacheReadTokens - cacheWriteTokens)
    let completionDetails = rawUsage["completion_tokens_details"] as? [String: Any]
    var usage = Usage(
        input: input,
        output: outputTokens,
        cacheRead: cacheReadTokens,
        cacheWrite: cacheWriteTokens,
        reasoning: intValue(completionDetails?["reasoning_tokens"]),
        imageOutput: imageTokenCount(completionDetails?["image_tokens"]),
        totalTokens: input + outputTokens + cacheReadTokens + cacheWriteTokens
    )
    calculateCost(model: model, usage: &usage)
    if let data = try? JSONSerialization.data(withJSONObject: rawUsage),
       let reported = try? JSONDecoder().decode(OpenRouterUsageAccounting.self, from: data) {
        applyOpenRouterReportedCost(reported, usage: &usage)
    }
    return usage
}

private func imageTokenCount(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    return number.intValue
}

private func parseDataImageUrl(_ value: String) -> (mimeType: String, data: String)? {
    guard value.hasPrefix("data:"),
          let comma = value.firstIndex(of: ",") else {
        return nil
    }
    let metadata = value[value.index(value.startIndex, offsetBy: 5)..<comma]
    let parts = metadata.split(separator: ";")
    guard let mimeType = parts.first,
          parts.contains("base64") else {
        return nil
    }
    let data = value[value.index(after: comma)...]
    return (String(mimeType), String(data))
}

private func intValue(_ value: Any?) -> Int {
    switch value {
    case let int as Int:
        return int
    case let double as Double:
        return Int(double)
    case let number as NSNumber:
        return number.intValue
    default:
        return 0
    }
}
