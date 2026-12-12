import Foundation
import PiSwiftAI

struct DiscoveryArgumentError: Error, LocalizedError, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
    var errorDescription: String? { description }
}

/// Answer a script call. A missing description returns nil (JavaScript undefined).
public func discover(_ catalog: DiscoveryCatalog, global: DiscoveryGlobal, args: [OrderedJSON]) throws -> OrderedJSON? {
    try discover(catalog, global: global, args: args, searchHit: nil)
}

/// Let an embedding host project a ranked hit after the normal argument checks.
package func discover(_ catalog: DiscoveryCatalog, global: DiscoveryGlobal, args: [OrderedJSON],
                      searchHit: ((DiscoveryTool) -> OrderedJSON)?) throws -> OrderedJSON? {
    switch global {
    case .api:
        var answer = DiscoveryAnswer(catalog: catalog)
        for arg in args {
            if case .array(let elements) = arg {
                for element in elements { try answer.add(element) }
            } else {
                try answer.add(arg)
            }
        }
        return .string(answer.text)
    case .searchTools:
        return try searchTools(catalog, args, searchHit: searchHit)
    case .describeTool:
        guard let name = args.first?.stringValue else {
            throw DiscoveryArgumentError("describeTool() expects a tool name")
        }
        let tool = catalog.tools.first {
            $0.name.utf8.elementsEqual(name.utf8) || toCodemodeIdentifier($0.name).utf8.elementsEqual(name.utf8)
        }
        return tool.map { .string(renderToolSample($0)) }
    case .describeNamespace:
        guard let name = args.first?.stringValue else {
            throw DiscoveryArgumentError("describeNamespace() expects a namespace name")
        }
        let id = toCodemodeIdentifier(name)
        guard let namespace = catalog.namespaces.first(where: {
            ([$0.name] + ($0.aliases ?? [])).contains {
                $0.utf8.elementsEqual(name.utf8) || toCodemodeIdentifier($0).utf8.elementsEqual(id.utf8)
            }
        }) else { return nil }
        var fields: [(String, OrderedJSON)] = [("name", .string(namespace.name))]
        if let description = namespace.description, !description.isEmpty {
            fields.append(("description", .string(description)))
        }
        if let instructions = namespace.instructions, !instructions.isEmpty {
            fields.append(("instructions", .string(instructions)))
        }
        let names = toolsIn(catalog, namespace).map { OrderedJSON.string(toCodemodeIdentifier($0.name)) }
        fields.append(("tools", .array(names)))
        return .object(fields)
    }
}

/// List the namespaces a lookup names, in first-use order. An unscoped search names none.
public func namedNamespaces(_ catalog: DiscoveryCatalog, global: DiscoveryGlobal,
                            args: [OrderedJSON]) -> [DiscoveryNamespace] {
    // Catalog positions preserve distinct entries even when they have identical names.
    var seen = Set<Int>()
    var named: [DiscoveryNamespace] = []
    func byName(_ value: OrderedJSON?) {
        guard let name = value?.stringValue else { return }
        let wanted = looseName(name)
        for (index, namespace) in catalog.namespaces.enumerated() where !seen.contains(index) {
            let aliases = [namespace.name] + (namespace.aliases ?? [])
            if aliases.contains(where: {
                let alias = looseName($0)
                return wanted.utf8.elementsEqual(alias.utf8) || wanted.utf8.starts(with: (alias + "__").utf8)
            }) {
                seen.insert(index)
                named.append(namespace)
            }
        }
    }
    switch global {
    case .api:
        for arg in args {
            let values: [OrderedJSON]
            if case .array(let items) = arg { values = items } else { values = [arg] }
            for value in values {
                if case .object = value { byName(value["namespace"]) } else { byName(value) }
            }
        }
    case .searchTools:
        byName(args.dropFirst().first?["namespace"])
    case .describeTool, .describeNamespace:
        byName(args.first)
    }
    return named
}

// A limit above Int.max selects the entire pool, as it does in Array.slice.
func discoveryLimit(_ number: Double) -> Int {
    number >= Double(Int.max) ? Int.max : Int(number.rounded(.up))
}

private let defaultSearchLimit = 8

private func searchTools(_ catalog: DiscoveryCatalog, _ args: [OrderedJSON],
                         searchHit: ((DiscoveryTool) -> OrderedJSON)?) throws -> OrderedJSON {
    guard let query = args.first?.stringValue else {
        throw DiscoveryArgumentError("searchTools() expects a query string")
    }
    let options = args.dropFirst().first
    let limit: Int
    switch options?["limit"] {
    case nil, .null:
        limit = defaultSearchLimit
    case .number(let raw):
        guard let value = Double(raw), value.isFinite, value > 0, value.rounded() == value else {
            throw DiscoveryArgumentError("searchTools() limit must be a positive integer")
        }
        limit = discoveryLimit(value)
    default:
        throw DiscoveryArgumentError("searchTools() limit must be a positive integer")
    }
    let within: [DiscoveryNamespace]?
    switch options?["namespace"] {
    case nil, .null, .string(""):
        within = nil
    case .string(let name):
        within = findNamespaces(catalog, name)
    default:
        throw DiscoveryArgumentError("searchTools() namespace must be a string")
    }
    let found = searchCatalog(catalog, query: query, limit: limit, within: within)
    if let searchHit { return .array(found.map(searchHit)) }
    return .array(found.map { tool in
        .object([("name", .string(toCodemodeIdentifier(tool.name))), ("description", .string(renderToolSample(tool)))])
    })
}

private func looseName(_ name: String) -> String {
    let path = jsTrim(name).replacingOccurrences(of: ".", with: "__").replacingOccurrences(of: "/", with: "__")
    let folded = toCodemodeIdentifier(path).lowercased()
    return folded.hasPrefix("mcp__") ? String(folded.dropFirst(5)) : folded
}

func findNamespaces(_ catalog: DiscoveryCatalog, _ name: String) -> [DiscoveryNamespace] {
    let wanted = looseName(name)
    return catalog.namespaces.filter { namespace in
        ([namespace.name] + (namespace.aliases ?? [])).contains { looseName($0) == wanted }
    }
}

private let maxNameMatches = 5

func findTools(_ catalog: DiscoveryCatalog, _ name: String) -> [DiscoveryTool] {
    let wanted = looseName(name)
    let named = catalog.tools.filter { looseName($0.name) == wanted }
    if !named.isEmpty { return named }
    let prefixed = catalog.tools.filter { tool in
        guard let namespace = tool.namespace else { return false }
        return wanted == looseName(namespace) + "__" + looseName(tool.name)
    }
    if !prefixed.isEmpty { return prefixed }
    return Array(catalog.tools.lazy.filter { looseName($0.name).hasSuffix("__" + wanted) }.prefix(maxNameMatches))
}

func toolsIn(_ catalog: DiscoveryCatalog, _ namespace: DiscoveryNamespace) -> [DiscoveryTool] {
    catalog.tools.filter { $0.namespace?.utf8.elementsEqual(namespace.name.utf8) == true }
}
