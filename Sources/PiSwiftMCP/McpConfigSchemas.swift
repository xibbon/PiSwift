import PiSwiftSchema

/// Shared editor schemas for MCP server configuration. Add host fields with SchemaBuilder.obj.
public enum McpConfigSchemas {
    private typealias B = SchemaBuilder
    private static let loopback = #"(localhost|127\.0\.0\.1|\[::1\])"#

    /// Fields that apply to both transports.
    public static let serverBaseProperties: [SchemaBuilder.Property] = [
        .init("description", B.opt(B.str(["description": .string("What the server offers, in a sentence.")]))),
        .init("enabled", B.opt(B.bool([
            "description": .string("Set to false to keep the entry without connecting."), "default": .bool(true),
        ]))),
        .init("timeout", B.opt(B.num([
            "exclusiveMinimum": .number(0), "description": .string("Per-request timeout in seconds."),
        ]))),
        .init("protocol", B.opt(B.union([
            B.lit(.string("auto"), ["description": .string(
                "initialize, and the stateless revision only for servers that reject it (default)."
            )]),
            B.lit(.string(STATELESS_PROTOCOL_VERSION), ["description": .string(
                "Only the stateless revision, also for servers that speak both."
            )]),
        ], ["description": .string("MCP protocol revision to use."), "default": .string("auto")]))),
    ]

    /// Fields that configure the OAuth client.
    public static let oauthProperties: [SchemaBuilder.Property] = [
        .init("clientId", B.opt(B.str(["description": .string(
            "Pre-registered client id. Without it, the application registers a client with the authorization server."
        )]))),
        .init("clientSecret", B.opt(B.str(["description": .string(
            "As configured; the application decides whether it may reference variables."
        )]))),
        .init("callbackPort", B.opt(B.int([
            "minimum": .number(1), "maximum": .number(65535),
            "description": .string(
                "Port of the loopback callback server, for clients registered with a fixed redirect URI. Without " +
                "callbackUrl, the redirect URI is http://127.0.0.1:<port>/callback."
            ),
        ]))),
        .init("callbackUrl", B.opt(B.str([
            "pattern": .string("^http://\(loopback)(:[0-9]+)?(/[^?#]*)?$"),
            "description": .string(
                "Redirect URI registered for clientId: an http URI on localhost, 127.0.0.1, or [::1] without " +
                "query or fragment. Without a port, the callback server listens on callbackPort or a free port, " +
                "which is added to the URI; when both name a port, they must match."
            ),
        ]))),
        .init("scope", B.opt(B.str(["description": .string(
            "Scopes to request, separated by spaces. Default: the scopes the server advertises."
        )]))),
        .init("clientName", B.opt(B.str([
            "pattern": .string(#"\S"#),
            "description": .string("client_name sent with dynamic client registration. Default: the application's name."),
        ]))),
        .init("clientRegistration", B.opt(B.union([
            B.lit(.string("auto"), ["description": .string(
                "The application's Client ID Metadata Document when the authorization server supports them " +
                "for public clients, otherwise dynamic client registration (default)."
            )]),
            B.lit(.string("dcr"), ["description": .string("Always dynamic client registration.")]),
            B.lit(.string("cimd"), ["description": .string(
                "Always the Client ID Metadata Document; sign-in fails without support. Cannot be combined " +
                "with clientId or clientName."
            )]),
        ], ["description": .string("How the application identifies itself without clientId.")]))),
        .init("authServerMetadataUrl", B.opt(B.str([
            "pattern": .string("^(https://\\S|http://\(loopback)([:/]|$))"),
            "description": .string(
                "Authorization server metadata document (RFC 8414 or OpenID Connect discovery) to use instead of " +
                "discovery through the server, for servers that advertise a wrong authorization server or none. " +
                "The document is trusted as configured. Must use https, except on loopback hosts."
            ),
        ]))),
    ]

    /// Closed schema for the OAuth client settings.
    public static let oauth: SchemaValue = B.obj(oauthProperties, ["description": .string(
        "OAuth client settings for servers that do not support dynamic client registration."
    )])

    /// Fields for a local server that uses standard input and output.
    public static let stdioServerProperties: [SchemaBuilder.Property] = [
        .init("type", B.opt(B.lit(.string("stdio")))),
        .init("command", B.str(["description": .string(
            "One executable, not a shell command string; its arguments go in args."
        )])),
        .init("args", B.opt(B.arr(B.str(), ["description": .string("Arguments passed to command.")]))),
        .init("env", B.opt(B.map(B.str(), ["description": .string(
            "Added to the environment. The application decides whether values may reference variables (${NAME})."
        )]))),
        .init("cwd", B.opt(B.str(["description": .string(
            "The application decides what relative paths resolve against."
        )]))),
    ]

    /// Fields for a server that uses Streamable HTTP.
    public static let httpServerProperties: [SchemaBuilder.Property] = [
        .init("type", B.opt(B.union([B.lit(.string("http")), B.lit(.string("streamable-http"))]))),
        .init("url", B.str([
            "pattern": .string(#"^https?://\S"#),
            "description": .string("Streamable HTTP endpoint. The legacy SSE transport is not supported."),
        ])),
        .init("headers", B.opt(B.map(B.str(), ["description": .string(
            "Sent with every request. The application decides whether values may reference variables."
        )]))),
        .init("oauth", B.opt(oauth)),
    ]

    /// Closed schema for a local server entry.
    public static let stdioServer: SchemaValue = B.obj(stdioServerProperties + serverBaseProperties, [
        "description": .string("A server started as a local program that speaks MCP over stdin and stdout."),
    ])

    /// Closed schema for a Streamable HTTP server entry.
    public static let httpServer: SchemaValue = B.obj(httpServerProperties + serverBaseProperties, [
        "description": .string("A server reached over Streamable HTTP."),
    ])
}
