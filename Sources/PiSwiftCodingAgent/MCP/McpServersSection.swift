import Foundation
import PiSwiftAI
import PiSwiftMCP

public let MCP_SERVERS_SECTION = "mcp_servers"
public let MAX_SERVERS_SECTION_CHARS = 4096
private let maxServerDescriptionChars = 250

/// Data for the MCP server section, including instructions from initialization.
public struct McpServerListing: Sendable {
    public var entry: McpServerEntry
    public var instructions: String?

    public init(entry: McpServerEntry, instructions: String? = nil) {
        self.entry = entry
        self.instructions = instructions
    }
}

func configuredMcpExposures(_ entry: McpServerEntry) -> Set<McpExposure> {
    Set([entry.config.effectiveExposure] + Array((entry.config.toolExposure ?? [:]).values))
}

func hasIndirectTools(_ entry: McpServerEntry) -> Bool {
    let exposures = configuredMcpExposures(entry)
    return exposures.contains(.codemode) || exposures.contains(.deferred)
}

func serverNamespace(_ entry: McpServerEntry, instructions: String? = nil) -> ToolNamespace {
    let description = mcpListingSummary(entry, instructions: instructions)
    return ToolNamespace(name: PiSwiftMCP.mcpNamespace(entry.name),
        description: description.isEmpty ? nil : description, instructions: instructions,
        aliases: [entry.name])
}

/// Use the same one-line summary in the MCP and codemode sections.
func mcpListingSummary(_ entry: McpServerEntry, instructions: String?,
                       maxUnits: Int = maxServerDescriptionChars) -> String {
    let summary = mcpServerSummary(description: entry.config.description, instructions: instructions)
    if summary.utf16.count <= maxUnits { return summary }
    guard maxUnits > 1 else { return "" }
    // The summary already has no leading whitespace. Trim the new end after cutting it.
    return trimJavaScriptWhitespace(sliceHead(summary, maxUnits - 1)) + "…"
}

/// Render the enabled servers with an indirect configured exposure.
public func renderServersSection(_ servers: [McpServerListing]) -> String? {
    let listed = servers.filter {
        $0.entry.config.isEnabled && hasIndirectTools($0.entry)
    }.sorted { $0.entry.name.localizedCompare($1.entry.name) == .orderedAscending }
    guard !listed.isEmpty else { return nil }
    let reaches = listed.map { configuredMcpExposures($0.entry).contains(.codemode) ? "codemode" : "tool_search" }
    var intro = "MCP servers whose tools are not declared to you."
    if reaches.contains("codemode") { intro += " Call the tools of `codemode` servers from codemode scripts." }
    if reaches.contains("tool_search") { intro += " Load the tools of `tool_search` servers with `tool_search`." }
    let heads = zip(listed, reaches).map { "- \(mcpNamespace($0.0.entry.name)) (\($0.1))" }
    func omitted(_ count: Int) -> [String] {
        count > 0 ? ["- … \(count) more server\(count == 1 ? "" : "s"); find their tools with api()"] : []
    }
    func size(_ kept: Int) -> Int {
        ([intro] + Array(heads.prefix(kept)) + omitted(listed.count - kept)).joined(separator: "\n").utf16.count
    }
    var kept = listed.count
    while kept > 0 && size(kept) > MAX_SERVERS_SECTION_CHARS { kept -= 1 }
    let perServer = kept == 0 ? 0 : min(maxServerDescriptionChars, (MAX_SERVERS_SECTION_CHARS - size(kept)) / kept - 2)
    let lines = listed.prefix(kept).enumerated().map { index, server in
        let text = mcpListingSummary(server.entry, instructions: server.instructions, maxUnits: perServer)
        return text.isEmpty ? heads[index] : "\(heads[index]): \(text)"
    }
    return ([intro] + lines + omitted(listed.count - kept)).joined(separator: "\n")
}

/// Match declared reach words against server names, namespaces, aliases, and owned tools.
func mcpReachNeedsServer(_ reach: ToolReach, server: String, tools: [ToolInfo] = []) -> Bool {
    guard case .words(let words) = reach else { return true }
    func folded(_ name: String) -> String {
        String(decoding: name.lowercased().utf8.filter { (97...122).contains($0) || (48...57).contains($0) },
               as: UTF8.self)
    }
    let namespace = folded(mcpNamespace(server))
    if words.contains(where: { folded($0).contains(namespace) }) { return true }

    // Custom reaching tools can supply an exact alias or an owned tool name.
    var names = [server]
    for tool in tools {
        names.append(tool.name)
        if let namespace = tool.namespace {
            names.append(namespace.name)
            names.append(contentsOf: namespace.aliases ?? [])
        }
    }
    let variants = Set(names.flatMap { [$0, toCodemodeIdentifier($0)] }.filter { !$0.isEmpty })
    return !variants.isDisjoint(with: words)
}
