import Foundation
import PiSwiftMCP
import Testing
@testable import PiSwiftCodingAgent

struct MC4McpConfigTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func addAndLoadKeepEachProtocolSetting() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("mcp.json")
        let modes: [McpProtocolMode?] = [nil, .auto, .stateless20260728]
        for (index, mode) in modes.enumerated() {
            let config = McpServerConfig(type: "streamable-http", url: "https://example.org/mcp", protocolMode: mode)
            try addMcpServerConfig(path: path, name: "http\(index)", config: config)
            #if !os(iOS)
            try addMcpServerConfig(path: path, name: "stdio\(index)", config: .init(command: "fixture", protocolMode: mode))
            #endif
        }
        let data = try Data(contentsOf: path)
        let document = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(document["$schema"] == nil)
        let servers = try #require(document["mcpServers"] as? [String: [String: Any]])
        let loaded = loadMcpConfig(agentDir: root, cwd: root, projectTrusted: false)
        #expect(loaded.errors.isEmpty)
        for (index, mode) in modes.enumerated() {
            var names = ["http\(index)"]
            #if !os(iOS)
            names.append("stdio\(index)")
            #endif
            for name in names {
                let fields = try #require(servers[name])
                #expect(fields["protocolMode"] == nil)
                #expect(fields.keys.contains("protocol") == (mode != nil))
                #expect(fields["protocol"] as? String == mode?.rawValue)
                let entry = try #require(loaded.servers.first { $0.name == name })
                #expect(entry.config.protocolMode == mode)
            }
            #expect(servers["http\(index)"]?["type"] as? String == "streamable-http")
        }
    }

    @Test func extensionRegistrationKeepsTheProtocolSetting() throws {
        let api = HookAPI(hookPath: "<inline:mcp>")
        let registry = try #require(api.mcpServerRegistry)
        for mode: McpProtocolMode? in [nil, .auto, .stateless20260728] {
            try api.registerMcpServer("docs", config: .init(url: "https://example.org/mcp", protocolMode: mode))
            let server = try #require(registry.get("docs"))
            #expect(server.config.protocolMode == mode)
            #expect(server.extensionPath == "<inline:mcp>")
        }
    }

    @Test func projectOverrideKeepsTheBaseProtocolAndCannotSetIt() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent(".pi")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let projectFile = project.appendingPathComponent("mcp.json")
        try addMcpServerConfig(path: root.appendingPathComponent("mcp.json"), name: "docs",
                               config: .init(url: "https://example.org/mcp", protocolMode: .stateless20260728))
        try updateMcpServerConfig(path: projectFile, name: "docs", patch: .init(enabled: false), override: true)
        let merged = loadMcpConfig(agentDir: root, cwd: root, projectTrusted: true)
        #expect(merged.errors.isEmpty)
        let entry = try #require(merged.servers.first)
        #expect(entry.config.protocolMode == .stateless20260728)
        #expect(entry.config.enabled == false)
        #expect(entry.override == projectFile.path)

        let invalid = #"{"mcpServers":{"docs":{"protocol":"auto","enabled":false}}}"#
        try Data(invalid.utf8).write(to: projectFile)
        let rejected = loadMcpConfig(agentDir: root, cwd: root, projectTrusted: true)
        #expect(rejected.errors == ["\(projectFile.path): server \"docs\": an override can only set enabled, exposure, toolExposure"])
        let base = try #require(rejected.servers.first)
        #expect(base.config.protocolMode == .stateless20260728)
        #expect(base.config.isEnabled)
        #expect(base.override == nil)
    }

    @Test func invalidProtocolReportsTheFullPathBeforeExposure() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("mcp.json")
        for invalid in [#""legacy""#, "null", "true", "42", "{}"] {
            let document = #"{"mcpServers":{"docs":{"url":"https://example.org","exposure":false,"protocol":\#(invalid)}}}"#
            try Data(document.utf8).write(to: path)
            let loaded = loadMcpConfig(agentDir: root, cwd: root, projectTrusted: false)
            #expect(loaded.errors == ["\(path.path): server \"docs\": protocol must be \"auto\" or \"2026-07-28\""])
            #expect(loaded.servers.isEmpty)
        }
    }

    @Test func patchKeepsSchemaProtocolUnknownFieldsAndKeyOrder() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("mcp.json")
        let original = """
        {
          "$schema": "https://pi.dev/schemas/mcp.schema.json",
          "mcpServers": {
            "docs": {
              "url": "https://example.org",
              "protocol": "2026-07-28",
              "extensionField": "kept",
              "enabled": true,
              "description": "Docs"
            }
          },
          "autoEnableCodemode": true
        }

        """
        try Data(original.utf8).write(to: path)
        let loaded = loadMcpConfig(agentDir: root, cwd: root, projectTrusted: false)
        #expect(loaded.errors.isEmpty)
        #expect(loaded.servers.map(\.name) == ["docs"])
        #expect(loaded.servers.first?.config.protocolMode == .stateless20260728)
        try updateMcpServerConfig(path: path, name: "docs", patch: .init(enabled: false))
        let expected = original.replacingOccurrences(of: #""enabled": true"#, with: #""enabled": false"#)
        #expect(try String(contentsOf: path, encoding: .utf8) == expected)
    }
}
