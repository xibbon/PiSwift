import PiSwiftAI
import PiSwiftChord

/// Ordered tool declaration. AITool alone cannot retain JSON Schema member order.
public struct DurableToolDeclaration: Sendable {
    /// The model-facing tool declaration decoded from the ordered JSON.
    public let declaration: AITool
    /// The JSON tool declaration with retained member order.
    public let json: JSONObject

    /// Select the model fields in wire order. Keep the order inside each field.
    fileprivate var modelJSON: JSONObject {
        var result = JSONObject()
        for key in ["name", "description", "parameters", "constrainedSampling"] {
            result[key] = json[key]
        }
        return result
    }
    /// Pairs a model tool with its ordered JSON declaration.
    public init(declaration: AITool, json: JSONObject) { self.declaration = declaration; self.json = json }
    /// Pairs a model tool with its ordered JSON declaration.
    public init(name: String, description: String, parameters: JSONObject) throws {
        let fields: JSONObject = ["name": .string(name), "description": .string(description), "parameters": .object(parameters)]
        self = try Self(json: fields)
    }
    /// Pairs a model tool with its ordered JSON declaration.
    public init(json: JSONObject) throws {
        let wrapper = SystemMessage(content: .text(""), timestamp: 0)
        var message = try durableJSON(fromOrdered: systemMessageToOrderedJSON(wrapper)).objectValue!
        message["toolsAdded"] = .array([.object(json)])
        guard let decoded = messageFromJSONObject(try foundationJSON(from: .object(message)) as! [String: Any], ordered: try orderedJSON(from: .object(message))),
              case .system(let system) = decoded, let tool = system.toolsAdded?.first else {
            throw DurableJSONBridgeError.invalidMessage(index: 0)
        }
        declaration = tool; self.json = json
    }
    /// This adapter uses the deterministic order supplied by PiSwiftAI's encoder.
    /// Pairs a model tool with its ordered JSON declaration.
    public init(_ declaration: AITool) throws {
        let message = SystemMessage(content: .text(""), toolsAdded: [declaration], timestamp: 0)
        let raw = try durableJSON(fromOrdered: systemMessageToOrderedJSON(message))
        self.init(declaration: declaration, json: raw["toolsAdded"]![0]!.objectValue!)
    }
}

/// Compares the model fields, including the member order in the parameter schema.
public func durableDeclarationsEqual(_ left: DurableToolDeclaration, _ right: DurableToolDeclaration) throws -> Bool {
    try left.modelJSON.jsonText().utf16.elementsEqual(right.modelJSON.jsonText().utf16)
}

/// Replays section updates in place. Null removes a key; re-addition appends it.
public func replaySections(_ messages: [Message]) -> JSONObject {
    var shown = JSONObject()
    for message in messages {
        guard case .system(let system) = message else { continue }
        for entry in system.sections?.entries ?? [] {
            if let value = entry.value { shown[entry.name] = .string(value) }
            else { shown.removeValue(forKey: entry.name) }
        }
    }
    return shown
}

/// Renders sections in order. A failure keeps the shown value and is reported.
/// A render failure after context cancellation is thrown to the caller.
public func renderSections(
    _ sections: [PromptSection], input: PromptInput, shown: JSONObject,
    report: @Sendable (any Error, PromptSection) -> Void = { _, _ in }, context: ChordContext
) async throws -> JSONObject {
    var desired = JSONObject()
    for section in sections {
        let text: String?
        do { text = try await section.render(input, context) }
        catch {
            if context.abortSignal?.aborted == true { throw error }
            report(error, section)
            if let kept = shown[section.key] { desired[section.key] = kept }
            continue
        }
        guard let text else { continue }
        desired[section.key] = .string(section.tag == false ? text : "<\(section.key)>\n\(text)\n</\(section.key)>")
    }
    return desired
}

/// Adapts a section report callback that receives only the error.
public func renderSections(
    _ sections: [PromptSection], input: PromptInput, shown: JSONObject,
    report: @Sendable (any Error) -> Void, context: ChordContext
) async throws -> JSONObject {
    try await renderSections(sections, input: input, shown: shown, report: { error, _ in report(error) }, context: context)
}

/// After a head cut, plans a full baseline in agent order.
/// Otherwise, plans one entry with the changed sections and tools, or returns nil when they match.
public func planSystemEntry(view: ContextView, desired: JSONObject, tools: [DurableToolDeclaration], timestamp: Int64) throws -> EntryDraft? {
    for (_, value) in desired { guard case .string = value else { throw PromptPlanError.nonStringSection } }
    if let head = view.head, !view.entries.contains(where: { systemEntry.matches($0) && $0.id > head.id }) {
        let edits = view.entries.filter { systemEntry.matches($0) }.map { ContextEdit.omit(target: $0.id) }
        return plannedSystem(sections: desired, added: tools, removed: [], timestamp: timestamp, edits: edits.isEmpty ? nil : edits)
    }
    let patch = planSectionPatch(shown: replaySections(view.messages), desired: desired)
    let offered = try currentDeclarations(view)
    let added = try changedDeclarations(tools, comparedWith: offered)
    let removed = try changedDeclarations(offered, comparedWith: tools).map { ToolReference(name: $0.declaration.name) }
    guard patch != nil || !added.isEmpty || !removed.isEmpty else { return nil }
    return plannedSystem(sections: patch, added: added, removed: removed, timestamp: timestamp)
}

/// Plans one entry with model declarations in the AI encoder's schema member order.
public func planSystemEntry(view: ContextView, desired: JSONObject, tools: [AITool], timestamp: Int64) throws -> EntryDraft? {
    try planSystemEntry(view: view, desired: desired, tools: tools.map(DurableToolDeclaration.init), timestamp: timestamp)
}

/// Returns the planned system entry in an array, or an empty array when the state matches.
@available(*, deprecated, message: "Use planSystemEntry(view:desired:tools:timestamp:) and append its result if present")
public func planSystemEntries(view: ContextView, desired: JSONObject, tools: [DurableToolDeclaration], timestamp: Int64) throws -> [EntryDraft] {
    try planSystemEntry(view: view, desired: desired, tools: tools, timestamp: timestamp).map { [$0] } ?? []
}

/// Returns the planned system entry in an array, or an empty array when the state matches.
@available(*, deprecated, message: "Use planSystemEntry(view:desired:tools:timestamp:) and append its result if present")
public func planSystemEntries(view: ContextView, desired: JSONObject, tools: [AITool], timestamp: Int64) throws -> [EntryDraft] {
    try planSystemEntry(view: view, desired: desired, tools: tools, timestamp: timestamp).map { [$0] } ?? []
}

/// The requested prompt contains a section value that is not text.
public enum PromptPlanError: Error, Sendable {
    /// A desired prompt section value is not a JSON string.
    case nonStringSection
}

private func planSectionPatch(shown: JSONObject, desired: JSONObject) -> JSONObject? {
    var patch = JSONObject()
    for (key, value) in shown where desired[key] != value { patch[key] = desired[key] ?? .null }
    for (key, value) in desired where shown[key] == nil { patch[key] = value }
    return patch.isEmpty ? nil : patch
}

private func changedDeclarations(_ tools: [DurableToolDeclaration], comparedWith otherTools: [DurableToolDeclaration]) throws -> [DurableToolDeclaration] {
    let byName = Dictionary(otherTools.map { (Array($0.declaration.name.utf16), $0) }, uniquingKeysWith: { _, last in last })
    return try tools.filter { tool in
        guard let other = byName[Array(tool.declaration.name.utf16)] else { return true }
        return try !durableDeclarationsEqual(tool, other)
    }
}

private func currentDeclarations(_ view: ContextView) throws -> [DurableToolDeclaration] {
    let raws = try view.rawContributions ?? EntryRecord.encodeMessages(view.messages)
    var tools: [DurableToolDeclaration] = []
    for raw in raws where raw["role"] == .string("system") {
        for removed in raw["toolsRemoved"]?.arrayValue ?? [] {
            guard let name = removed["name"]?.stringValue else { continue }
            tools.removeAll { harnessNamesEqual($0.declaration.name, name) }
        }
        for added in raw["toolsAdded"]?.arrayValue ?? [] {
            guard let json = added.objectValue else { continue }
            let tool = try DurableToolDeclaration(json: json)
            if let at = tools.firstIndex(where: { harnessNamesEqual($0.declaration.name, tool.declaration.name) }) { tools[at] = tool }
            else { tools.append(tool) }
        }
    }
    return tools
}

private func plannedSystem(sections: JSONObject?, added: [DurableToolDeclaration], removed: [ToolReference], timestamp: Int64, edits: [ContextEdit]? = nil) -> EntryDraft {
    var raw: JSONObject = ["role": .string("system"), "content": .string("")]
    if let sections { raw["sections"] = .object(sections) }
    if !removed.isEmpty { raw["toolsRemoved"] = .array(removed.map { .object(["name": .string($0.name)]) }) }
    if !added.isEmpty { raw["toolsAdded"] = .array(added.map { .object($0.modelJSON) }) }
    raw["timestamp"] = .number(Double(timestamp))
    return EntryDraft(kind: systemEntry.kind, model: [.object(raw)], edits: edits)
}

extension DurableToolDeclaration {
    /// Pairs a model tool with its ordered JSON declaration.
    public init(_ registration: ToolRegistration) throws {
        self.init(declaration: registration.declaration, json: try registration.currentOrderedDeclaration())
    }
}

/// Plans one entry with the ordered declarations of the resolved tools.
public func planSystemEntry(view: ContextView, desired: JSONObject, registrations: [ToolRegistration], timestamp: Int64) throws -> EntryDraft? {
    try planSystemEntry(view: view, desired: desired, tools: registrations.map(DurableToolDeclaration.init), timestamp: timestamp)
}

/// Returns the planned system entry in an array, or an empty array when the state matches.
@available(*, deprecated, message: "Use planSystemEntry(view:desired:registrations:timestamp:) and append its result if present")
public func planSystemEntries(view: ContextView, desired: JSONObject, registrations: [ToolRegistration], timestamp: Int64) throws -> [EntryDraft] {
    try planSystemEntry(view: view, desired: desired, registrations: registrations, timestamp: timestamp).map { [$0] } ?? []
}
