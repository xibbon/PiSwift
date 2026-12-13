import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodemodeDiscovery

private let textResultSchema = DiscoverySchema(.object([("type", .string("string"))]))

func codemodeDiscoveryNamespace(_ namespace: ToolNamespace) -> DiscoveryNamespace {
    codemodeDiscoveryNamespace(namespace, pending: false)
}

private func codemodeDiscoveryNamespace(_ namespace: ToolNamespace, pending: Bool) -> DiscoveryNamespace {
    DiscoveryNamespace(name: namespace.name, description: namespace.description,
                       instructions: namespace.instructions, aliases: namespace.aliases, pending: pending)
}

/// The section keeps the last known record. Discovery keeps the first.
/// In both cases a pending declaration adds only the flag to a known record.
func codemodeNamespaces(_ tools: [ToolInfo], pending: [PendingNamespace], keepFirst: Bool) -> [DiscoveryNamespace] {
    var names: [Data] = []
    var records: [Data: ToolNamespace] = [:]
    for namespace in tools.compactMap(\.namespace) {
        let key = Data(namespace.name.utf8)
        if records[key] == nil { names.append(key) }
        else if keepFirst { continue }
        records[key] = namespace
    }
    var connecting = Set<Data>()
    for entry in pending {
        let key = Data(entry.namespace.name.utf8)
        connecting.insert(key)
        if records[key] == nil {
            names.append(key)
            records[key] = entry.namespace
        }
    }
    return names.compactMap { key in
        records[key].map { codemodeDiscoveryNamespace($0, pending: connecting.contains(key)) }
    }
}

func codemodeDiscoveryTool(_ tool: ToolInfo, omitInlineOutputSchemas: Bool = false,
                           inlineEnumValueLimit: Int? = nil) -> DiscoveryTool {
    let bullets = (tool.promptGuidelines ?? []).map(jsTrim).filter { !$0.isEmpty }.map { "- " + $0 }
    let description = bullets.isEmpty ? tool.description : jsTrim(tool.description) + "\n\n" + bullets.joined(separator: "\n")
    var input = tool.discoveryInputSchema ?? tool.parameters.map(DiscoverySchema.init(dictionary:))
    if let schema = input, let limit = inlineEnumValueLimit {
        input = DiscoverySchema(compactCodemodeEnums(schema.value, limit: limit))
    }
    let output = omitInlineOutputSchemas ? nil :
        (tool.discoveryOutputSchema ?? tool.outputSchema.map(DiscoverySchema.init(dictionary:)) ?? textResultSchema)
    return DiscoveryTool(name: tool.name, description: description, input: input,
                         output: output, namespace: tool.namespace?.name)
}

/// Keep property order when shortening an enum for an inline declaration.
func compactCodemodeEnums(_ value: OrderedJSON, limit: Int) -> OrderedJSON {
    switch value {
    case .array(let items):
        return .array(items.map { compactCodemodeEnums($0, limit: limit) })
    case .object(var members):
        if case .array(let values) = value["enum"], values.count > limit {
            members.removeAll { $0.0 == "enum" }
            if value["type"] == nil {
                let types = Set(values.map(jsonTypeName)).sorted()
                if !types.isEmpty { members.append(("type", .array(types.map(OrderedJSON.string)))) }
            }
        }
        return .object(members.map { ($0.0, compactCodemodeEnums($0.1, limit: limit)) })
    default:
        return value
    }
}

private func jsonTypeName(_ value: OrderedJSON) -> String {
    switch value {
    case .object: "object"
    case .array: "array"
    case .string: "string"
    case .number: "number"
    case .bool: "boolean"
    case .null: "null"
    }
}

/// Only the execution context decides which tools a script may call. Registration
/// supplies additional declaration metadata for those same tools.
func codemodeCallableInfo(_ tools: [AgentTool], options: CodemodeToolOptions, includeNamespaces: Bool) -> [ToolInfo] {
    let registered = options.getDiscoveryTools?().map { ($0.name, $0) } ?? []
    let info = Dictionary(registered, uniquingKeysWith: { _, last in last })
    let guidelines = options.getToolGuidelines?()
    return tools.map { tool in
        let source = info[tool.name]
        let namespace = includeNamespaces ? (source?.namespace ?? options.getToolNamespace?(tool.name)) : nil
        // A registration can change after execution captured its callable tools.
        let input = source?.discoveryInputSchema.flatMap { source?.parameters == tool.parameters ? $0 : nil }
        let output = source?.discoveryOutputSchema.flatMap { source?.outputSchema == tool.outputSchema ? $0 : nil }
        return ToolInfo(name: tool.name, description: tool.description,
                        parameters: tool.parameters, outputSchema: tool.outputSchema,
                        promptGuidelines: source?.promptGuidelines ?? guidelines?[tool.name], namespace: namespace,
                        discoveryInputSchema: input, discoveryOutputSchema: output)
    }
}
