import Foundation
import PiSwiftAI

/// The sample used by the legacy globals and the inline prompt section.
package func renderToolSample(_ tool: DiscoveryTool) -> String {
    let args = TypeWriter.verbose(tool.input, maxChars: 16_000)
    let result = TypeWriter.verbose(tool.output)
    let signature = "\(toCodemodeIdentifier(tool.name))(args: \(args)): Promise<\(result)>;"
    return """
        \(jsTrim(tool.description ?? ""))

        codemode tool declaration:
        ```ts
        declare const tools: { \(signature) };
        ```
        """
}

private let keywords = [
    "minimum", "exclusiveMinimum", "maximum", "exclusiveMaximum", "multipleOf", "minLength",
    "maxLength", "pattern", "format", "minItems", "maxItems",
]
private let lowerBounds: Set<String> = ["minimum", "exclusiveMinimum", "minLength", "minItems"]
private let upperBounds: Set<String> = ["maximum", "exclusiveMaximum", "maxLength", "maxItems"]

private func constraintValue(_ field: DiscoverySchema, _ keyword: String) -> DiscoverySchema? {
    // Draft-04 uses a boolean with an ordinary bound to express an exclusive bound.
    switch keyword {
    case "minimum" where field["exclusiveMinimum"]?.flag == true,
         "maximum" where field["exclusiveMaximum"]?.flag == true:
        return nil
    case "exclusiveMinimum" where field["exclusiveMinimum"]?.flag == true:
        return field["minimum"]
    case "exclusiveMaximum" where field["exclusiveMaximum"]?.flag == true:
        return field["maximum"]
    default:
        return field[keyword]
    }
}

func constraintTags(_ field: DiscoverySchema) -> String {
    guard field.isObject else { return "" }
    let variants = field["anyOf"]?.arrayElements ?? field["oneOf"]?.arrayElements ?? []
    let nonNull = variants.filter { $0["type"]?.string != "null" }
    let schemas = nonNull.count == 1 && nonNull[0].isObject ? [field, nonNull[0]] : [field]
    var tags = [String]()
    if schemas.contains(where: {
        $0["type"]?.string == "integer" || $0["type"]?.children.contains(where: { $0.string == "integer" }) == true
    }) {
        tags.append("@integer")
    }
    for keyword in keywords {
        let values = schemas.compactMap { constraintValue($0, keyword) }
        if lowerBounds.contains(keyword) || upperBounds.contains(keyword) {
            let numbers: [Double] = values.compactMap {
                if case .number(let text) = $0.value { return Double(text) }
                return nil
            }
            let bound = numbers.first(where: \.isNaN) ?? (lowerBounds.contains(keyword) ? numbers.max() : numbers.min())
            if let bound { tags.append("@\(keyword) \(jsNumberText(String(bound)))") }
            continue
        }
        var seenText = Set<[UInt8]>()
        var seenNumbers = Set<String>()
        for value in values {
            switch value.value {
            case .string(let text) where seenText.insert(Array(text.utf8)).inserted:
                tags.append("@\(keyword) \(text)")
            case .number(let lexical):
                let text = jsNumberText(lexical)
                if seenNumbers.insert(text).inserted { tags.append("@\(keyword) \(text)") }
            default: break
            }
        }
    }
    if schemas.contains(where: { $0["uniqueItems"]?.flag == true }) { tags.append("@uniqueItems") }
    if let value = field["default"] {
        switch value.value {
        case .null: break
        default: tags.append("@default \(jsStringify(value.value))")
        }
    }
    if field["deprecated"]?.flag == true { tags.append("@deprecated") }
    return tags.filter { $0.utf16.count <= 80 }.map { tag in
        tag.replacingOccurrences(of: "\r", with: "\\u000d")
            .replacingOccurrences(of: "\n", with: "\\u000a")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }.joined(separator: " ")
}

/// Describe a tool result in the prompt. A string result needs no entry.
public func describeToolOutput(_ name: String, schema: OrderedJSON?) -> String? {
    outputShape(name, root: schema.map(DiscoverySchema.init))
}

func outputShape(_ name: String, root: DiscoverySchema?) -> String? {
    let type = TypeWriter.verbose(root)
    if type == "string" { return nil }
    if let root, let fields = describeFields(root, root: root, depth: 1) ?? describeVariants(root) {
        return "`\(fields)`"
    }
    if !type.utf8.contains(10) { return "`\(type)`" }
    return "a value; `await api(\(jsQuote(name)))` shows its type"
}

private func followRef(_ node: DiscoverySchema, root: DiscoverySchema) -> DiscoverySchema {
    var seen = Set<ObjectIdentifier>()
    var current = node
    while seen.insert(ObjectIdentifier(current)).inserted, let ref = current["$ref"]?.string,
          let target = resolveSchemaRef(ref, root: root) {
        current = target
    }
    return current
}

private func describeFields(_ node: DiscoverySchema, root: DiscoverySchema, depth: Int) -> String? {
    let resolved = followRef(node, root: root)
    guard resolved["type"]?.string == "object", let properties = resolved["properties"] else { return nil }
    let fields: [(String, DiscoverySchema)]
    switch properties.value {
    case .object: fields = properties.properties
    case .array: fields = properties.children.enumerated().map { (String($0.offset), $0.element) }
    default: return nil
    }
    let required = Set(resolved["required"]?.children.compactMap { $0.string.map { Array($0.utf8) } } ?? [])
    let names = fields.map { name, field in
        let constant = followRef(field, root: root)["const"].map { jsStringify($0.value) }
        let nested = constant ?? (depth > 0 ? describeFields(field, root: root, depth: depth - 1) : nil)
        let optional = required.contains(Array(name.utf8)) ? "" : "?"
        return name + optional + (nested.map { ": " + $0 } ?? "")
    }
    return "{ \(names.joined(separator: ", ")) }"
}

private func describeVariants(_ root: DiscoverySchema) -> String? {
    let schema = followRef(root, root: root)
    let variants: DiscoverySchema?
    if let anyOf = schema["anyOf"] {
        if case .null = anyOf.value { variants = schema["oneOf"] } else { variants = anyOf }
    } else {
        variants = schema["oneOf"]
    }
    guard let array = variants?.arrayElements, !array.isEmpty else { return nil }
    let fields = array.compactMap { describeFields($0, root: root, depth: 0) }
    return fields.count == array.count ? fields.joined(separator: " | ") : nil
}
