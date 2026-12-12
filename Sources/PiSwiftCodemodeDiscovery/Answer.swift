import Foundation
import PiSwiftAI

private let apiSearchLimit = 6
private let fullSearchHits = 2
private let namespaceBudget = 6_000
private let instructionsChars = 400
private let hitDescriptionChars = 600

private enum Detail {
    case summary, hit, full
}

struct DiscoveryAnswer {
    let catalog: DiscoveryCatalog
    private var blocks: [String] = []
    private var headers: Set<[UInt8]> = []
    private var types = TypeWriter()

    init(catalog: DiscoveryCatalog) { self.catalog = catalog }

    var text: String { (types.declarations + blocks).joined(separator: "\n\n") }

    mutating func add(_ arg: OrderedJSON) throws {
        if case .object = arg {
            let query = jsTrim(arg["query"]?.stringValue ?? "")
            let namespace = arg["namespace"]?.stringValue
            if !query.isEmpty {
                var limit = apiSearchLimit
                if case .number(let raw) = arg["limit"], let value = Double(raw), value > 0 {
                    limit = discoveryLimit(value)
                }
                search(query, namespace: namespace, limit: limit)
            } else if let namespace {
                let matches = findNamespaces(catalog, namespace)
                if matches.isEmpty { blocks.append("// no namespace named \"\(namespace)\"") }
                for match in matches { namespaceView(match) }
            } else {
                blocks.append("// api() takes tool and namespace names, { query, namespace?, limit? } and { namespace }")
            }
            return
        }
        let name = try argumentString(arg)
        let namespaces = findNamespaces(catalog, name)
        if !namespaces.isEmpty {
            for namespace in namespaces { namespaceView(namespace) }
            return
        }
        let tools = findTools(catalog, name)
        if tools.isEmpty {
            blocks.append("// no namespace or tool named \"\(name)\"; searching instead")
            search(name, namespace: nil, limit: apiSearchLimit)
        } else {
            var lines: [String] = []
            for tool in tools {
                let heading = header(tool.namespace)
                if !heading.isEmpty { lines.append(heading) }
                lines.append(signature(tool, detail: .full, types: &types))
            }
            blocks.append(lines.joined(separator: "\n"))
        }
    }

    private mutating func namespaceView(_ namespace: DiscoveryNamespace) {
        if fitting(namespace, detail: .full) || fitting(namespace, detail: .summary) { return }
        let tools = toolsIn(catalog, namespace)
        let prefix = namespace.name + "__"
        let names = tools.map { tool in
            tool.name.utf8.starts(with: prefix.utf8)
                ? String(decoding: tool.name.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
                : tool.name
        }
        let called = tools.allSatisfy { $0.name.utf8.starts(with: prefix.utf8) }
            ? ", called as tools.\(toCodemodeIdentifier(prefix))<name>(args)" : ""
        let examples = names.prefix(2).map(jsQuote).joined(separator: ", ")
        let hint = "// \(tools.count) tools\(called). Signatures, several names at once: api(\(examples)); "
            + "search: api({ query: \"what you want to do\", namespace: \"\(namespace.name)\" })."
        let lines = [header(namespace.name), hint, names.joined(separator: ", ")]
        blocks.append(lines.filter { !$0.isEmpty }.joined(separator: "\n"))
    }

    /// Commit the header and the named types together if this view fits.
    private mutating func fitting(_ namespace: DiscoveryNamespace, detail: Detail) -> Bool {
        var trialTypes = types
        let nameKey = Array(namespace.name.utf8)
        let shown = headers.contains(nameKey)
        let tools = toolsIn(catalog, namespace)
        let signatures = tools.map { signature($0, detail: detail, types: &trialTypes) }
        let view = ([header(namespace.name)] + signatures).filter { !$0.isEmpty }.joined(separator: "\n")
        guard view.utf16.count <= namespaceBudget else {
            if !shown { headers.remove(nameKey) }
            return false
        }
        types = trialTypes
        blocks.append(view)
        return true
    }

    private mutating func search(_ query: String, namespace: String?, limit: Int) {
        let within = namespace.map { findNamespaces(catalog, $0) }
        if let within {
            guard !within.isEmpty else {
                blocks.append("// no namespace named \"\(namespace ?? "")\"")
                return
            }
            var trial = DiscoveryAnswer(catalog: catalog)
            if within.allSatisfy({ trial.fitting($0, detail: .full) }) {
                for candidate in within { _ = fitting(candidate, detail: .full) }
                return
            }
        }
        let location = namespace.map { " in " + $0 } ?? ""
        let found = query.isEmpty ? [] : searchCatalog(catalog, query: query, limit: limit, within: within)
        guard !found.isEmpty else {
            blocks.append("// nothing matches \"\(query)\"\(location)")
            unsearched(within)
            return
        }
        var lines = ["// best matches for \"\(query)\"\(location)"]
        for (index, tool) in found.enumerated() {
            if index < fullSearchHits {
                let heading = header(tool.namespace)
                if !heading.isEmpty { lines.append(heading) }
                lines.append(signature(tool, detail: .hit, types: &types))
            } else {
                lines.append(brief(tool))
            }
        }
        if found.count > fullSearchHits { lines.append("// full signatures: api(\"<name>\")") }
        blocks.append(lines.joined(separator: "\n"))
        unsearched(within)
    }

    private mutating func unsearched(_ within: [DiscoveryNamespace]?) {
        let connecting = (within ?? catalog.namespaces).filter {
            $0.isConnecting(toolsEmpty: toolsIn(catalog, $0).isEmpty)
        }
        guard !connecting.isEmpty else { return }
        let names = connecting.map(\.name).joined(separator: ", ")
        blocks.append("// not searched, still connecting: \(names); look again in a later script, or call a tool by name")
    }

    private mutating func header(_ name: String?) -> String {
        guard let name, headers.insert(Array(name.utf8)).inserted else { return "" }
        guard let namespace = catalog.namespaces.first(where: { $0.name.utf8.elementsEqual(name.utf8) }) else {
            return "// \(name)"
        }
        let title = "// " + namespace.heading(toolsEmpty: toolsIn(catalog, namespace).isEmpty)
        let text = collapseWhitespace(namespace.instructions ?? "")
        if text.isEmpty { return title }
        if text.utf16.count > instructionsChars { return "\(title) (instructions: describeNamespace(\"\(name)\"))" }
        return "\(title)\n// \(commentText(text))"
    }
}

private func argumentString(_ arg: OrderedJSON) throws -> String {
    switch arg {
    case .null: return "null"
    case .bool(let value): return value ? "true" : "false"
    case .number(let raw): return jsNumberText(raw)
    case .string(let text): return text
    case .object:
        // JSON members cannot be functions. An own toString member shadows Object.prototype.toString.
        if arg["toString"] != nil { throw DiscoveryArgumentError("Cannot convert object to primitive value") }
        return "[object Object]"
    case .array(let values):
        return try values.map { value in
            if case .null = value { return "" }
            return try argumentString(value)
        }.joined(separator: ",")
    }
}

private func signature(_ tool: DiscoveryTool, detail: Detail, types: inout TypeWriter) -> String {
    let description = jsTrim(tool.description ?? "")
    let lines: [String]
    if detail == .full || (detail == .hit && description.utf16.count <= hitDescriptionChars) {
        lines = description.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    } else {
        let first = firstSentence(description)
        lines = [first.utf16.count < description.utf16.count ? first + " …" : first]
    }
    let input = tool.input.map { types.render($0, full: detail == .full, input: true) } ?? "unknown"
    let output = tool.output.map { types.render($0, full: detail == .full, input: false) } ?? "unknown"
    var result = lines.filter { !jsTrim($0).isEmpty }.map { "// " + commentText($0) }
    result.append("tools.\(toCodemodeIdentifier(tool.name))(args: \(input)): Promise<\(output)>;")
    return result.joined(separator: "\n")
}

private func brief(_ tool: DiscoveryTool) -> String {
    var required: Set<[UInt8]> = []
    if case .array(let names) = tool.inputSchema?["required"] {
        required = Set(names.compactMap(\.stringValue).map { Array($0.utf8) })
    }
    let params = (tool.inputSchema?["properties"]?.objectEntries ?? []).map { name, _ in
        required.contains(Array(name.utf8)) ? name : name + "?"
    }
    return "\(toCodemodeIdentifier(tool.name))(\(params.joined(separator: ", "))) — \(firstSentence(jsTrim(tool.description ?? "")))"
}

private func firstSentence(_ text: String) -> String {
    let scalars = text.unicodeScalars
    var end = scalars.startIndex
    while end != scalars.endIndex {
        let scalar = scalars[end]
        if scalar == "\n" { break }
        scalars.formIndex(after: &end)
        if scalar == ".", end == scalars.endIndex || jsTrim(String(scalars[end])).isEmpty { break }
    }
    return jsTrim(String(scalars[..<end]))
}

private func commentText(_ text: String) -> String { text.replacingOccurrences(of: "*/", with: "*\\/") }
