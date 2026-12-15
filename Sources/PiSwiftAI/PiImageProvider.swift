import Foundation

private let piImageLabel = "Pi Image"

private struct PiImageError: Error, LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

private func parsePiImageOutput(_ value: Any?) throws -> [ContentBlock] {
    guard let array = value as? [Any] else {
        throw PiImageError(message: "\(piImageLabel) returned an unexpected response")
    }
    return try array.enumerated().map { index, item in
        guard let dict = item as? [String: Any] else {
            throw PiImageError(message: "\(piImageLabel) returned an invalid output block at index \(index)")
        }
        guard let type = dict["type"] as? String else {
            throw PiImageError(message: "\(piImageLabel) returned an unknown output block type at index \(index)")
        }
        switch type {
        case "text":
            guard let text = dict["text"] as? String else {
                throw PiImageError(message: "\(piImageLabel) returned an invalid text block at index \(index)")
            }
            return .text(TextContent(text: text))
        case "image":
            guard let data = dict["data"] as? String, !data.isEmpty,
                  let mimeType = dict["mimeType"] as? String, !mimeType.isEmpty else {
                throw PiImageError(message: "\(piImageLabel) returned an invalid image block at index \(index)")
            }
            return .image(ImageContent(data: data, mimeType: mimeType))
        default:
            throw PiImageError(message: "\(piImageLabel) returned an unknown output block type at index \(index)")
        }
    }
}

private func buildPiImagePayload(
    model: ImageModel,
    context: ImagesContext,
    options: ImagesOptions
) -> OrderedJSON {
    let inputBlocks: [OrderedJSON] = context.input.compactMap { block in
        switch block {
        case .text(let text):
            var entries: [(String, OrderedJSON)] = [("type", .string("text")), ("text", .string(text.text))]
            if let sig = text.textSignature { entries.append(("textSignature", .string(sig))) }
            return .object(entries)
        case .image(let image):
            return .object([
                ("type", .string("image")),
                ("data", .string(image.data)),
                ("mimeType", .string(image.mimeType)),
            ])
        case .thinking, .toolCall:
            return nil
        }
    }

    var optionEntries: [(String, OrderedJSON)] = []
    if let aspectRatio = options.aspectRatio {
        optionEntries.append(("aspectRatio", .string(aspectRatio)))
    }
    if let size = options.size {
        optionEntries.append(("size", .string(size)))
    }
    if let sessionId = options.sessionId {
        optionEntries.append(("sessionId", .string(sessionId)))
    }
    if let metadata = options.metadata {
        optionEntries.append(("metadata", OrderedJSON.fromFoundation(metadata.mapValues(\.value))))
    }

    var rootEntries: [(String, OrderedJSON)] = [
        ("model", .string(model.id)),
        ("context", .object([("input", .array(inputBlocks))])),
    ]
    if !optionEntries.isEmpty {
        rootEntries.append(("options", .object(optionEntries)))
    }
    return .object(rootEntries)
}

/// Image generation through pi's canonical `POST <baseUrl>/image` protocol.
public func generateImagesPiImage(
    model: ImageModel,
    context: ImagesContext,
    options: ImagesOptions? = nil
) async -> AssistantImages {
    let opts = options ?? ImagesOptions()
    var output = AssistantImages(
        api: model.api,
        provider: model.provider,
        model: model.id,
        output: [],
        stopReason: .stop
    )

    do {
        guard model.api == .piImage else {
            throw PiImageError(message: "Unsupported image API: \(model.api.rawValue)")
        }
        let hasInputImages = context.input.contains {
            if case .image = $0 { return true }
            return false
        }
        if hasInputImages && !model.input.contains(.image) {
            throw PiImageError(message: "\(piImageLabel) model \(model.id) does not support image input")
        }

        let base = model.baseUrl.replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression) + "/"
        guard let baseURL = URL(string: base), baseURL.scheme != nil,
              let url = URL(string: "image", relativeTo: baseURL)?.absoluteURL else {
            throw PiImageError(message: "Invalid image base URL: \(model.baseUrl)")
        }

        let payload = buildPiImagePayload(model: model, context: context, options: opts)
        let rawBody = Data(payload.serialized(escapeSlashes: false).utf8)
        let response = try await postJsonRequest(
            label: piImageLabel,
            url: { url },
            model: model,
            options: opts,
            defaultMaxRetries: 2,
            allowFragments: true,
            useStatusErrorMessage: false,
            onResponse: { opts.onResponse?($0) },
            body: { try await transformPayload(opts.onPayload, data: rawBody) }
        )

        guard let body = response.value as? [String: Any] else {
            throw PiImageError(message: "\(piImageLabel) returned an unexpected response")
        }
        if let responseId = body["responseId"] as? String, !responseId.isEmpty {
            output.responseId = responseId
        }
        if let usage = parsePiUsage(body["usage"], model: model) {
            output.usage = usage
        }
        output.output = try parsePiImageOutput(body["output"])
        return output
    } catch {
        output.output = []
        output.stopReason = opts.signal?.isCancelled == true || Task.isCancelled ? .aborted : .error
        output.errorMessage = (error as? JsonRequestHTTPError)?.formattedMessage() ?? providerErrorWithCause(error)
        return output
    }
}
