import Foundation
import PiSwiftMCP
import PiSwiftSchema
import Testing

struct McpConfigSchemaParityTests {
    // Extracted from v1.8.0 packages/coding-agent/schemas/mcp.schema.json:
    // $defs.McpOAuth and the first two mcpServers.patternProperties branches.
    // The fixture omits only the application fields auth, exposure, and toolExposure.
    @Test func matchesPublishedEntryPropertiesAndOAuthDefinition() throws {
        let fixture = try #require(Bundle.module.url(
            forResource: "shared-config-projection-v1.8.0", withExtension: "json", subdirectory: "fixtures"
        ))
        let snapshot = try object(SchemaValue.parse(json: Data(contentsOf: fixture)))
        // Apply the coding-agent annotations to the shared Swift schemas.
        var oauth = try annotate(McpConfigSchemas.oauth, [
            "clientSecret": (
                "As configured; the application decides whether it may reference variables.",
                "May reference environment variables (${NAME}) or run a command (!cmd)."
            ),
            "clientName": (
                "client_name sent with dynamic client registration. Default: the application's name.",
                "client_name sent with dynamic client registration, for servers that only accept known clients. " +
                "Default: pi."
            ),
            "clientRegistration": (
                "How the application identifies itself without clientId.",
                "How pi identifies itself without clientId. auto (default): pi's Client ID Metadata Document on " +
                "pi.dev when the authorization server supports it, otherwise dynamic client registration; with " +
                "clientName or a callbackUrl other than /callback on localhost or 127.0.0.1, always dynamic " +
                "client registration. dcr: always dynamic client registration. cimd: always the document; " +
                "cannot be combined with clientId or clientName, and callbackUrl must be /callback on " +
                "localhost or 127.0.0.1."
            ),
        ])
        let oauthDescription = try #require(oauth["description"])
        #expect(oauthDescription == .string("OAuth client settings for servers that do not support dynamic client registration."))
        oauth["description"] = nil

        let baseDescriptions: Descriptions = [
            "description": (
                "What the server offers, in a sentence.",
                "What the server offers, in a sentence. Lists the server in the system prompt, ranks its tools " +
                "in tool search, and is returned by codemode's describeNamespace()."
            ),
            "timeout": (
                "Per-request timeout in seconds.",
                "Per-request timeout in seconds. Progress notifications from the server reset it."
            ),
        ]
        var stdioDescriptions = baseDescriptions
        stdioDescriptions["command"] = (
            "One executable, not a shell command string; its arguments go in args.",
            "One executable, not a shell command string; its arguments go in args. A leading ~/ names the home directory."
        )
        stdioDescriptions["env"] = (
            "Added to the environment. The application decides whether values may reference variables (${NAME}).",
            "Added to the server's environment. Values may reference environment variables (${NAME}) or run a command (!cmd)."
        )
        stdioDescriptions["cwd"] = (
            "The application decides what relative paths resolve against.",
            "Relative paths resolve against the session working directory."
        )
        let stdio = try annotate(McpConfigSchemas.stdioServer, stdioDescriptions)

        var httpDescriptions = baseDescriptions
        httpDescriptions["headers"] = (
            "Sent with every request. The application decides whether values may reference variables.",
            "Sent with every request. Values may reference environment variables (${NAME}) or run a command (!cmd)."
        )
        var http = try annotate(McpConfigSchemas.httpServer, httpDescriptions)
        var httpProperties = try object(http["properties"])
        #expect(httpProperties["oauth"] == McpConfigSchemas.oauth)
        httpProperties["oauth"] = .object(["$ref": .string("#/$defs/McpOAuth"), "description": oauthDescription])
        http["properties"] = .object(httpProperties)
        #expect(http["description"] == .string("A server reached over Streamable HTTP."))
        http["description"] = .string("A server reached over streamable HTTP.")

        let composed = SchemaValue.object(["oauth": .object(oauth), "stdio": .object(stdio), "http": .object(http)])
        #expect(composed.stringify() == SchemaValue.object(snapshot).stringify())
    }

    private typealias Descriptions = [String: (shared: String, published: String)]

    private func annotate(_ value: SchemaValue, _ descriptions: Descriptions) throws -> SchemaObject {
        var schema = try object(value)
        var properties = try object(schema["properties"])
        for (name, description) in descriptions {
            var field = try object(properties[name])
            #expect(field["description"] == .string(description.shared))
            field["description"] = .string(description.published)
            if name == "timeout" {
                #expect(field["default"] == nil)
                field["default"] = .number(60)
            }
            properties[name] = .object(field)
        }
        schema["properties"] = .object(properties)
        return schema
    }

    private func object(_ value: SchemaValue?) throws -> SchemaObject {
        guard case .object(let object) = value else { throw SchemaJSONError.invalidJSON }
        return object
    }
}
