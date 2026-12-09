import PiSwiftMCP
import PiSwiftSchema

/// Editor schema for the coding agent's mcp.json file.
public enum McpConfigSchema {
    private typealias B = SchemaBuilder
    private typealias Property = SchemaBuilder.Property

    // Keep the shared validation rules and property order when adding editor guidance.
    private static func annotated(_ properties: [Property], with annotations: [String: SchemaObject]) -> [Property] {
        properties.map { property in
            guard let additions = annotations[property.name], case .object(var fields) = property.schema else {
                return property
            }
            for (key, value) in additions { fields[key] = value }
            let schema = SchemaValue.object(fields)
            return property.isOptional ? Property(property.name, B.opt(schema)) : Property(property.name, schema)
        }
    }

    private static let exposure: SchemaValue = {
        let modes = McpExposure.allCases.map { mode -> SchemaValue in
            let description = switch mode {
            case .codemode: "Callable from codemode scripts, but not declared to the model (default)."
            case .deferred: "Not declared to the model until tool_search loads it; then called directly."
            case .direct: "Declared to the model like a built-in tool."
            case .hidden: "Registered but unreachable."
            }
            return B.lit(.string(mode.rawValue), ["description": .string(description)])
        }
        return B.union(modes + [B.lit(.string("codemode-deferred"), [
            "deprecated": .bool(true), "description": .string("Alias for \"codemode\"."),
        ])])
    }()

    private static func exposureReference(_ description: String, defaultMode: McpExposure? = nil) -> SchemaValue {
        var fields: SchemaObject = ["$ref": .string("#/$defs/McpExposure"), "description": .string(description)]
        if let defaultMode { fields["default"] = .string(defaultMode.rawValue) }
        return .object(fields)
    }

    private static let toolExposure = Property("toolExposure", B.opt(B.map(exposureReference("How tools reach the model."), [
        "description": .string(
            "Exposure of single tools, overriding `exposure`. Keys are tool names as the server offers them, " +
            "or patterns where `*` matches any characters. An exact name wins over patterns; among patterns, " +
            "the first match wins. hidden removes tools, so \"exposure\": \"hidden\" with overrides for a few " +
            "tools exposes only those."
        ),
    ])))

    private static let common = annotated(McpConfigSchemas.serverBaseProperties, with: [
        "description": ["description": .string(
            "What the server offers, in a sentence. Lists the server in the system prompt, ranks its tools " +
            "in tool search, and is returned by codemode's describeNamespace()."
        )],
        "timeout": ["default": .number(60), "description": .string(
            "Per-request timeout in seconds. Progress notifications from the server reset it."
        )],
    ]) + [
        Property("exposure", B.opt(exposureReference("How the server's tools reach the model.", defaultMode: .codemode))),
        toolExposure,
    ]

    private static let oauth = B.obj(annotated(McpConfigSchemas.oauthProperties, with: [
        "clientSecret": ["description": .string("May reference environment variables (${NAME}) or run a command (!cmd).")],
        "clientName": ["description": .string(
            "client_name sent with dynamic client registration, for servers that only accept known clients. Default: pi."
        )],
        "clientRegistration": ["description": .string(
            "How pi identifies itself without clientId. auto (default): pi's Client ID Metadata Document on " +
            "pi.dev when the authorization server supports it, otherwise dynamic client registration; with " +
            "clientName or a callbackUrl other than /callback on localhost or 127.0.0.1, always dynamic " +
            "client registration. dcr: always dynamic client registration. cimd: always the document; " +
            "cannot be combined with clientId or clientName, and callbackUrl must be /callback on " +
            "localhost or 127.0.0.1."
        )],
    ]))

    private static let stdio = B.obj(annotated(McpConfigSchemas.stdioServerProperties, with: [
        "command": ["description": .string(
            "One executable, not a shell command string; its arguments go in args. A leading ~/ names the home directory."
        )],
        "env": ["description": .string(
            "Added to the server's environment. Values may reference environment variables (${NAME}) or run a command (!cmd)."
        )],
        "cwd": ["description": .string("Relative paths resolve against the session working directory.")],
    ]) + common, ["description": .string("A server started as a local program that speaks MCP over stdin and stdout.")])

    private static let http = B.obj(annotated(McpConfigSchemas.httpServerProperties, with: [
        "headers": ["description": .string(
            "Sent with every request. Values may reference environment variables (${NAME}) or run a command (!cmd)."
        )],
    ]) + [
        Property("oauth", B.opt(.object([
            "$ref": .string("#/$defs/McpOAuth"),
            "description": .string("OAuth client settings for servers that do not support dynamic client registration."),
        ]))),
        Property("auth", B.opt(B.obj([
            "provider": B.str(["minLength": .number(1), "description": .string("A provider name, as used with /login.")]),
        ], ["description": .string(
            "Send the credential of a pi provider instead of using OAuth. Allowed only in the user-level " +
            "mcp.json, and requires an https url except on loopback hosts, since the credential is sent to url."
        )]))),
    ] + common, ["description": .string("A server reached over streamable HTTP.")])

    private static let projectOverride = B.obj([
        Property("enabled", B.opt(B.bool(["description": .string("Overrides the user-level server's enabled state.")]))),
        Property("exposure", B.opt(exposureReference("Overrides the user-level server's exposure."))),
        toolExposure,
    ], ["description": .string(
        "A project entry without command, url, or type: overrides only enabled, exposure, and toolExposure of " +
        "the user-level server with the same name and keeps the rest. Only valid in a project mcp.json."
    )])

    private static let servers = SchemaValue.object([
        "type": .string("object"),
        "patternProperties": .object(["^[A-Za-z0-9_-]+$": B.union([stdio, http, projectOverride])]),
        "additionalProperties": .bool(false),
        "description": .string(
            "Servers by name. Names may contain only letters, digits, _, and -; names that differ only in - and _ " +
            "count as the same server."
        ),
    ])

    /// Draft 2020-12 document with the application fields and shared MCP validation rules.
    public static let document: SchemaValue = B.obj([
        Property("$schema", B.opt(B.str())),
        Property("mcpServers", B.opt(servers)),
        Property("autoEnableCodemode", B.opt(B.bool([
            "default": .bool(true),
            "description": .string(
                "Activate the codemode tool when a server with codemode exposure connects. A project value " +
                "overrides the user-level one."
            ),
        ]))),
    ], [
        "$schema": .string("https://json-schema.org/draft/2020-12/schema"),
        "$id": .string("https://pi.dev/schemas/mcp.schema.json"),
        "$comment": .string(
            "This file is generated from TypeScript source. Do not edit it manually; run npm run generate:schemas."
        ),
        "title": .string("Pi MCP Servers"),
        "description": .string("MCP server configuration for the pi coding agent (mcp.json)."),
        "$defs": .object(["McpExposure": exposure, "McpOAuth": oauth]),
    ])
}
