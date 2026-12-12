import PiSwiftAI

/// An immutable schema node. Hosts can share a node between schemas to retain its identity.
public final class DiscoverySchema: Sendable {
    public let value: OrderedJSON
    let properties: [(String, DiscoverySchema)]
    let children: [DiscoverySchema]

    /// Retain the supplied object member order at each level.
    public init(_ value: OrderedJSON) {
        self.value = value
        properties = value.objectEntries?.map { ($0.0, DiscoverySchema($0.1)) } ?? []
        if case .array(let items) = value {
            children = items.map(DiscoverySchema.init)
        } else {
            children = []
        }
    }

    /// Legacy dictionaries have no source order. Sort their keys at every level.
    public convenience init(dictionary: [String: AnyCodable]) {
        self.init(OrderedJSON.fromFoundation(dictionary.mapValues(\.value)))
    }

    /// Build an ordered object from existing nodes, for example a shared MCP content type.
    public init(object: [(String, DiscoverySchema)]) {
        properties = object
        children = []
        value = .object(object.map { ($0.0, $0.1.value) })
    }

    public init(array: [DiscoverySchema]) {
        children = array
        properties = []
        value = .array(array.map(\.value))
    }

    subscript(_ key: String) -> DiscoverySchema? {
        properties.first { $0.0.utf8.elementsEqual(key.utf8) }?.1
    }

    var string: String? { value.stringValue }
}

/// Metadata for one callable tool. Host code supplies a string output schema for text tools.
public struct DiscoveryTool: Sendable {
    public let name: String
    public let description: String?
    public let namespace: String?
    public let input: DiscoverySchema?
    public let output: DiscoverySchema?
    public var inputSchema: OrderedJSON? { input?.value }
    public var outputSchema: OrderedJSON? { output?.value }

    public init(name: String, description: String? = nil, inputSchema: OrderedJSON? = nil,
                outputSchema: OrderedJSON? = nil, namespace: String? = nil) {
        self.init(name: name, description: description, input: inputSchema.map(DiscoverySchema.init),
                  output: outputSchema.map(DiscoverySchema.init), namespace: namespace)
    }

    public init(name: String, description: String? = nil, input: DiscoverySchema? = nil,
                output: DiscoverySchema?, namespace: String? = nil) {
        self.name = name
        self.description = description
        self.input = input
        self.output = output
        self.namespace = namespace
    }
}

public struct DiscoveryNamespace: Sendable {
    public let name: String
    public let description: String?
    public let instructions: String?
    public let aliases: [String]?
    /// Tools can still arrive. Show the namespace as connecting while it has no tools.
    public let pending: Bool

    public init(name: String, description: String? = nil, instructions: String? = nil, aliases: [String]? = nil,
                pending: Bool = false) {
        self.name = name
        self.description = description
        self.instructions = instructions
        self.aliases = aliases
        self.pending = pending
    }

    func isConnecting(toolsEmpty: @autoclosure () -> Bool) -> Bool {
        pending && toolsEmpty()
    }

    func heading(toolsEmpty: @autoclosure () -> Bool) -> String {
        isConnecting(toolsEmpty: toolsEmpty())
            ? "\(name) (connecting: its tools are not listed yet; a call to one by name waits for it)"
            : name
    }
}

/// Ordered metadata for the tools a script can call.
public struct DiscoveryCatalog: Sendable {
    public let tools: [DiscoveryTool]
    public let namespaces: [DiscoveryNamespace]

    public init(tools: [DiscoveryTool], namespaces: [DiscoveryNamespace]) {
        self.tools = tools
        self.namespaces = namespaces
    }
}

/// Registration order for the four discovery globals. Each receives spread arguments.
public enum DiscoveryGlobal: String, Sendable, CaseIterable {
    case api, searchTools, describeTool, describeNamespace
}
