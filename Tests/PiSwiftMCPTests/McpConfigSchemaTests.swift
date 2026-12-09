import Foundation
import PiSwiftMCP
import PiSwiftSchema
import Testing

struct McpConfigSchemaTests {
    @Test func agreesWithRuntimeOnSharedFields() throws {
        let stdio = try compile(McpConfigSchemas.stdioServer)
        let http = try compile(McpConfigSchemas.httpServer)
        let validStdio: [[String: Any]] = [
            ["command": "npx", "args": ["-y", "server"], "env": ["KEY": "value"], "cwd": "./tools"],
            ["type": "stdio", "command": "server", "description": "Local tools", "enabled": false, "timeout": 30],
        ]
        let url = "https://example.com/mcp"
        let validHttp: [[String: Any]] = [
            ["url": url, "headers": ["Authorization": "Bearer x"]],
            ["type": "streamable-http", "url": url],
            ["url": url, "oauth": [
                "clientId": "client", "clientSecret": "secret", "callbackUrl": "http://127.0.0.1:8080/cb",
                "callbackPort": 8080, "scope": "read write", "clientName": "app", "clientRegistration": "dcr",
                "authServerMetadataUrl": "https://example.okta.com/.well-known/openid-configuration",
            ]],
        ]
        for entry in validStdio {
            let value = try SchemaValue(jsonObject: entry)
            #expect(stdio.check(value))
            guard case .stdio = validateMcpServerConfig(name: "server", value: entry) else {
                Issue.record("Expected stdio for \(entry)")
                continue
            }
        }
        for entry in validHttp {
            let value = try SchemaValue(jsonObject: entry)
            #expect(http.check(value))
            guard case .http = validateMcpServerConfig(name: "server", value: entry) else {
                Issue.record("Expected HTTP for \(entry)")
                continue
            }
        }

        let invalidStdio: [[String: Any]] = [
            ["command": "server", "timeout": 0], ["command": "server", "args": "-y server"],
            ["command": "server", "env": ["KEY": 42]],
        ]
        let invalidHttp: [[String: Any]] = [
            ["url": "ftp://example.com/mcp"], ["url": "https://"], ["url": url, "oauth": ["callbackPort": 0]],
            ["url": url, "oauth": ["callbackUrl": "http://example.com/cb"]],
            ["url": url, "oauth": ["callbackUrl": "http://localhost/cb?x=1"]],
            ["url": url, "oauth": ["clientName": "  "]], ["url": url, "oauth": ["clientRegistration": "manual"]],
            ["url": url, "oauth": ["authServerMetadataUrl": "http://example.com/metadata"]],
        ]
        for (schema, entries) in [(stdio, invalidStdio), (http, invalidHttp)] {
            for entry in entries {
                let value = try SchemaValue(jsonObject: entry)
                #expect(!schema.check(value))
                guard case .invalid = validateMcpServerConfig(name: "server", value: entry) else {
                    Issue.record("Expected rejection for \(entry)")
                    continue
                }
            }
        }
    }

    @Test func rejectsUnknownFieldsAndSupportsHostComposition() throws {
        let entry = ["command": "server", "exposure": "direct"]
        let value = try SchemaValue(jsonObject: entry)
        let stdio = try compile(McpConfigSchemas.stdioServer)
        #expect(!stdio.check(value))
        guard case .stdio(let validated) = validateMcpServerConfig(name: "server", value: entry) else {
            Issue.record("Expected the runtime to accept the host field")
            return
        }
        #expect(validated.fields["exposure"] as? String == "direct")

        let properties = McpConfigSchemas.stdioServerProperties + McpConfigSchemas.serverBaseProperties
        let hostSchema = SchemaBuilder.obj(properties + [.init("exposure", SchemaBuilder.opt(SchemaBuilder.str()))])
        let host = try compile(hostSchema)
        #expect(host.check(value))
    }
}
