import Foundation

/// The shared description from codemode v1.9.0. Hosts can append their own instructions.
public let codemodeDescription = """
Run JavaScript in a sandbox: the input is the raw body of an async function (not JSON, no code fence). Tools are `await tools.<name>(args)`: the tools you are offered, and the tools and namespaces in the `codemode` section. Calls resolve to JSON values, or text for tools without an output type, and reject on failure, unless a tool with an output type resolves with a value reporting it (check its fields). Only what you `return` or `text()` comes back, so filter, join and count inside the script.
Before first use, `return await api(...)` shows APIs: a namespace (signatures, or its tool names when it is large), tools by name (with their whole documentation), or `{ query: "what you want to do", namespace? }` to search. Ask for everything you need in one call; "…" marks text cut short.
Also: `console.log()`, `image(dataUrlOrImageBlock)`, `exit()`, `store(key, value)`/`load(key)` across calls, an optional first line `// @options: {"max_output_tokens": 10000, "timeout_ms": 60000}`.
"""

private let charactersPerToken = 4
private let namespaceLinesCharacters = 4_096
struct SectionEntry {
    let name: String
    let text: String
    let cost: Int
    let index: Int

    static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        (lhs.cost, lhs.index) < (rhs.cost, rhs.index)
    }
}

/// Build the codemode prompt section. The budget counts estimated tokens.
public func codemodeSection(_ catalog: DiscoveryCatalog, budget: Double, inline: Set<String> = []) -> String? {
    guard !catalog.tools.isEmpty || !catalog.namespaces.isEmpty else { return nil }
    let namespaces = catalog.namespaces.sorted {
        $0.name.localizedCompare($1.name) == .orderedAscending
    }
    // Group zero holds tools without a listed namespace. Map preserves the first
    // group position if the caller supplies the same namespace more than once.
    var positions: [Data: Int] = [:]
    for namespace in namespaces where positions[Data(namespace.name.utf8)] == nil {
        positions[Data(namespace.name.utf8)] = positions.count + 1
    }
    var groups = Array(repeating: [SectionEntry](), count: positions.count + 1)
    for (index, tool) in catalog.tools.enumerated() {
        let id = toCodemodeIdentifier(tool.name)
        let heading = id == tool.name ? "### `\(id)`" : "### `\(id)` (`\(tool.name)`)"
        let text = heading + "\n" + jsTrim(renderToolSample(tool))
        let group = tool.namespace.flatMap { positions[Data($0.utf8)] } ?? 0
        let cost = (text.utf16.count + charactersPerToken - 1) / charactersPerToken
        groups[group].append(SectionEntry(name: tool.name, text: text, cost: cost, index: index))
    }

    let shown = selectDeclarations(groups, budget: budget, inline: Set(inline.map { Data($0.utf8) }))
    func declarations(_ group: [SectionEntry]) -> [String] {
        group.compactMap { shown.contains(Data($0.name.utf8)) ? "\n\($0.text)\n" : nil }
    }
    var lines = declarations(groups[0])
    let unlisted = groups[0].filter { !shown.contains(Data($0.name.utf8)) }
    if !unlisted.isEmpty {
        lines.append("Tools scripts can call: " + unlisted.map { toCodemodeIdentifier($0.name) }.joined(separator: ", "))
    }
    if !namespaces.isEmpty {
        lines.append(#"Namespaces of tools scripts can call; a namespace is not a tool, api("<namespace>") shows its tools:"#)
    }
    let heads = namespaces.map { namespace in
        let group = positions[Data(namespace.name.utf8)]
        return namespace.heading(toolsEmpty: group.map { groups[$0].isEmpty } ?? true)
    }
    let namesLength = heads.reduce(0) { $0 + $1.utf16.count + 3 }
    let perLine = Int(floor(Double(namespaceLinesCharacters - namesLength) / Double(max(namespaces.count, 1)))) - 2
    for (namespace, head) in zip(namespaces, heads) {
        let whole = collapseWhitespace(namespace.description ?? "")
        var summary = whole
        if whole.utf16.count > perLine {
            summary = perLine > 1 ? jsTrim(String(decoding: whole.utf16.prefix(perLine - 1), as: UTF16.self)) + "…" : ""
        }
        lines.append("- " + head + (summary.isEmpty ? "" : ": " + summary))
        if let group = positions[Data(namespace.name.utf8)] {
            lines.append(contentsOf: declarations(groups[group]))
        }
    }
    return lines.joined(separator: "\n")
}

/// Try the cheapest remaining declaration in each group once per round.
private func selectDeclarations(_ groups: [[SectionEntry]], budget: Double, inline: Set<Data>) -> Set<Data> {
    var queues = groups.map { entries in
        entries.filter { !inline.contains(Data($0.name.utf8)) }.sorted(by: SectionEntry.precedes)[...]
    }
    var active = queues.indices.filter { !queues[$0].isEmpty }
    var remaining = budget
    var shown = inline
    while !active.isEmpty {
        active = active.filter { index in
            guard let next = queues[index].popFirst() else { return false }
            if Double(next.cost) > remaining { return false }
            remaining -= Double(next.cost)
            shown.insert(Data(next.name.utf8))
            return !queues[index].isEmpty
        }
    }
    return shown
}

/// Describe the results of directly offered tools in first-seen shape order.
public func offeredToolsLine(_ tools: [DiscoveryTool]) -> String? {
    var shapes: [String] = []
    var calls: [Data: [String]] = [:]
    for tool in tools {
        guard let shape = outputShape(tool.name, root: tool.output) else { continue }
        let key = Data(shape.utf8)
        if calls[key] == nil { shapes.append(shape) }
        calls[key, default: []].append("`tools.\(toCodemodeIdentifier(tool.name))()`")
    }
    guard !shapes.isEmpty else { return nil }
    let entries = shapes.map { shape in
        (calls[Data(shape.utf8)] ?? []).joined(separator: ", ") + " to " + shape
    }
    return "In scripts, the tools you are offered resolve to text, except: " + entries.joined(separator: "; ") + "."
}
