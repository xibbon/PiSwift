import Foundation
import PiSwiftAI

/// Options for model-facing MCP result content.
public struct McpModelContentOptions: Sendable {
    /// Saves binary resources that the model cannot read inline.
    public var saveOutput: McpOutputSaver?
    /// Names the tool that can read resource links.
    public var readResourceTool: String?

    public init(saveOutput: McpOutputSaver? = nil, readResourceTool: String? = nil) {
        self.saveOutput = saveOutput
        self.readResourceTool = readResourceTool
    }
}

/// Convert an MCP result to text and images for a model, before output limiting.
/// When there are no content blocks, structured content becomes JSON text.
public func toMcpModelContent(
    server: String,
    result: McpToolResult,
    options: McpModelContentOptions = .init()
) async -> [ContentBlock] {
    guard !result.content.isEmpty else {
        guard let structuredContent = result.structuredContent else { return [] }
        let json = OrderedJSON.fromFoundation(structuredContent.value)
        return [.text(TextContent(text: mcpModelPrettyJSON(json)))]
    }
    var converted: [ContentBlock] = []
    for block in result.content {
        converted += await mcpBlockToModelContent(server: server, block: block, options: options)
    }
    return converted
}

private func mcpBlockToModelContent(
    server: String,
    block: McpContent,
    options: McpModelContentOptions
) async -> [ContentBlock] {
    if block.type == "resource_link" {
        let details = [block.mimeType, block.size.map(mcpModelFormatSize)].compactMap { $0 }
        let detail = details.isEmpty ? "" : " (\(details.joined(separator: ", ")))"
        let description = block.description.map { ": \($0)" } ?? ""
        let read = options.readResourceTool.flatMap { tool in
            tool.isEmpty ? nil : ". Read it with \(tool) (server \"\(server)\")"
        } ?? ""
        return [.text(TextContent(text: "[Resource \(block.uri ?? "") \"\(block.title ?? block.name ?? "")\"\(detail)\(description)\(read)]"))]
    }
    if block.type == "resource", let resource = block.resource, let blob = resource.blob,
       !(resource.mimeType?.hasPrefix("image/") ?? false),
       let data = Data(base64Encoded: blob, options: .ignoreUnknownCharacters) {
        if mcpModelIsTextMimeType(resource.mimeType) {
            return [.text(TextContent(text: String(decoding: data, as: UTF8.self)))]
        }
        guard let saveOutput = options.saveOutput else {
            return toLlmContent(McpToolResult(content: [block]))
        }
        let kind = "\(resource.mimeType ?? "unknown type"), \(mcpModelFormatSize(data.count))"
        let message: String
        do {
            let url = try await saveOutput(data, mcpModelExtension(of: resource.uri))
            message = "[Binary resource \(resource.uri) (\(kind)) saved to \(url.path)]"
        } catch {
            message = "[Binary resource \(resource.uri) (\(kind)) could not be saved: \(error.localizedDescription)]"
        }
        return [.text(TextContent(text: message))]
    }
    return toLlmContent(McpToolResult(content: [block]))
}

private func mcpModelFormatSize(_ bytes: Int) -> String {
    if bytes < 1024 { return "\(bytes)B" }
    if bytes < 1024 * 1024 { return String(format: "%.1fKB", Double(bytes) / 1024) }
    return String(format: "%.1fMB", Double(bytes) / (1024 * 1024))
}

private func mcpModelIsTextMimeType(_ mimeType: String?) -> Bool {
    guard let mimeType else { return false }
    let type = mimeType.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0]
        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return type.hasPrefix("text/") || type == "application/json" ||
        type.hasSuffix("+json") || type.hasSuffix("+xml")
}

private func mcpModelExtension(of uri: String) -> String {
    let path = URL(string: uri)?.path ?? uri
    guard let range = path.range(of: #"\.[A-Za-z0-9]{1,8}$"#, options: .regularExpression) else {
        return ".bin"
    }
    return String(path[range])
}

private func mcpModelPrettyJSON(_ value: OrderedJSON, depth: Int = 0) -> String {
    let indent = String(repeating: "  ", count: depth)
    let childIndent = indent + "  "
    switch value {
    case .array(let values):
        guard !values.isEmpty else { return "[]" }
        return "[\n" + values.map { childIndent + mcpModelPrettyJSON($0, depth: depth + 1) }
            .joined(separator: ",\n") + "\n\(indent)]"
    case .object(let pairs):
        guard !pairs.isEmpty else { return "{}" }
        return "{\n" + pairs.map { key, entry in
            childIndent + OrderedJSON.string(key).serialized(escapeSlashes: false) + ": " +
                mcpModelPrettyJSON(entry, depth: depth + 1)
        }.joined(separator: ",\n") + "\n\(indent)}"
    default:
        return value.serialized(escapeSlashes: false)
    }
}
