import Darwin
import Foundation
import PiSwiftAI
import PiSwiftCodingAgent
import PiSwiftMCP

private struct DriverError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private func log(_ message: String) {
    FileHandle.standardError.write(Data("[pi-conformance] \(message)\n".utf8))
}

private struct ToolCall: Decodable {
    let name: String
    var arguments: [String: AnyCodable] = [:]

    init(_ name: String, arguments: [String: AnyCodable] = [:]) {
        self.name = name
        self.arguments = arguments
    }
}

private struct ScenarioContext: Decodable {
    let clientID: String?
    let clientSecret: String?
    let toolCalls: [ToolCall]?

    enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case clientSecret = "client_secret"
        case toolCalls
    }

    init(from decoder: any Decoder) throws {
        guard let values = try? decoder.container(keyedBy: CodingKeys.self) else {
            throw DriverError("MCP_CONFORMANCE_CONTEXT is not an object")
        }
        clientID = try? values.decode(String.self, forKey: .clientID)
        clientSecret = try? values.decode(String.self, forKey: .clientSecret)
        if var list = try? values.nestedUnkeyedContainer(forKey: .toolCalls) {
            var calls: [ToolCall] = []
            while !list.isAtEnd { calls.append(try list.decode(ToolCall.self)) }
            toolCalls = calls
        } else {
            toolCalls = nil
        }
    }

    static func read(_ raw: String?) throws -> Self {
        let json = raw.flatMap { $0.isEmpty ? nil : $0 } ?? "{}"
        return try JSONDecoder().decode(Self.self, from: Data(json.utf8))
    }
}

private func toolCalls(scenario: String, tools: [McpTool], context: ScenarioContext) throws -> [ToolCall] {
    if let calls = context.toolCalls { return calls }
    if scenario.hasPrefix("auth/") { return [ToolCall("test-tool")] }
    switch scenario {
    case "initialize", "request-metadata", "json-schema-ref-no-deref":
        return []
    case "http-invalid-tool-headers", "http-standard-headers":
        return tools.map { ToolCall($0.name) }
    case "sep-2322-client-request-state":
        return ["test_mrtr_unrelated", "test_mrtr_no_result_type", "test_mrtr_no_state", "test_mrtr_echo_state"]
            .map { ToolCall($0) }
    case "tools_call":
        return [ToolCall("add_numbers", arguments: ["a": AnyCodable(2), "b": AnyCodable(3)])]
    case "sse-retry":
        return [ToolCall("test_reconnection")]
    case "elicitation-sep1034-client-defaults":
        return [ToolCall("test_client_elicitation_defaults")]
    case "json-schema-2020-12-preservation":
        guard let tool = tools.first(where: { $0.name == "json_schema_2020_12_tool" }) else {
            throw DriverError("json_schema_2020_12_tool was not listed")
        }
        var arguments: [String: AnyCodable] = [:]
        arguments["schema"] = tool.inputSchema
        return [ToolCall("json_schema_echo", arguments: arguments)]
    default:
        throw DriverError("Unknown scenario \(scenario)")
    }
}

private final class StopRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// Keep authorization codes, state, and other query values out of the log.
private func endpoint(_ url: URL) -> String {
    var parts = URLComponents(url: url, resolvingAgainstBaseURL: true)
    parts?.user = nil
    parts?.password = nil
    parts?.query = nil
    parts?.fragment = nil
    return parts?.string ?? url.path
}

private func visitAuthorizationURL(_ url: URL) async throws {
    log("Authorization URL: \(endpoint(url))")
    let session = URLSession(configuration: .ephemeral, delegate: StopRedirect(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let (_, response) = try await session.data(from: url)
    guard let http = response as? HTTPURLResponse else { throw DriverError("Expected an HTTP response") }
    guard let location = http.value(forHTTPHeaderField: "Location"),
          let callback = URL(string: location, relativeTo: url)?.absoluteURL else {
        throw DriverError("Authorization endpoint answered \(http.statusCode) without a redirect")
    }
    guard callback.scheme == "http",
          ["localhost", "127.0.0.1", "[::1]", "::1"].contains(callback.host?.lowercased() ?? "") else {
        throw DriverError("Expected a loopback callback, received \(endpoint(callback))")
    }
    log("Delivering authorization response to \(endpoint(callback))")
    _ = try await session.data(from: callback)
}

private struct Scenario {
    let connection: McpServerConnection
    let credentials: McpOAuthCredentialStore
    var signIns = 0

    init(serverURL: String, context: ScenarioContext, mode: String?) {
        let oauth = context.clientID.map { McpOAuthConfig(clientId: $0, clientSecret: context.clientSecret) }
        let config = McpServerConfig(url: serverURL, oauth: oauth, timeout: 20,
                                     protocolMode: mode == "2026-07-28" ? .stateless20260728 : nil)
        let entry = McpServerEntry(name: "conformance", config: config, source: "conformance", scope: .global)
        credentials = McpOAuthCredentialStore(backend: InMemoryAuthStorageBackend())
        connection = McpServerConnection(entry: entry, cwd: FileManager.default.temporaryDirectory,
                                         credentials: credentials)
    }

    mutating func withSignIn<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        while true {
            do { return try await operation() }
            catch {
                guard await connection.state == .needsAuth, let url = await connection.oauthURL else { throw error }
                guard signIns < 3 else { throw DriverError("Still requires sign-in after \(signIns) sign-ins") }
                signIns += 1
                let challenge = await connection.challenge
                let detail = challenge?.scope.map { " (scope: \($0))" } ?? ""
                log("Sign-in \(signIns)\(detail)")
                let settings = try connection.oauthSettings()
                let presenter = try makeMcpMacOSSignInPresenter(settings: settings,
                                                               openAuthorizationURL: visitAuthorizationURL)
                try await signInMcpServer(name: connection.name, serverURL: url, credentials: credentials,
                                          settings: settings, challenge: challenge, presenter: presenter)
                await connection.clearOAuthChallenge()
            }
        }
    }

    mutating func run(_ scenario: String, context: ScenarioContext) async throws {
        let connection = self.connection
        do {
            try await withSignIn { try await connection.connect() }
            let tools = await connection.tools
            let names = tools.map(\.name).joined(separator: ", ")
            log("Connected (\(connection.entry.config.protocolMode?.rawValue ?? "auto")), tools: \(names.isEmpty ? "(none)" : names)")
            let calls = try toolCalls(scenario: scenario, tools: tools, context: context)
            var failures: [String] = []
            for call in calls {
                do {
                    let result = try await withSignIn {
                        try await connection.callTool(name: call.name, arguments: call.arguments)
                    }
                    let content = String(decoding: try JSONEncoder().encode(result.content), as: UTF8.self)
                    log("\(call.name): \(content)")
                    if result.isError { failures.append("Tool \(call.name) failed: \(content)") }
                } catch {
                    failures.append("Tool \(call.name) failed: \(error.localizedDescription)")
                }
            }
            if scenario == "http-standard-headers", await connection.hasResources,
               let resource = try await connection.allResources().first {
                _ = try await connection.readResource(resource.uri)
            }
            if !failures.isEmpty { throw DriverError(failures.joined(separator: "; ")) }
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
    }
}

@main
private enum ConformanceClient {
    struct Report: Encodable {
        let success: Bool
        var error: String?
    }

    static func main() async {
        let env = ProcessInfo.processInfo.environment
        let report: Report
        do {
            guard CommandLine.arguments.count >= 2, let url = CommandLine.arguments.last, !url.isEmpty,
                  let scenario = env["MCP_CONFORMANCE_SCENARIO"], !scenario.isEmpty else {
                throw DriverError("Usage: MCP_CONFORMANCE_SCENARIO=<scenario> pi-mcp-conformance-client <server-url>")
            }
            let context = try ScenarioContext.read(env["MCP_CONFORMANCE_CONTEXT"])
            var client = Scenario(serverURL: url, context: context, mode: env["PI_MCP_CONFORMANCE_MODE"])
            try await client.run(scenario, context: context)
            report = Report(success: true)
        } catch {
            log("Error: \(error.localizedDescription)")
            report = Report(success: false, error: error.localizedDescription)
        }
        if let path = env["PI_MCP_CONFORMANCE_REPORT"], !path.isEmpty {
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                var data = try encoder.encode(report)
                data.append(0x0A)
                try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            } catch {
                log("Cannot write the report: \(error.localizedDescription)")
                exit(EXIT_FAILURE)
            }
        }
        exit(report.success ? EXIT_SUCCESS : EXIT_FAILURE)
    }
}
