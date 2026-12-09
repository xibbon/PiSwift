import Foundation
import PiSwiftSchema
import Testing
@testable import PiSwiftCodingAgent

@Suite struct MC4McpSchemaTests {
    private func bundledSchema() throws -> SchemaValue {
        let url = try #require(BundledConfigSchema.mcp.url)
        return try SchemaValue.parse(json: Data(contentsOf: url))
    }

    @Test func composedDocumentMatchesPublishedSchema() throws {
        let schema = try bundledSchema()
        #expect(schemaEqual(McpConfigSchema.document, schema))
        guard case .object(let root) = schema else {
            Issue.record("Expected an object for the bundled MCP schema")
            return
        }
        #expect(root["$schema"] == .string("https://json-schema.org/draft/2020-12/schema"))
        #expect(root["$id"] == .string("https://pi.dev/schemas/mcp.schema.json"))
    }

    @Test func validatesRepresentativeDocuments() throws {
        let validator = try compile(bundledSchema())
        let valid = try SchemaValue.parse(json: #"""
        {
          "$schema": "https://pi.dev/schemas/mcp.schema.json",
          "mcpServers": {
            "filesystem": {"command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", "."]},
            "docs": {
              "url": "https://example.com/mcp",
              "headers": {"Authorization": "Bearer ${DOCS_TOKEN}"},
              "oauth": {"clientId": "my-client", "callbackPort": 8765},
              "exposure": "deferred",
              "toolExposure": {"search": "direct", "delete_*": "hidden"}
            },
            "internal-tools": {"enabled": false}
          },
          "autoEnableCodemode": false
        }
        """#)
        #expect(validator.check(valid))
        let invalid = try SchemaValue.parse(json: #"{"mcpServers":{"server":{"command":42}}}"#)
        #expect(!validator.check(invalid))
    }

    @Test func documentExamplesPassThePublishedSchema() throws {
        // Each fenced JSON example from packages/coding-agent/docs/mcp.md at v1.8.0.
        let url = try #require(Bundle.module.url(
            forResource: "mcp-v180-doc-examples", withExtension: "json", subdirectory: "fixtures"
        ))
        guard case let .array(examples) = try SchemaValue.parse(json: Data(contentsOf: url)) else {
            Issue.record("Expected an array of MCP configuration examples")
            return
        }
        #expect(examples.count == 9)
        let validator = try compile(bundledSchema())
        for example in examples {
            #expect(validator.check(example), "\(example.stringify())")
        }
    }

    @Test func schemaAndLoaderHaveTheSameOverrideKeys() throws {
        let schema = try bundledSchema()
        let json = try #require(JSONSerialization.jsonObject(with: Data(schema.stringify().utf8)) as? [String: Any])
        let properties = try #require(json["properties"] as? [String: [String: Any]])
        let patterns = try #require(properties["mcpServers"]?["patternProperties"] as? [String: [String: Any]])
        let entries = try #require(patterns["^[A-Za-z0-9_-]+$"]?["anyOf"] as? [[String: Any]])
        let overrides = entries.filter { $0["required"] == nil }
        #expect(overrides.count == 1)
        let fields = try #require(overrides.first?["properties"] as? [String: Any])
        #expect(fields.keys.sorted() == mcpServerOverrideKeys.sorted())
    }

    @Test func schemaAgreesWithRuntimeOnTaggedEntries() throws {
        let validator = try compile(bundledSchema())
        func check(_ entry: [String: Any], schema: Bool, runtime: Bool) throws {
            let value = try SchemaValue(jsonObject: ["mcpServers": ["server": entry]])
            #expect(validator.check(value) == schema, "\(value.stringify())")
            let message = PiSwiftCodingAgent.validateMcpServerConfig(name: "server", value: entry)
            #if os(iOS)
            let accepted = runtime && entry["url"] != nil
            #else
            let accepted = runtime
            #endif
            #expect((message == nil) == accepted, "\(value.stringify()): \(message ?? "accepted")")
        }
        let url = "https://example.com/mcp"
        let valid: [[String: Any]] = [
            ["command": "npx", "args": ["-y", "server"], "env": ["KEY": "${KEY}"], "cwd": "./tools", "timeout": 30],
            ["type": "stdio", "command": "server", "description": "Local tools", "enabled": false],
            ["command": "server", "exposure": "codemode-deferred"],
            ["url": url, "headers": ["Authorization": "Bearer x"]],
            ["url": url, "oauth": ["clientRegistration": "auto"]],
            ["type": "streamable-http", "url": url, "auth": ["provider": "anthropic"]],
            ["url": url, "oauth": [
                "clientId": "client", "clientSecret": "${SECRET}", "callbackUrl": "http://127.0.0.1:8080/cb",
                "callbackPort": 8080, "scope": "read write", "clientName": "pi", "clientRegistration": "dcr",
                "authServerMetadataUrl": "https://example.okta.com/.well-known/openid-configuration",
            ] as [String: Any]],
            ["url": url, "exposure": "hidden", "toolExposure": ["get_*": "direct"]],
            ["command": "server", "protocol": "auto"], ["url": url, "protocol": "2026-07-28"],
        ]
        for entry in valid { try check(entry, schema: true, runtime: true) }
        let invalid: [[String: Any]] = [
            ["command": "server", "exposure": "codemod"],
            ["command": "server", "timeout": 0],
            ["command": "server", "toolExposure": ["tool": "everywhere"]],
            ["command": "server", "args": "-y server"],
            ["command": "server", "env": ["A\nB": 42]],
            ["type": "sse", "url": "https://example.com/sse"],
            ["url": "ftp://example.com/mcp"], ["url": "https://"],
            ["url": url, "auth": ["provider": ""]],
            ["url": url, "oauth": ["callbackPort": 0]],
            ["url": url, "oauth": ["callbackUrl": "http://example.com/cb"]],
            ["url": url, "oauth": ["callbackUrl": "http://localhost/cb?x=1"]],
            ["url": url, "oauth": ["clientName": ""]], ["url": url, "oauth": ["clientName": "  "]],
            ["url": url, "oauth": ["clientRegistration": "manual"]],
            ["url": url, "oauth": ["authServerMetadataUrl": "http://example.com/metadata"]],
            ["command": "server", "protocol": "legacy"], ["url": url, "protocol": NSNull()],
        ]
        for entry in invalid { try check(entry, schema: false, runtime: false) }
        try check(["command": "server", "exposur": "direct"], schema: false, runtime: true)
        try check(["url": "HTTPS://example.com/mcp"], schema: false, runtime: true)
        try check(["url": url, "command": "server"], schema: false, runtime: true)
        try check(["url": "http://example.com/mcp", "auth": ["provider": "corp"]], schema: true, runtime: false)

        #expect(validator.check(.object([:])))
        for document in [
            #"{"mcpSevers":{"server":{"command":"server"}}}"#,
            #"{"autoEnableCodeMode":true}"#,
            #"{"mcpServers":{"bad name":{"command":"server"}}}"#,
        ] {
            let value = try SchemaValue.parse(json: document)
            #expect(!validator.check(value), "\(document)")
        }
    }
}
