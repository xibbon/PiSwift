import Foundation

/// Read legacy metadata on demand so that its traversal limits also bound conversion work.
private enum SearchSchema {
    case ordered(DiscoverySchema)
    case dictionary([String: Any])

    private static func legacyNode(_ value: Any?) -> Self? {
        (value as? [String: Any]).map(Self.dictionary)
    }

    func string(_ key: String) -> String? {
        switch self {
        case .ordered(let schema): schema[key]?.string
        case .dictionary(let schema): schema[key] as? String
        }
    }

    func child(_ key: String) -> Self? {
        switch self {
        case .ordered(let schema): schema[key].flatMap(Self.orderedObject)
        case .dictionary(let schema): Self.legacyNode(schema[key])
        }
    }

    private static func orderedObject(_ schema: DiscoverySchema) -> Self? {
        guard case .object = schema.value else { return nil }
        return .ordered(schema)
    }

    func forEachProperty(_ visit: (String, Self?) -> Bool) {
        switch self {
        case .ordered(let schema):
            for (key, value) in schema["properties"]?.properties ?? [] {
                if !visit(key, Self.orderedObject(value)) { break }
            }
        case .dictionary(let schema):
            guard let properties = schema["properties"] as? [String: Any] else { return }
            for key in properties.keys.sorted() {
                if !visit(key, Self.legacyNode(properties[key])) { break }
            }
        }
    }

    func forEachVariant(_ key: String, _ visit: (Self) -> Void) {
        switch self {
        case .ordered(let schema):
            for item in schema[key]?.children ?? [] {
                if let node = Self.orderedObject(item) { visit(node) }
            }
        case .dictionary(let schema):
            for item in schema[key] as? [Any] ?? [] {
                if let node = Self.legacyNode(item) { visit(node) }
            }
        }
    }

    enum Identity: Hashable {
        case object(ObjectIdentifier)
        case path([String])
    }

    func resolve(_ ref: String) -> (Identity, Self)? {
        switch self {
        case .ordered(let root):
            guard let target = resolveSchemaRef(ref, root: root), let node = Self.orderedObject(target) else { return nil }
            return (.object(ObjectIdentifier(target)), node)
        case .dictionary(let root):
            // The legacy Swift entry point permits empty object keys in a pointer.
            guard ref == "#" || ref.hasPrefix("#/") else { return nil }
            var current = root
            var path: [String] = []
            if ref != "#" {
                for segment in ref.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false) {
                    guard let decoded = String(segment).removingPercentEncoding else { return nil }
                    let key = decoded.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
                    guard let next = current[key] as? [String: Any] else { return nil }
                    current = next
                    path.append(key)
                }
            }
            return (.path(path), .dictionary(current))
        }
    }
}

private struct SearchText {
    let root: SearchSchema?
    let bounded: Bool
    var seen: Set<SearchSchema.Identity> = []
    var parts: [String] = []
    var nodes = 0
    var bytes = 0

    init(description: String?, root: SearchSchema?, bounded: Bool) {
        self.root = root
        self.bounded = bounded
        if let (identity, _) = root?.resolve("#") { seen.insert(identity) }
        append(description ?? "")
        collect(root, depth: 0)
    }

    var hasCapacity: Bool { !bounded || (nodes < 4_096 && bytes < 1_000_000) }

    mutating func append(_ value: String) {
        guard bounded else {
            if !jsTrim(value).isEmpty { parts.append(value) }
            return
        }
        let separator = parts.isEmpty ? 0 : 1
        let remaining = 1_000_000 - bytes - separator
        guard remaining > 0 else { return }
        let prefix = value.utf8.prefix(remaining)
        var end = prefix.endIndex
        // A valid UTF-8 prefix can end inside its last scalar.
        while end > prefix.startIndex {
            if let text = String(bytes: prefix[..<end], encoding: .utf8) {
                parts.append(text)
                bytes += separator + text.utf8.count
                break
            }
            end = prefix.index(before: end)
        }
    }

    mutating func collect(_ schema: SearchSchema?, depth: Int) {
        guard let schema, hasCapacity, !bounded || depth <= 64 else { return }
        nodes += 1
        if let ref = schema.string("$ref"), let (identity, target) = root?.resolve(ref),
           seen.insert(identity).inserted {
            collect(target, depth: depth + 1)
        }
        if let description = schema.string("description") { append(description) }
        schema.forEachProperty { key, value in
            guard hasCapacity else { return false }
            append(key)
            collect(value, depth: depth + 1)
            return true
        }
        collect(schema.child("items"), depth: depth + 1)
        for key in ["anyOf", "oneOf", "allOf"] {
            schema.forEachVariant(key) { collect($0, depth: depth + 1) }
        }
    }
}

func toolSearchText(_ tool: DiscoveryTool) -> String {
    SearchText(description: tool.description, root: tool.input.map(SearchSchema.ordered), bounded: false)
        .parts.joined(separator: " ")
}

/// Preserve the Swift coding agent's original bounds across both text fields.
package func legacySearchDocument(name: String, description: String, parameters: [String: Any]?,
                                  namespaceText: String?) -> SearchDocument {
    var builder = SearchText(description: description, root: parameters.map(SearchSchema.dictionary), bounded: true)
    let text = builder.parts.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: " ")
    builder.parts.removeAll()
    if let namespaceText { builder.append(namespaceText) }
    return SearchDocument(name: name, text: text, namespaceText: builder.parts.joined(separator: " "))
}
