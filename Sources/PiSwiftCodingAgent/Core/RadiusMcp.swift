import Foundation
import PiSwiftMCP

/// Change to the global `mcp.json` that points the Radius MCP server at a Radius login.
public struct RadiusMcpServerPlan: Sendable, Equatable {
    public var mcpPath: URL
    public var name: String
    public var config: McpServerConfig

    public init(mcpPath: URL, name: String, config: McpServerConfig) {
        self.mcpPath = mcpPath
        self.name = name
        self.config = config
    }
}

/// The global `mcp.json` entry that makes the Radius MCP server use the login of `providerId`,
/// adding the server when missing, or `nil` when a global server already uses that login.
public func planRadiusMcpServer(
    providerId: String,
    agentDir: URL,
    cwd: URL
) -> RadiusMcpServerPlan? {
    func normalizeUrl(_ url: String) -> String {
        url.replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression)
    }

    let loaded = loadMcpConfig(agentDir: agentDir, cwd: cwd, projectTrusted: false)
    let servers = loaded.servers
    let targetUrl = normalizeUrl(RADIUS_MCP_URL)

    let existing = servers.first { entry in
        guard let url = entry.config.url else { return false }
        return normalizeUrl(url) == targetUrl
    }
    if let existing, existing.config.auth?.provider == providerId {
        return nil
    }

    var name = existing?.name ?? "radius"
    if existing == nil {
        let namespaces = Set(servers.map { PiSwiftMCP.mcpNamespace($0.name) })
        var suffix = 1
        while namespaces.contains(PiSwiftMCP.mcpNamespace(name)) {
            name = suffix == 1 ? "radius-mcp" : "radius-mcp-\(suffix)"
            suffix += 1
        }
    }

    var config: McpServerConfig
    if let existing {
        config = existing.config
        config.auth = McpServerAuthConfig(provider: providerId)
    } else {
        config = McpServerConfig(url: RADIUS_MCP_URL, auth: McpServerAuthConfig(provider: providerId))
    }
    // `auth` replaces the MCP OAuth sign-in.
    config.oauth = nil

    return RadiusMcpServerPlan(
        mcpPath: agentDir.appendingPathComponent("mcp.json"),
        name: name,
        config: config
    )
}
