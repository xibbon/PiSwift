/// The tag replaces each invalid Unicode code point with one underscore.
public func toCodemodeIdentifier(_ name: String) -> String {
    var result = ""
    for scalar in name.unicodeScalars {
        switch scalar.value {
        case 36, 65...90, 95, 97...122:
            result.unicodeScalars.append(scalar)
        case 48...57 where !result.isEmpty:
            result.unicodeScalars.append(scalar)
        default:
            result.append("_")
        }
    }
    return result.isEmpty ? "_" : result
}

/// Lowercase first. Then keep only ASCII letters and digits.
public func comparableName(_ name: String) -> String {
    let bytes = name.lowercased().utf8.filter { (97...122).contains($0) || (48...57).contains($0) }
    return String(decoding: bytes, as: UTF8.self)
}

/// Select an exact name first. Otherwise require a single comparable match.
public func findToolNamed<T>(_ tools: [T], name: String, by toolName: (T) -> String) -> T? {
    if let exact = tools.first(where: { toolName($0).utf16.elementsEqual(name.utf16) }) { return exact }
    let wanted = comparableName(name)
    let close = tools.filter { comparableName(toolName($0)).utf8.elementsEqual(wanted.utf8) }
    return close.count == 1 ? close[0] : nil
}

public func findToolNamed(_ tools: [DiscoveryTool], name: String) -> DiscoveryTool? {
    findToolNamed(tools, name: name, by: \.name)
}

/// The prelude has already restored the namespace spelling. Match the literal prefix.
public func pendingNamespaceOf(_ name: String, namespaces: [String]) -> String? {
    var found: String?
    for namespace in namespaces where name.utf16.starts(with: (namespace + "__").utf16) {
        if namespace.utf16.count > (found?.utf16.count ?? -1) { found = namespace }
    }
    return found
}
