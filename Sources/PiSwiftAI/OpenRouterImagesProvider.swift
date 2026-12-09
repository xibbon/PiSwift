import Foundation
import CoreFoundation
import PiSwiftSchema

private enum OpenRouterImageEndpoint: String {
    case chat = "chat/completions"
    case images = "images"
}

private struct OpenRouterImagesError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Generate images with OpenRouter's dedicated images endpoint.
public func generateImagesOpenRouter(
    model: ImageModel, context: ImagesContext, options: ImagesOptions? = nil
) async -> AssistantImages {
    await generateOpenRouterImages(model: model, context: context, options: options ?? ImagesOptions(), endpoint: .images)
}

/// Generate text and images with OpenRouter's chat completions endpoint.
public func generateChatImagesOpenRouter(
    model: ImageModel, context: ImagesContext, options: ImagesOptions? = nil
) async -> AssistantImages {
    await generateOpenRouterImages(model: model, context: context, options: options ?? ImagesOptions(), endpoint: .chat)
}

private func generateOpenRouterImages(
    model: ImageModel, context: ImagesContext, options: ImagesOptions, endpoint: OpenRouterImageEndpoint
) async -> AssistantImages {
    var output = AssistantImages(
        api: model.api,
        provider: model.provider,
        model: model.id,
        output: [],
        stopReason: .stop
    )

    let response: AnyCodable
    do {
        let base = model.baseUrl.replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression) + "/"
        guard let baseURL = URL(string: base), baseURL.scheme != nil,
              let url = URL(string: endpoint.rawValue, relativeTo: baseURL)?.absoluteURL else {
            throw OpenRouterImagesError(message: "Invalid URL")
        }
        let payload: [String: Any]
        switch endpoint {
        case .chat: payload = buildOpenRouterChatImagesPayload(model: model, context: context, options: options)
        case .images: payload = try buildOpenRouterImagesPayload(model: model, context: context, options: options)
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        response = try await postJsonRequest(label: "OpenRouter Images", url: { url }, model: model,
            options: options, defaultMaxRetries: 0, defaultTransportTimeoutMs: 600_000, useStatusErrorMessage: true,
            onResponse: { options.onResponse?($0) }, body: { try await transformPayload(options.onPayload, data: body) })
    } catch {
        output.stopReason = options.signal?.isCancelled == true ? .aborted : .error
        output.errorMessage = (error as? JsonRequestHTTPError)?.unprefixedMessage ?? providerErrorWithCause(error)
        return output
    }

    do {
        guard let root = response.value as? [String: Any] else {
            throw OpenRouterImagesError(message: "Provider returned an unexpected response")
        }
        if endpoint == .chat, let id = root["id"] as? String, !id.isEmpty {
            output.responseId = id
        }
        if let rawUsage = root["usage"] as? [String: Any] {
            output.usage = parseOpenRouterImagesUsage(rawUsage, model: model, allowDirectCostWithoutByok: endpoint == .images)
        }
        switch endpoint {
        case .chat: try parseOpenRouterChatImagesResponse(root, output: &output)
        case .images: try parseOpenRouterImagesResponse(root, output: &output)
        }
    } catch {
        output.stopReason = .error
        output.errorMessage = error.localizedDescription
    }
    return output
}

private func buildOpenRouterChatImagesPayload(model: ImageModel, context: ImagesContext, options: ImagesOptions) -> [String: Any] {
    let content = context.input.compactMap { item -> [String: Any]? in
        switch item {
        case .text(let text):
            return [
                "type": "text",
                "text": sanitizeSurrogates(text.text),
            ]
        case .image(let image):
            return openRouterImageReference(image)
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

private func openRouterImageReference(_ image: ImageContent) -> [String: Any] {
    ["type": "image_url", "image_url": ["url": "data:\(image.mimeType);base64,\(image.data)"]]
}

private func buildOpenRouterImagesPayload(
    model: ImageModel, context: ImagesContext, options: ImagesOptions
) throws -> [String: Any] {
    var promptParts: [String] = []
    var references: [[String: Any]] = []
    for part in context.input {
        switch part {
        case .text(let text): promptParts.append(sanitizeSurrogates(text.text))
        case .image(let image): references.append(openRouterImageReference(image))
        case .thinking, .toolCall: continue
        }
    }
    let prompt = trimJavaScriptWhitespace(promptParts.joined(separator: "\n\n"))
    guard !prompt.isEmpty else {
        throw OpenRouterImagesError(message: "Image generation request requires a text prompt")
    }
    var payload: [String: Any] = ["model": model.id, "prompt": prompt, "response_format": "b64_json"]
    if let ratio = options.aspectRatio, !ratio.isEmpty { payload["aspect_ratio"] = ratio }
    if let size = options.size, !size.isEmpty { payload["resolution"] = size }
    if !references.isEmpty { payload["input_references"] = references }
    return payload
}

private func parseOpenRouterChatImagesResponse(_ root: [String: Any], output: inout AssistantImages) throws {
    guard let choice = (root["choices"] as? [Any])?.first as? [String: Any] else {
        throw OpenRouterImagesError(message: formatOpenRouterImagesError(root["error"]) ?? "Provider returned no choices")
    }
    if let choiceError = formatOpenRouterImagesError(choice["error"]) ?? formatOpenRouterImagesError(root["error"]) {
        throw OpenRouterImagesError(message: choiceError)
    }
    if let reason = choice["finish_reason"] as? String, !reason.isEmpty, reason != "stop", reason != "end" {
        var message = "Provider finish_reason: \(reason)"
        if let native = readOpenRouterNativeFinishReason(choice), native != reason {
            message += " (native_finish_reason: \(native))"
        }
        throw OpenRouterImagesError(message: message)
    }
    guard let message = choice["message"] as? [String: Any] else { return }

    if let content = message["content"] as? String, !content.isEmpty {
        output.output.append(.text(TextContent(text: content)))
    }

    guard let images = message["images"] as? [Any] else {
        return
    }
    for case let image as [String: Any] in images {
        let imageUrl: String?
        if let string = image["image_url"] as? String {
            imageUrl = string
        } else if let object = image["image_url"] as? [String: Any] {
            imageUrl = object["url"] as? String
        } else {
            imageUrl = nil
        }
        guard let imageUrl, let parsed = parseDataImageUrl(imageUrl) else {
            continue
        }
        output.output.append(.image(parsed))
    }
}

private func parseOpenRouterImagesResponse(_ root: [String: Any], output: inout AssistantImages) throws {
    if let message = formatOpenRouterImagesError(root["error"]) {
        throw OpenRouterImagesError(message: message)
    }
    guard let entries = root["data"] as? [Any], !entries.isEmpty else {
        throw OpenRouterImagesError(message: "Provider returned no images")
    }
    var images: [ContentBlock] = []
    for case let entry as [String: Any] in entries {
        guard let data = entry["b64_json"] as? String, !data.isEmpty else { continue }
        if let image = parseDataImageUrl(data) {
            images.append(.image(image))
            continue
        }
        guard let type = (entry["media_type"] as? String).map(trimJavaScriptWhitespace),
              !type.isEmpty else {
            throw OpenRouterImagesError(message: "Provider returned an image without a media type")
        }
        images.append(.image(ImageContent(data: data, mimeType: type)))
    }
    guard !images.isEmpty else {
        throw OpenRouterImagesError(message: "Provider returned no inline image data")
    }
    output.output = images
}

private func formatOpenRouterImagesError(_ value: Any?) -> String? {
    guard let error = value as? [String: Any] else { return nil }
    if let message = error["message"] as? String {
        let trimmed = trimJavaScriptWhitespace(message)
        if !trimmed.isEmpty { return trimmed }
    }
    if let code = error["code"] as? String {
        let trimmed = trimJavaScriptWhitespace(code)
        if !trimmed.isEmpty { return "Provider error (\(trimmed))" }
    } else if let code = jsonNumber(error["code"]) {
        return "Provider error (\(javaScriptNumberText(code.doubleValue)))"
    }
    return nil
}

private func parseOpenRouterImagesUsage(
    _ rawUsage: [String: Any], model: ImageModel, allowDirectCostWithoutByok: Bool
) -> Usage {
    let promptTokens = tokenCount(rawUsage["prompt_tokens"]) ?? 0
    let outputTokens = tokenCount(rawUsage["completion_tokens"]) ?? 0
    let details = rawUsage["prompt_tokens_details"] as? [String: Any]
    let reportedCachedTokens = tokenCount(details?["cached_tokens"]) ?? 0
    let cacheWriteTokens = tokenCount(details?["cache_write_tokens"]) ?? 0
    let cacheReadTokens = cacheWriteTokens > 0 ? max(0, reportedCachedTokens - cacheWriteTokens) : reportedCachedTokens
    let input = max(0, promptTokens - cacheReadTokens - cacheWriteTokens)
    let completionDetails = rawUsage["completion_tokens_details"] as? [String: Any]
    let (sum, overflow) = (input + cacheReadTokens + cacheWriteTokens).addingReportingOverflow(outputTokens)
    var usage = Usage(
        input: input,
        output: outputTokens,
        cacheRead: cacheReadTokens,
        cacheWrite: cacheWriteTokens,
        reasoning: tokenCount(completionDetails?["reasoning_tokens"]) ?? 0,
        imageOutput: tokenCount(completionDetails?["image_tokens"]),
        totalTokens: max(overflow ? Int.max : sum, tokenCount(rawUsage["total_tokens"]) ?? 0)
    )
    calculateCost(model: model, usage: &usage)
    applyOpenRouterImageCost(rawUsage, allowDirectCostWithoutByok: allowDirectCostWithoutByok, usage: &usage)
    return usage
}

private func jsonNumber(_ value: Any?) -> NSNumber? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    return number
}

private func tokenCount(_ value: Any?) -> Int? {
    guard let number = jsonNumber(value)?.doubleValue, number.isFinite, number >= 0 else { return nil }
    return number >= Double(Int.max) ? Int.max : Int(number)
}

private func applyOpenRouterImageCost(
    _ rawUsage: [String: Any], allowDirectCostWithoutByok: Bool, usage: inout Usage
) {
    let byok: Bool
    if let flag = rawUsage["is_byok"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() {
        byok = flag.boolValue
    } else if allowDirectCostWithoutByok {
        byok = false
    } else {
        return
    }
    let details = rawUsage["cost_details"] as? [String: Any]
    let inferenceCost = details?["upstream_inference_cost"]
    // OpenRouter permits the two-part fallback only for an explicit JSON null.
    let fallback = inferenceCost is NSNull ? details : nil
    let reported = OpenRouterUsageAccounting(cost: jsonNumber(rawUsage["cost"])?.doubleValue,
        isBYOK: byok, costDetails: .init(upstreamInferenceCost: jsonNumber(inferenceCost)?.doubleValue,
            upstreamInferencePromptCost: jsonNumber(fallback?["upstream_inference_prompt_cost"])?.doubleValue,
            upstreamInferenceCompletionsCost: jsonNumber(fallback?["upstream_inference_completions_cost"])?.doubleValue))
    applyOpenRouterReportedCost(reported, usage: &usage)
}

private let imageDataURLPattern = try! NSRegularExpression(
    pattern: #"^data:([^;]+);base64,([^\r\n\u2028\u2029]+)\z"#)

private func parseDataImageUrl(_ value: String) -> ImageContent? {
    let string = value as NSString
    guard let match = imageDataURLPattern.firstMatch(in: value, range: NSRange(location: 0, length: string.length)) else {
        return nil
    }
    return ImageContent(data: string.substring(with: match.range(at: 2)), mimeType: string.substring(with: match.range(at: 1)))
}
