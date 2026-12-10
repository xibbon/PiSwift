import Foundation
import PiSwiftAI

/// Keep reference targets in the original tree so titled objects retain their identity.
func resolveSchemaRef(_ ref: String, root: DiscoverySchema) -> DiscoverySchema? {
    guard ref == "#" || ref.utf8.starts(with: "#/".utf8) else { return nil }
    var current = root
    for segment in ref.utf8.dropFirst(2).split(separator: 47) {
        guard let decoded = String(decoding: segment, as: UTF8.self).removingPercentEncoding else { return nil }
        let key = decoded.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
        guard let target = current[key] else { return nil }
        current = target
    }
    switch current.value {
    case .bool, .object: return current
    default: return nil
    }
}

private func validIdentifier(_ name: String) -> Bool {
    func letter(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || byte == 36 || byte == 95
    }
    guard let first = name.utf8.first, letter(first) else { return false }
    return name.utf8.dropFirst().allSatisfy { letter($0) || (48...57).contains($0) }
}

private func union(_ parts: [String]) -> String {
    if parts.contains("unknown") { return "unknown" }
    var seen = Set<[UInt8]>()
    let unique = parts.filter { seen.insert(Array($0.utf8)).inserted }
    return unique.isEmpty ? "never" : unique.joined(separator: " | ")
}

private func compound(_ type: String) -> Bool {
    var depth = 0
    var bytes = type.utf8.makeIterator()
    while let char = bytes.next() {
        switch char {
        case 34:
            while let quoted = bytes.next(), quoted != 34 {
                if quoted == 92 { _ = bytes.next() }
            }
        case 123, 40, 91, 60: depth += 1
        case 125, 41, 93, 62: depth -= 1
        case 124, 38:
            if depth == 0 { return true }
        default: break
        }
    }
    return false
}

extension DiscoverySchema {
    var arrayElements: [DiscoverySchema]? {
        if case .array = value { return children }
        return nil
    }

    var isObject: Bool {
        if case .object = value { return true }
        return false
    }

    var flag: Bool? {
        if case .bool(let flag) = value { return flag }
        return nil
    }
}

/// An answer copies this value to try a namespace view. It keeps the copy only if the view fits.
struct TypeWriter {
    private enum Notes { case whole, short, none }

    private struct Context {
        let root: DiscoverySchema
        let notes: Notes
        let outlined: Bool
        let verbose: Bool
        let tags: Bool
        var resolving = Set<[UInt8]>()
        var expansions = 0
    }

    private struct Named {
        let schema: DiscoverySchema
        let notes: Notes
        let text: String
    }
    private var named = [String: Named]()
    private var titles = [String]()

    var declarations: [String] {
        titles.map { "type \($0) = \(named[$0]!.text);" }
    }

    mutating func render(_ schema: DiscoverySchema, full: Bool, input: Bool) -> String {
        var context = Context(root: schema, notes: full ? .whole : (input ? .short : .none),
                              outlined: !input && !full, verbose: false, tags: false)
        return type(schema, depth: 0, context: &context)
    }

    static func verbose(_ schema: DiscoverySchema?, maxChars: Int? = nil) -> String {
        guard let schema else { return "unknown" }
        func render(tags: Bool) -> String {
            var writer = TypeWriter()
            var context = Context(root: schema, notes: .whole, outlined: false, verbose: true, tags: tags)
            return writer.type(schema, depth: 0, context: &context)
        }
        let text = render(tags: true)
        guard let maxChars, text.utf16.count > maxChars else { return text }
        let shorter = render(tags: false)
        return shorter.utf16.count <= maxChars ? shorter : "unknown"
    }

    private mutating func type(_ schema: DiscoverySchema?, depth: Int, context: inout Context) -> String {
        guard let schema, schema.isObject else { return schema?.flag == false ? "never" : "unknown" }
        if let ref = schema["$ref"]?.string {
            let key = Array(ref.utf8)
            guard context.expansions < 32, !context.resolving.contains(key),
                  let target = resolveSchemaRef(ref, root: context.root) else { return "unknown" }
            context.expansions += 1
            context.resolving.insert(key)
            defer { context.resolving.remove(key) }
            return type(target, depth: depth, context: &context)
        }
        if let constant = schema["const"] { return jsStringify(constant.value) }
        if let values = schema["enum"]?.arrayElements { return union(values.map { jsStringify($0.value) }) }
        if let variants = schema["anyOf"]?.arrayElements ?? schema["oneOf"]?.arrayElements {
            return union(variants.map { type($0, depth: depth, context: &context) })
        }
        if let all = schema["allOf"]?.arrayElements {
            let parts = all.map { type($0, depth: depth, context: &context) }.filter { $0 != "unknown" }
            return parts.isEmpty ? "unknown" : parts.map { $0.contains(" | ") ? "(\($0))" : $0 }.joined(separator: " & ")
        }
        if let types = schema["type"]?.arrayElements {
            return union(types.map { entry in
                let fields = schema.properties.map { ($0.0, $0.0 == "type" ? entry : $0.1) }
                return type(DiscoverySchema(object: fields), depth: depth, context: &context)
            })
        }
        switch schema["type"]?.string {
        case "string": return "string"
        case "integer", "number": return "number"
        case "boolean": return "boolean"
        case "null": return "null"
        case "array": return array(schema, depth: depth, context: &context)
        case "object": return object(schema, depth: depth, context: &context)
        case nil where schema["type"] == nil:
            if schema["properties"]?.isObject == true || schema["additionalProperties"] != nil ||
                (context.verbose && (schema["required"] != nil || schema["properties"] != nil)) {
                return object(schema, depth: depth, context: &context)
            }
            if schema["items"] != nil || (context.verbose && schema["prefixItems"] != nil) {
                return array(schema, depth: depth, context: &context)
            }
            return "unknown"
        default: return "unknown"
        }
    }

    private mutating func array(_ schema: DiscoverySchema, depth: Int, context: inout Context) -> String {
        let items = schema["items"]
        if context.verbose {
            if let items, items.arrayElements == nil {
                return "Array<\(type(items, depth: depth, context: &context))>"
            }
            let tuple = schema["prefixItems"]?.arrayElements ?? items?.arrayElements ?? []
            return tuple.isEmpty ? "unknown[]" :
                "[" + tuple.map { type($0, depth: depth, context: &context) }.joined(separator: ", ") + "]"
        }
        let item = type(items?.arrayElements == nil ? items : nil, depth: depth, context: &context)
        return compound(item) ? "(\(item))[]" : "\(item)[]"
    }

    private mutating func object(_ schema: DiscoverySchema, depth: Int, context: inout Context) -> String {
        let properties = schema["properties"]?.properties ?? []
        if context.verbose { return verboseObject(schema, depth: depth, context: &context) }
        if properties.isEmpty {
            if let additional = schema["additionalProperties"], additional.isObject {
                return "Record<string, \(type(additional, depth: depth + 1, context: &context))>"
            }
            return schema["properties"]?.isObject == true && schema["additionalProperties"]?.flag != true ? "{}" : "object"
        }
        if context.outlined && depth >= 2 { return "{…}" }
        let title = schema["title"]?.string.flatMap { validIdentifier($0) && depth > 0 && !context.outlined ? $0 : nil }
        let declared = title.flatMap { named[$0] }
        if let declared, declared.schema === schema, declared.notes == context.notes, let title { return title }
        let required = Set(schema["required"]?.children.compactMap { $0.string.map { Array($0.utf8) } } ?? [])
        let members = properties.map { name, field in
            let key = validIdentifier(name) ? name : jsQuote(name)
            let optional = required.contains(Array(name.utf8)) ? "" : "?"
            let member = type(field, depth: depth + 1, context: &context)
            return "\(key)\(optional): \(member)\(note(field, notes: context.notes))"
        }
        let text = "{ \(members.joined(separator: "; ")) }"
        guard let title, declared == nil else { return text }
        if named[title] == nil { titles.append(title) }
        named[title] = Named(schema: schema, notes: context.notes, text: text)
        return title
    }

    private func note(_ field: DiscoverySchema, notes: Notes) -> String {
        guard notes != .none, let description = field["description"]?.string else { return "" }
        var text = collapseWhitespace(description)
        if text.utf8.last == 46 { text = String(decoding: text.utf8.dropLast(), as: UTF8.self) }
        guard !text.isEmpty else { return "" }
        if notes == .short && text.utf16.count > 120 {
            text = jsTrim(String(decoding: text.utf16.prefix(119), as: UTF16.self)) + "…"
        }
        return " /* " + text.replacingOccurrences(of: "*/", with: "*\\/") + " */"
    }

    private mutating func verboseObject(_ schema: DiscoverySchema, depth: Int, context: inout Context) -> String {
        let fields = (schema["properties"]?.properties ?? []).sorted { $0.0.utf16.lexicographicallyPrecedes($1.0.utf16) }
        let required = Set(schema["required"]?.children.compactMap { $0.string.map { Array($0.utf8) } } ?? [])
        var members = fields.map { name, field in
            let key = validIdentifier(name) ? name : jsQuote(name)
            let optional = required.contains(Array(name.utf8)) ? "" : "?"
            return "\(key)\(optional): \(type(field, depth: depth + 1, context: &context));"
        }
        if let additional = schema["additionalProperties"], additional.flag != false {
            members.append("[key: string]: \(type(additional, depth: depth + 1, context: &context));")
        } else if fields.isEmpty && schema["additionalProperties"] == nil {
            members.append("[key: string]: unknown;")
        }
        if members.isEmpty { return "{}" }
        let comments = fields.map { _, field in
            var lines = (field["description"]?.string ?? "")
                .components(separatedBy: CharacterSet(charactersIn: "\r\n\u{2028}\u{2029}"))
                .map(jsTrim).filter { !$0.isEmpty }
            if context.tags {
                let tags = constraintTags(field)
                if !tags.isEmpty { lines.append(tags) }
            }
            return lines
        }
        guard comments.contains(where: { !$0.isEmpty }) else { return "{ \(members.joined(separator: " ")) }" }
        var lines = ["{"]
        for (index, comment) in comments.enumerated() {
            lines += comment.map { "  // \($0)" }
            lines.append("  " + members[index].replacingOccurrences(of: "\n", with: "\n  "))
        }
        lines += members.dropFirst(fields.count).map { "  " + $0 }
        lines.append("}")
        return lines.joined(separator: "\n")
    }
}
