// Declaration rendering copied from Sources/PiSwiftCodingAgent/Codemode/Declarations.swift.
import Foundation
import CoreFoundation
import PiSwiftAI
import PiSwiftChord
import PiSwiftCodemodeDiscovery

public let defaultCodemodeInputSchemaMaxChars = 16_000

/// The script-visible description of a tool or global. C5b can attach execution separately.
public struct CodemodeDeclaration: Sendable {
    public var name: String
    public var description: String?
    public var inputSchema: AnyCodable?
    public var outputSchema: AnyCodable?
    public var signature: String?

    public init(name: String, description: String? = nil, inputSchema: AnyCodable? = nil,
                outputSchema: AnyCodable? = nil, signature: String? = nil) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.signature = signature
    }


}

public func toCodemodeIdentifier(_ name: String) -> String {
    var result = ""
    for scalar in name.unicodeScalars {
        let ascii = scalar.value
        let valid = (65...90).contains(ascii) || (97...122).contains(ascii) || ascii == 95 || ascii == 36 ||
            (!result.isEmpty && (48...57).contains(ascii))
        result += valid ? String(scalar) : "_"
    }
    return result.isEmpty ? "_" : result
}

/// Return a diagnostic when two names resolve to the same JavaScript property.
public func codemodeToolIdentifierCollision(_ names: [String]) -> String? {
    codemodeToolIdentifierCollision(names.map { ($0, toCodemodeIdentifier($0)) })
}

func codemodeToolIdentifierCollision(_ entries: [(name: String, identifier: String)]) -> String? {
    var namesByIdentifier: [String: String] = [:]
    for (name, identifier) in entries {
        if let previous = namesByIdentifier[identifier] {
            return "Tools \"\(previous)\" and \"\(name)\" use the same JavaScript identifier \"\(identifier)\"."
        }
        namesByIdentifier[identifier] = name
    }
    return nil
}

private func object(_ value: Any?) -> [String: Any]? { value as? [String: Any] }
private func string(_ value: Any?) -> String? { value as? String }
private func array(_ value: Any?) -> [Any]? { value as? [Any] }
private func boolean(_ value: Any?) -> Bool? {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
    return number.boolValue
}
private func number(_ value: Any?) -> NSNumber? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    return number
}
private func jsonString(_ value: Any) -> String? {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes, .sortedKeys]) else { return nil }
    return String(data: data, encoding: .utf8)
}

// JavaScript uses decimal notation from 1e-6 through values below 1e21.
private func constraintNumberText(_ number: Double) -> String {
    if number.isNaN { return "NaN" }
    if number == .infinity { return "Infinity" }
    if number == -.infinity { return "-Infinity" }
    if number == 0 { return "0" }
    let negative = number < 0 ? "-" : ""
    let parts = String(abs(number)).lowercased().split(separator: "e")
    let mantissa = String(parts[0])
    let exponent = parts.count == 2 ? Int(parts[1]) ?? 0 : 0
    let decimal = mantissa.split(separator: ".", omittingEmptySubsequences: false)
    let whole = String(decimal[0])
    var digits = whole + (decimal.count == 2 ? String(decimal[1]) : "")
    let decimalPosition = whole.count + exponent
    while digits.count > 1 && digits.last == "0" { digits.removeLast() }
    if abs(number) >= 1e-6 && abs(number) < 1e21 {
        if decimalPosition <= 0 {
            return negative + "0." + String(repeating: "0", count: -decimalPosition) + digits
        }
        if decimalPosition >= digits.count {
            return negative + digits + String(repeating: "0", count: decimalPosition - digits.count)
        }
        let position = digits.index(digits.startIndex, offsetBy: decimalPosition)
        return negative + digits[..<position] + "." + digits[position...]
    }
    let fraction = digits.count > 1 ? "." + digits.dropFirst() : ""
    return negative + String(digits.prefix(1)) + fraction + "e" + (exponent >= 0 ? "+" : "") + String(exponent)
}

private func constraintDefaultJSON(_ value: Any) -> String? {
    if value is NSNull { return "null" }
    if let flag = boolean(value) { return flag ? "true" : "false" }
    if let number = number(value) {
        return number.doubleValue.isFinite ? constraintNumberText(number.doubleValue) : "null"
    }
    if let values = array(value) {
        var items: [String] = []
        for value in values {
            guard let item = constraintDefaultJSON(value) else { return nil }
            items.append(item)
        }
        return "[" + items.joined(separator: ",") + "]"
    }
    if let fields = object(value) {
        var members: [String] = []
        for key in fields.keys.sorted() {
            guard let name = jsonString(key), let item = constraintDefaultJSON(fields[key]!) else { return nil }
            members.append(name + ":" + item)
        }
        return "{" + members.joined(separator: ",") + "}"
    }
    return jsonString(value)
}
private func union(_ members: [String]) -> String {
    var unique: [String] = []
    for member in members where !unique.contains(member) { unique.append(member) }
    if unique.contains("unknown") { return "unknown" }
    return unique.isEmpty ? "never" : unique.joined(separator: " | ")
}

private struct SchemaContext {
    let root: Any
    let tags: Bool
    var resolving: Set<String> = []
    var expansions = 0

    func resolve(_ ref: String) -> Any? {
        guard ref == "#" || ref.hasPrefix("#/") else { return nil }
        var current: Any = root
        for segment in ref.dropFirst(2).split(separator: "/").filter({ !$0.isEmpty }) {
            // v1.5.2 codemode/src/declarations.ts:156-181 rejects malformed URI escapes.
            guard let decoded = String(segment).removingPercentEncoding else { return nil }
            let key = decoded.replacingOccurrences(of: "~1", with: "/")
                .replacingOccurrences(of: "~0", with: "~")
            guard let next = object(current)?[key] else { return nil }
            current = next
        }
        return boolean(current) != nil || object(current) != nil ? current : nil
    }
}

public func schemaToType(_ schema: AnyCodable, maxChars: Int? = nil) -> String {
    func render(tags: Bool) -> String {
        var context = SchemaContext(root: schema.value, tags: tags)
        return typeText(schema.value, &context)
    }
    let rendered = render(tags: true)
    guard let maxChars, rendered.utf16.count > maxChars else { return rendered }
    let untagged = render(tags: false)
    return untagged.utf16.count <= maxChars ? untagged : "unknown"
}

public func schemaToType(_ schema: [String: AnyCodable], maxChars: Int? = nil) -> String {
    schemaToType(AnyCodable(schema.mapValues(\.value)), maxChars: maxChars)
}

private func typeText(_ value: Any, _ context: inout SchemaContext) -> String {
    if let flag = boolean(value) { return flag ? "unknown" : "never" }
    guard let schema = object(value) else { return "unknown" }
    if let ref = string(schema["$ref"]) {
        guard !context.resolving.contains(ref), context.expansions < 32,
              let target = context.resolve(ref) else { return "unknown" }
        context.expansions += 1
        context.resolving.insert(ref)
        defer { context.resolving.remove(ref) }
        return typeText(target, &context)
    }
    if let constant = schema["const"] { return jsonString(constant) ?? "unknown" }
    if let values = array(schema["enum"]) { return union(values.map { jsonString($0) ?? "unknown" }) }
    if let variants = array(schema["anyOf"]) ?? array(schema["oneOf"]) {
        return union(variants.map { typeText($0, &context) })
    }
    if let all = array(schema["allOf"]) {
        let parts = all.map { typeText($0, &context) }.filter { $0 != "unknown" }
        return parts.isEmpty ? "unknown" : parts.map { $0.contains(" | ") ? "(\($0))" : $0 }.joined(separator: " & ")
    }
    if let types = array(schema["type"]) {
        return union(types.map { entry in
            var copy = schema
            copy["type"] = entry
            return typeText(copy, &context)
        })
    }
    switch string(schema["type"]) {
    case "string": return "string"
    case "number", "integer": return "number"
    case "boolean": return "boolean"
    case "null": return "null"
    case "array": return arrayType(schema, &context)
    case "object": return objectType(schema, &context)
    case nil:
        if schema["properties"] != nil || schema["additionalProperties"] != nil || schema["required"] != nil {
            return objectType(schema, &context)
        }
        if schema["items"] != nil || schema["prefixItems"] != nil { return arrayType(schema, &context) }
        return "unknown"
    default: return "unknown"
    }
}

private func arrayType(_ schema: [String: Any], _ context: inout SchemaContext) -> String {
    if let items = schema["items"], array(items) == nil { return "Array<\(typeText(items, &context))>" }
    let tuple = array(schema["prefixItems"]) ?? array(schema["items"]) ?? []
    return tuple.isEmpty ? "unknown[]" : "[\(tuple.map { typeText($0, &context) }.joined(separator: ", "))]"
}

private func propertyKey(_ name: String) -> String {
    let valid = !name.isEmpty && toCodemodeIdentifier(name) == name
    return valid ? name : (jsonString(name) ?? "\"\(name)\"")
}

private func constraintTags(_ value: Any?) -> String {
    guard let property = object(value) else { return "" }
    let variants = array(property["anyOf"]) ?? array(property["oneOf"]) ?? []
    let nonNull = variants.filter { string(object($0)?["type"]) != "null" }
    var schemas = [property]
    if nonNull.count == 1, let branch = object(nonNull[0]) { schemas.append(branch) }
    // Draft-04 uses boolean exclusive bounds with minimum and maximum.
    schemas = schemas.map { schema in
        var copy = schema
        if boolean(schema["exclusiveMinimum"]) == true {
            copy["exclusiveMinimum"] = schema["minimum"]
            copy.removeValue(forKey: "minimum")
        }
        if boolean(schema["exclusiveMaximum"]) == true {
            copy["exclusiveMaximum"] = schema["maximum"]
            copy.removeValue(forKey: "maximum")
        }
        return copy
    }
    var tags: [String] = []
    if schemas.contains(where: { string($0["type"]) == "integer" || (array($0["type"]) ?? []).contains { string($0) == "integer" } }) {
        tags.append("@integer")
    }
    let keywords = ["minimum", "exclusiveMinimum", "maximum", "exclusiveMaximum", "multipleOf",
                    "minLength", "maxLength", "pattern", "format", "minItems", "maxItems"]
    let lowerBounds: Set<String> = ["minimum", "exclusiveMinimum", "minLength", "minItems"]
    let upperBounds: Set<String> = ["maximum", "exclusiveMaximum", "maxLength", "maxItems"]
    for keyword in keywords {
        let values = schemas.compactMap { $0[keyword] }
        if lowerBounds.contains(keyword) || upperBounds.contains(keyword) {
            let numbers = values.compactMap { number($0)?.doubleValue }
            let bound = numbers.first { $0.isNaN } ?? (lowerBounds.contains(keyword) ? numbers.max() : numbers.min())
            if let bound { tags.append("@\(keyword) \(constraintNumberText(bound))") }
            continue
        }
        var seenNumbers: [Double] = []
        var seenStrings: Set<[UInt16]> = []
        for value in values {
            if let number = number(value)?.doubleValue,
               !seenNumbers.contains(where: { $0 == number || ($0.isNaN && number.isNaN) }) {
                seenNumbers.append(number)
                tags.append("@\(keyword) \(constraintNumberText(number))")
            } else if let text = string(value), seenStrings.insert(Array(text.utf16)).inserted {
                tags.append("@\(keyword) \(text)")
            }
        }
    }
    if schemas.contains(where: { boolean($0["uniqueItems"]) == true }) { tags.append("@uniqueItems") }
    // Annotations come from the property, rather than its nullable branch.
    if let value = property["default"], !(value is NSNull), let text = constraintDefaultJSON(value) {
        tags.append("@default \(text)")
    }
    if boolean(property["deprecated"]) == true { tags.append("@deprecated") }
    return tags.filter { $0.utf16.count <= 80 }.map { tag in
        tag.replacingOccurrences(of: "\r", with: "\\u000d")
            .replacingOccurrences(of: "\n", with: "\\u000a")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }.joined(separator: " ")
}

private func objectType(_ schema: [String: Any], _ context: inout SchemaContext) -> String {
    let properties = object(schema["properties"]) ?? [:]
    let required = Set((array(schema["required"]) ?? []).compactMap { string($0) })
    // JavaScript's default Array.sort compares UTF-16 code units.
    let names = properties.keys.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
    var members = names.map { name in
        "\(propertyKey(name))\(required.contains(name) ? "" : "?"): \(typeText(properties[name]!, &context));"
    }
    if let additional = schema["additionalProperties"], boolean(additional) != false {
        members.append("[key: string]: \(boolean(additional) == true ? "unknown" : typeText(additional, &context));")
    } else if schema["additionalProperties"] == nil && names.isEmpty {
        members.append("[key: string]: unknown;")
    }
    if members.isEmpty { return "{}" }
    let comments = names.map { name -> [String] in
        let description = string(object(properties[name])?["description"]) ?? ""
        var lines = description.components(separatedBy: CharacterSet(charactersIn: "\r\n\u{2028}\u{2029}"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let tags = context.tags ? constraintTags(properties[name]) : ""
        if !tags.isEmpty { lines.append(tags) }
        return lines
    }
    if !comments.contains(where: { !$0.isEmpty }) { return "{ \(members.joined(separator: " ")) }" }
    var lines = ["{"]
    for (index, comment) in comments.enumerated() {
        for line in comment { lines.append("  // \(line)") }
        lines.append("  " + members[index].replacingOccurrences(of: "\n", with: "\n  "))
    }
    for member in members.dropFirst(names.count) { lines.append("  " + member) }
    lines.append("}")
    return lines.joined(separator: "\n")
}

@available(*, deprecated, message: "Codemode renders output schemas as plain types.")
public func mcpStructuredContentSchema(_ schema: AnyCodable?) -> AnyCodable? {
    guard let schema, let properties = object(object(schema.value)?["properties"]),
          let content = object(properties["content"]), string(content["type"]) == "array",
          let items = object(content["items"]), string(items["type"]) == "object",
          string(object(properties["isError"])?["type"]) == "boolean",
          string(object(properties["_meta"])?["type"]) == "object" else { return nil }
    if let structured = properties["structuredContent"], object(structured) != nil || boolean(structured) != nil {
        return AnyCodable(structured)
    }
    return AnyCodable(true)
}

public func renderToolOutputType(_ schema: AnyCodable?) -> String {
    return schema.map { schemaToType($0) } ?? "unknown"
}

public func renderToolSignature(_ tool: CodemodeDeclaration, inputMaxChars: Int = defaultCodemodeInputSchemaMaxChars) -> String {
    let input = tool.inputSchema.map { schemaToType($0, maxChars: inputMaxChars) } ?? "unknown"
    return "\(toCodemodeIdentifier(tool.name))(args: \(input)): Promise<\(renderToolOutputType(tool.outputSchema))>;"
}

public func renderToolSample(_ tool: CodemodeDeclaration, inputMaxChars: Int = defaultCodemodeInputSchemaMaxChars) -> String {
    let declaration = "declare const tools: { \(renderToolSignature(tool, inputMaxChars: inputMaxChars)) };"
    return "\(tool.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")\n\ncodemode tool declaration:\n```ts\n\(declaration)\n```"
}

private func docComment(_ description: String?, indent: String) -> String {
    guard let text = description?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return "" }
    let lines = text.replacingOccurrences(of: "*/", with: "*\\/")
        .replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    if lines.count == 1 { return "\(indent)/** \(lines[0]) */\n" }
    return "\(indent)/**\n" + lines.map { "\(indent) *\($0.isEmpty ? "" : " \($0)")" }.joined(separator: "\n") + "\n\(indent) */\n"
}

private func renderGlobal(_ head: String, _ global: CodemodeDeclaration, indent: String) -> String {
    if let signature = global.signature { return "\(docComment(global.description, indent: indent))\(indent)\(head)\(signature);" }
    let input = global.inputSchema.map { schemaToType($0) } ?? "unknown"
    let output = global.outputSchema.map { schemaToType($0) } ?? "unknown"
    return "\(docComment(global.description, indent: indent))\(indent)\(head)(args: \(input)): Promise<\(output)>;"
}

public func renderDeclarations(tools: [CodemodeDeclaration] = [], globals: [CodemodeDeclaration] = []) -> String {
    var sections: [String] = []
    if !tools.isEmpty {
        let members = tools.map { docComment($0.description, indent: "  ") + "  " + renderToolSignature($0) }
        sections.append("declare const tools: {\n\(members.joined(separator: "\n"))\n};")
    }
    var namespaces: [String: [String]] = [:]
    var namespaceOrder: [String] = []
    for global in globals {
        guard let dot = global.name.firstIndex(of: ".") else {
            sections.append(renderGlobal("declare function \(global.name)", global, indent: ""))
            continue
        }
        let namespace = String(global.name[..<dot])
        if namespaces[namespace] == nil { namespaces[namespace] = []; namespaceOrder.append(namespace) }
        namespaces[namespace]!.append(renderGlobal(String(global.name[global.name.index(after: dot)...]), global, indent: "  "))
    }
    for namespace in namespaceOrder {
        sections.append("declare const \(namespace): {\n\(namespaces[namespace]!.joined(separator: "\n"))\n};")
    }
    return sections.joined(separator: "\n\n")
}

/// The fixed description, with the model reference when the host enables it.
func durableCodemodeDescription(models: Bool) -> String {
    let description = PiSwiftCodemodeDiscovery.codemodeDescription
    return models ? description + "\n\n" + codemodeModelsDescription : description
}

@available(*, deprecated, message: "Use the description on the registered codemode tool.")
public func codemodeDescription(models: Bool) -> String {
    durableCodemodeDescription(models: models)
}

private func discoveryTool(_ tool: ToolRegistration, namespace: String? = nil) throws -> DiscoveryTool {
    let output = tool.structuredOutputSchema.map(JSONValue.object) ?? ["type": "string"]
    return try DiscoveryTool(name: tool.name, description: tool.description,
                             inputSchema: tool.discoveryInputSchema(), outputSchema: orderedJSON(from: output),
                             namespace: namespace)
}

public func codemodeSample(of tool: ToolRegistration) throws -> String {
    try PiSwiftCodemodeDiscovery.renderToolSample(discoveryTool(tool))
}

private func namespacesOf<Key: Hashable>(_ extensions: [Extension], keyedBy keyOf: (String) -> Key) -> [Key: ToolNamespace] {
    var result: [Key: ToolNamespace] = [:]
    var seen = Set<Key>()
    for item in extensions {
        for tool in item.tools {
            let key = keyOf(tool.name)
            if seen.insert(key).inserted, let namespace = tool.namespace ?? item.namespace { result[key] = namespace }
        }
    }
    return result
}

/// Use the tool namespace or its extension's namespace from the first registration for each tool name.
public func namespacesOf(_ extensions: [Extension]) -> [String: ToolNamespace] {
    namespacesOf(extensions, keyedBy: { $0 })
}

/// Return the first declaration for each name in locale order.
public func declaredNamespaces(_ extensions: [Extension]) -> [ToolNamespace] {
    var seen = Set<Data>()
    var namespaces: [ToolNamespace] = []
    func declare(_ namespace: ToolNamespace?) {
        if let namespace, seen.insert(Data(namespace.name.utf8)).inserted {
            namespaces.append(namespace)
        }
    }
    for item in extensions {
        declare(item.namespace)
        for namespace in item.namespaces { declare(namespace) }
        for tool in item.tools { declare(tool.namespace) }
    }
    return namespaces.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
}

private func discoveryCatalog(tools: [ToolRegistration], extensions: [Extension]) throws -> DiscoveryCatalog {
    let owners = namespacesOf(extensions, keyedBy: { Data($0.utf8) })
    return try DiscoveryCatalog(
        tools: tools.map { try discoveryTool($0, namespace: owners[Data($0.name.utf8)]?.name) },
        namespaces: declaredNamespaces(extensions).map {
            DiscoveryNamespace(name: $0.name, description: $0.description, instructions: $0.instructions,
                               pending: $0.pending == true)
        })
}

/// Return the tools that scripts can call on this agent and the namespaces its extensions declare.
public func discoveryCatalog(_ agent: Agent) throws -> DiscoveryCatalog {
    let tools = agent.callable.filter { !$0.name.utf8.starts(with: codemodeInternalPrefix.utf8) }
    return try discoveryCatalog(tools: tools, extensions: agent.extensions)
}

/// Describe the offered results, script-only tools and selected namespaces for this prompt.
public func codemodeSection(tools: [ToolRegistration], extensions: [Extension], inlineBudget: Int,
                            offered: [ToolRegistration]) throws -> String? {
    let offeredLine = try offeredToolsLine(offered.map { try discoveryTool($0) })
    let catalog = try discoveryCatalog(tools: tools, extensions: extensions)
    let section = PiSwiftCodemodeDiscovery.codemodeSection(catalog, budget: Double(inlineBudget))
    let parts = [offeredLine, section].compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: "\n")
}

@available(*, deprecated, message: "Supply the callable tools offered to the model in offered.")
public func codemodeSection(tools: [ToolRegistration], extensions: [Extension], inlineBudget: Int) throws -> String? {
    try codemodeSection(tools: tools, extensions: extensions, inlineBudget: inlineBudget, offered: [])
}
