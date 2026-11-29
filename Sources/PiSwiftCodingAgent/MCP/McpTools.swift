import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftMCP

@available(*, deprecated, renamed: "PiSwiftMCP.MCP_OUTPUT_MAX_BYTES")
public let MCP_OUTPUT_MAX_BYTES = PiSwiftMCP.MCP_OUTPUT_MAX_BYTES

public func mcpToolExposure(_ exposure: McpExposure) -> ToolExposure {
    exposure == .codemode ? .deferred : ToolExposure(rawValue: exposure.rawValue) ?? .hidden
}

@available(*, deprecated, renamed: "PiSwiftMCP.createMcpToolName")
public func createMcpToolName(server: String, tool: String, isTaken: (String) -> Bool = { _ in false }) -> String {
    PiSwiftMCP.createMcpToolName(server: server, tool: tool, isTaken: isTaken)
}

@available(*, deprecated, renamed: "PiSwiftMCP.normalizeMcpInputSchema")
public func normalizeMcpInputSchema(_ schema: [String: Any]) -> [String: Any] {
    PiSwiftMCP.normalizeMcpInputSchema(schema)
}

public struct McpToolDetails: Sendable {
    public var server: String
    public var tool: String
    public var fullOutputPath: String?

    public init(server: String, tool: String, fullOutputPath: String? = nil) {
        self.server = server; self.tool = tool; self.fullOutputPath = fullOutputPath
    }

    public var value: AnyCodable {
        var fields: [String: Any] = ["server": server, "tool": tool]
        if let fullOutputPath { fields["fullOutputPath"] = fullOutputPath }
        return AnyCodable(fields)
    }
}

@available(*, deprecated, renamed: "PiSwiftMCP.McpOutputSaver")
public typealias McpOutputSaver = PiSwiftMCP.McpOutputSaver

public func saveMcpOutput(_ data: Data, extension fileExtension: String) async throws -> URL {
    let path = try writeOutputFile(prefix: "pi-mcp", extension: fileExtension, data: data)
    return URL(fileURLWithPath: path)
}

@available(*, deprecated, renamed: "PiSwiftMCP.limitMcpContent")
public func limitMcpContent(_ content: [ContentBlock], saveOutput: @escaping McpOutputSaver = saveMcpOutput) async -> (content: [ContentBlock], fullOutputPath: String?) {
    await PiSwiftMCP.limitMcpContent(content, saveOutput: saveOutput)
}

@available(*, deprecated, message: "Use PiSwiftMCP.createMcpResultSchema(_:).")
public func mcpResultSchema(_ structuredSchema: AnyCodable?) -> [String: AnyCodable] {
    PiSwiftMCP.createMcpResultSchema(structuredSchema?.value as? [String: Any]).mapValues(AnyCodable.init)
}

@available(*, deprecated, message: "Use PiSwiftMCP.toMcpModelContent(server:result:options:).")
public func mcpModelContent(server: String, blocks: [McpContent], readableResources: Bool = false,
                            saveOutput: McpOutputSaver = saveMcpOutput) async -> [ContentBlock] {
    await withoutActuallyEscaping(saveOutput) { saver in
        await PiSwiftMCP.toMcpModelContent(server: server, result: McpToolResult(content: blocks),
            options: McpModelContentOptions(saveOutput: saver,
                readResourceTool: readableResources ? READ_MCP_RESOURCE_TOOL : nil))
    }
}

public func convertMcpResult(server: String, tool: String, result: McpToolResult,
                             readableResources: Bool = false, saveOutput: @escaping PiSwiftMCP.McpOutputSaver = saveMcpOutput) async -> AgentToolResult {
    var converted = await PiSwiftMCP.toMcpModelContent(server: server, result: result,
        options: McpModelContentOptions(saveOutput: saveOutput,
            readResourceTool: readableResources ? READ_MCP_RESOURCE_TOOL : nil))
    if result.isError && !converted.contains(where: { if case .text(let text) = $0 { return !text.text.isEmpty }; return false }) {
        converted.append(.text(TextContent(text: "MCP tool \(server)/\(tool) returned an error")))
    }
    let limited = await limitMcpContent(converted, saveOutput: saveOutput)
    var scriptResult: [String: Any] = result.rawResult?.value as? [String: Any] ?? ["content": result.content.compactMap { value -> Any? in
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }]
    scriptResult.removeValue(forKey: "_meta")
    if let structuredContent = result.structuredContent { scriptResult["structuredContent"] = structuredContent.value }
    if result.isError { scriptResult["isError"] = true }
    return AgentToolResult(content: limited.content,
        details: McpToolDetails(server: server, tool: tool, fullOutputPath: limited.fullOutputPath).value,
        structuredContent: AnyCodable(scriptResult), isError: result.isError ? true : nil)
}

public func createMcpToolDefinition(server: String, tool: McpTool, name: String, exposure: McpExposure,
                                    namespace: ToolNamespace, timeoutMs: Int,
                                    getClient: @escaping @Sendable () async throws -> McpServerConnection,
                                    readableResources: @escaping @Sendable () async -> Bool = { false }) -> CustomTool {
    let title = tool.title ?? tool.annotations?.title
    let label = "\(server)/\(tool.name)"
    let parameters = PiSwiftMCP.normalizeMcpInputSchema(tool.inputSchema?.value as? [String: Any] ?? [:])
    let hints = tool.annotations
    let annotations: ToolAnnotations? = hints.flatMap { value in
        guard value.readOnlyHint != nil || value.destructiveHint != nil ||
                value.idempotentHint != nil || value.openWorldHint != nil else { return nil }
        return ToolAnnotations(readOnlyHint: value.readOnlyHint, destructiveHint: value.destructiveHint,
            idempotentHint: value.idempotentHint, openWorldHint: value.openWorldHint)
    }
    return CustomTool(name: name, label: label,
        description: tool.description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? tool.description! : (title ?? "MCP tool \(tool.name) from server \(server)"),
        parameters: parameters.mapValues(AnyCodable.init),
        execute: { _, params, onUpdate, _, signal in
            let client = try await getClient()
            let result = try await client.callTool(name: tool.name, arguments: params, signal: signal,
                                                   timeoutMs: timeoutMs, onProgress: { progress in
                let total = progress.total.map { "/\($0)" } ?? ""
                let message = progress.message ?? "Progress \(progress.progress)\(total)"
                onUpdate?(AgentToolResult(content: [.text(TextContent(text: message))],
                    details: McpToolDetails(server: server, tool: tool.name).value))
            })
            return await convertMcpResult(server: server, tool: tool.name, result: result,
                                          readableResources: await readableResources())
        },
        outputSchema: PiSwiftMCP.createMcpResultSchema(tool.outputSchema?.value as? [String: Any]).mapValues(AnyCodable.init), exposure: mcpToolExposure(exposure), namespace: namespace,
        annotations: annotations, defaultActive: exposure == .direct)
}
