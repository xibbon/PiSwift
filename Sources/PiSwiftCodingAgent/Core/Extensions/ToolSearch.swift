import Foundation
import PiSwiftAI
import PiSwiftCodemodeDiscovery
import PiSwiftMCP

public let TOOL_SEARCH_TOOL_NAME = "tool_search"
public let DEFAULT_TOOL_SEARCH_LIMIT = 8

public struct ToolSearchDocument: Sendable {
    public var name: String
    public var text: String
    public var namespaceText: String

    public init(name: String, text: String, namespaceText: String = "") {
        self.name = name
        self.text = text
        self.namespaceText = namespaceText
    }
}

public struct ToolSearchMatch: Sendable {
    public var name: String
    public var score: Double

    public init(name: String, score: Double) {
        self.name = name
        self.score = score
    }
}

public struct ToolSearchInput: Sendable {
    public var query: String
    public var limit: Double?

    public init(query: String, limit: Double? = nil) {
        self.query = query
        self.limit = limit
    }
}

public struct ToolSearchResultTool: Sendable {
    public var name: String
    public var description: String

    public init(name: String, description: String) {
        self.name = name
        self.description = description
    }
}

public struct ToolSearchToolDetails: Sendable {
    public var loaded: [String]

    public init(loaded: [String]) { self.loaded = loaded }
}

public protocol ToolSearchToolAccess: Sendable {
    func getActiveTools() -> [String]
    func getAllTools() -> [ToolInfo]
    func setActiveTools(_ toolNames: [String])
}

extension HookAPI: ToolSearchToolAccess {}

public struct ToolSearchToolOptions: Sendable {
    public var tools: (any ToolSearchToolAccess)?

    public init(tools: (any ToolSearchToolAccess)? = nil) { self.tools = tools }
}

public protocol ToolRanker: Sendable {
    func rank(_ query: String, documents: [ToolSearchDocument], limit: Int) -> [ToolSearchMatch]
}

/// Segment Unicode words and split ASCII identifier boundaries.
public func tokenize(_ text: String) -> [String] {
    PiSwiftCodemodeDiscovery.tokenize(text)
}

/// Match a namespace by its name or script identifier.
/// Codemode discovery uses this rule for namespace filters and lookups.
public func matchesToolNamespace(name: String, namespace: String) -> Bool {
    matchesToolNamespace(name: name, namespace: ToolNamespace(name: namespace))
}

/// Match the namespace name and its explicit aliases, including their script identifiers.
public func matchesToolNamespace(name: String, namespace: ToolNamespace) -> Bool {
    let queryIdentifier = toCodemodeIdentifier(name)
    return ([namespace.name] + (namespace.aliases ?? [])).contains { candidate in
        candidate == name || toCodemodeIdentifier(candidate) == queryIdentifier
    }
}

public func createToolSearchDocument(_ tool: ToolInfo, namespace: ToolNamespace? = nil) -> ToolSearchDocument {
    let metadata = (namespace ?? tool.namespace).map {
        [$0.name, $0.description ?? "", $0.instructions ?? ""].joined(separator: " ")
    }
    let document = PiSwiftCodemodeDiscovery.legacySearchDocument(
        name: tool.name, description: tool.description, parameters: tool.parameters?.mapValues(\.value),
        namespaceText: metadata)
    return ToolSearchDocument(name: document.name, text: document.text, namespaceText: document.namespaceText)
}

/// Okapi BM25 over the description, with separate name and namespace weights.
public struct Bm25Ranker: ToolRanker {
    public let k1: Double
    public let b: Double

    public init(k1: Double = 1.2, b: Double = 0.75) {
        self.k1 = k1
        self.b = b
    }

    public func rank(_ query: String, documents: [ToolSearchDocument], limit: Int) -> [ToolSearchMatch] {
        let ranker = PiSwiftCodemodeDiscovery.Bm25Ranker(k1: k1, b: b)
        let shared = documents.map {
            PiSwiftCodemodeDiscovery.SearchDocument(name: $0.name, text: $0.text, namespaceText: $0.namespaceText)
        }
        return ranker.rank(query, documents: shared, limit: limit).map { ToolSearchMatch(name: $0.name, score: $0.score) }
    }
}

/// The source path identifies this built-in tool; Swift schemas have value semantics.
public func isToolSearchTool(_ tool: ToolInfo) -> Bool {
    tool.name == TOOL_SEARCH_TOOL_NAME && tool.sourceInfo?.path == "builtin:tool-search"
}

/// This description stays the same when servers register tools.
public let TOOL_SEARCH_DESCRIPTION = "# Tool discovery\n\nSearches over deferred tool metadata with BM25 and exposes matching tools for the next model call.\n\nSome of the tools, such as tools of MCP servers, may not have been provided to you upfront, and you should use this tool (`tool_search`) to search for the required tools. For MCP tool discovery, always use `tool_search`."

public enum ToolSearchError: Error, LocalizedError, Sendable, Equatable {
    case emptyQuery
    case invalidLimit

    public var errorDescription: String? {
        switch self {
        case .emptyQuery: "query must not be empty"
        case .invalidLimit: "limit must be a positive integer"
        }
    }
}

private func searchable(_ exposure: ToolExposure) -> Bool { exposure == .codemode || exposure == .deferred }

/// Create the model-only discovery tool. The API is supplied by the extension factory.
public func createToolSearchToolDefinition(options: ToolSearchToolOptions = ToolSearchToolOptions()) -> CustomTool {
    CustomTool(name: TOOL_SEARCH_TOOL_NAME, label: TOOL_SEARCH_TOOL_NAME,
        description: TOOL_SEARCH_DESCRIPTION,
        parameters: [
            "type": AnyCodable("object"),
            "properties": AnyCodable([
                "query": ["type": "string", "description": "Search query for deferred tools."],
                "limit": ["type": "number", "description": "Maximum number of tools to return. Defaults to 8."]
            ]),
            "required": AnyCodable(["query"])
        ],
        execute: { _, parameters, _, _, _ in
            let query = parameters["query"]?.value as? String ?? ""
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw ToolSearchError.emptyQuery }
            var max = DEFAULT_TOOL_SEARCH_LIMIT
            if let value = parameters["limit"]?.value {
                if !(value is Bool), let number = value as? NSNumber, number.doubleValue.isFinite,
                   number.doubleValue.rounded() == number.doubleValue,
                   number.doubleValue > 0 {
                    max = number.doubleValue >= Double(Int.max) ? Int.max : number.intValue
                } else { throw ToolSearchError.invalidLimit }
            }
            let active = options.tools?.getActiveTools() ?? []
            // A tool whose parameter names providers reject would fail every request (tag tool-search/tool.ts:63–68).
            let candidates = (options.tools?.getAllTools() ?? []).filter {
                searchable($0.exposure) && !active.contains($0.name) && isMcpInputSchemaDeclarable($0.parameters)
            }
            let catalog = DiscoveryCatalog(tools: candidates.map { tool in
                DiscoveryTool(name: tool.name, description: tool.description,
                              input: tool.discoveryInputSchema ?? tool.parameters.map(DiscoverySchema.init(dictionary:)),
                              output: nil, namespace: tool.namespace?.name)
            }, namespaces: candidates.compactMap { $0.namespace.map(codemodeDiscoveryNamespace) })
            let found = searchCatalog(catalog, query: query, limit: max)
            let loaded = found.map(\.name)
            if !loaded.isEmpty { options.tools?.setActiveTools(active + loaded) }
            let text: String
            if found.isEmpty {
                text = "No matching tools found."
            } else {
                let lines = found.map { item in
                    "- \(item.name): \((item.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines).first ?? "")"
                }.joined(separator: "\n")
                text = "Loaded \(found.count) tool\(found.count == 1 ? "" : "s"). They are available from your next call:\n\(lines)"
            }
            return CustomToolResult(content: [.text(TextContent(text: text))],
                details: AnyCodable(["loaded": loaded]))
        },
        promptGuidelines: nil,
        promptSnippet: "Search for tools that are not loaded yet and load the matches",
        exposure: .modelOnly, defaultActive: false, reachesTools: { _ in .all })
}

/// SDK users can pass this factory to `inlineExtensions`.
public func createToolSearchExtension() -> InlineExtension {
    InlineExtension(name: "tool-search", builtin: true, replaceable: true) { api in
        _ = api.registerTool(createToolSearchToolDefinition(options: ToolSearchToolOptions(tools: api)))
    }
}

/// Built-ins available to a host application. SDK sessions opt in by passing this list.
// The MCP built-in follows tool-search in the upstream built-in load order.
public let builtInExtensions: [InlineExtension] = [createCodemodeExtension(), createToolSearchExtension(), createMcpExtension()]
