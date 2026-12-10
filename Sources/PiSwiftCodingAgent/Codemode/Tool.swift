import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodemodeDiscovery
import PiSwiftCodemodeRuntime

public let CODEMODE_TOOL_NAME = "codemode"
public let CODEMODE_STORE_ENTRY_TYPE = "codemode-store"
public let CODEMODE_LATE_CALL_ENTRY_TYPE = "codemode-late-call"

public struct CodemodeStoreEntryData: Sendable {
    public var set: [String: AnyCodable]
    public var delete: [String]

    public init(set: [String: AnyCodable], delete: [String]) {
        self.set = set
        self.delete = delete
    }
}

public struct CodemodeToolOptions: Sendable {
    public var models: Bool
    public var searchResultDetail: CodemodeSearchResultDetail
    /// Observe each discovery call, including calls with invalid arguments.
    public var recordDiscoveryCall: (@Sendable (String) -> Void)?
    public var omitInlineOutputSchemas: Bool
    public var inlineEnumValueLimit: Int?
    public var collisionPolicy: ToolNameCollisionPolicy
    public var defaultTimeoutMs: Int?
    public var maxTimeoutMs: Int?
    public var validationErrorPrefix: String?
    public var getDefaultTimeoutMs: (@Sendable () -> Int?)?
    public var getMaxTimeoutMs: (@Sendable () -> Int?)?
    public var getToolNamespace: (@Sendable (String) -> ToolNamespace?)?
    /// Tool rules shown by api(), describeTool(), searchTools(), and ALL_TOOLS.
    public var getToolGuidelines: (@Sendable () -> [String: [String]])?
    public var appendEntry: (@Sendable (String, CodemodeStoreEntryData) -> Void)?
    /// Persist a bounded call update that arrives after the script result.
    public var recordLateCall: (@Sendable (String, CodemodeNestedCall) -> Void)?
    /// How long an execution records calls from a JavaScriptCore thread that the host abandoned.
    public var lateCallWindow: Duration
    public var getMode: (@Sendable () -> CodemodeMode)?
    public var getInlineBudget: (@Sendable () -> Double?)?
    /// The active direct tools at the start of the last prompt. Nil means all active direct tools.
    public var getListedTools: (@Sendable () -> Set<String>?)?
    var getDiscoveryTools: (@Sendable () -> [ToolInfo])?
    /// A test can supply a model runtime without a full session.
    public var modelRuntime: (any CodemodeModelRuntime)?

    public init(models: Bool = false,
                getToolNamespace: (@Sendable (String) -> ToolNamespace?)? = nil,
                appendEntry: (@Sendable (String, CodemodeStoreEntryData) -> Void)? = nil,
                getMode: (@Sendable () -> CodemodeMode)? = nil,
                getInlineBudget: (@Sendable () -> Double?)? = nil,
                modelRuntime: (any CodemodeModelRuntime)? = nil,
                getToolGuidelines: (@Sendable () -> [String: [String]])? = nil,
                collisionPolicy: ToolNameCollisionPolicy = .overwrite,
                defaultTimeoutMs: Int? = nil,
                maxTimeoutMs: Int? = nil,
                validationErrorPrefix: String? = nil,
                getDefaultTimeoutMs: (@Sendable () -> Int?)? = nil,
                getMaxTimeoutMs: (@Sendable () -> Int?)? = nil,
                recordLateCall: (@Sendable (String, CodemodeNestedCall) -> Void)? = nil,
                omitInlineOutputSchemas: Bool = false,
                inlineEnumValueLimit: Int? = nil,
                lateCallWindow: Duration = .seconds(60),
                searchResultDetail: CodemodeSearchResultDetail = .full,
                recordDiscoveryCall: (@Sendable (String) -> Void)? = nil,
                getListedTools: (@Sendable () -> Set<String>?)? = nil) {
        self.models = models
        self.searchResultDetail = searchResultDetail
        self.recordDiscoveryCall = recordDiscoveryCall
        self.lateCallWindow = lateCallWindow
        self.omitInlineOutputSchemas = omitInlineOutputSchemas
        self.inlineEnumValueLimit = inlineEnumValueLimit.map { max(0, $0) }
        self.collisionPolicy = collisionPolicy
        self.defaultTimeoutMs = defaultTimeoutMs
        self.maxTimeoutMs = maxTimeoutMs
        self.validationErrorPrefix = validationErrorPrefix
        self.getDefaultTimeoutMs = getDefaultTimeoutMs
        self.getMaxTimeoutMs = getMaxTimeoutMs
        self.getToolNamespace = getToolNamespace
        self.getToolGuidelines = getToolGuidelines
        self.appendEntry = appendEntry
        self.recordLateCall = recordLateCall
        self.getMode = getMode
        self.getInlineBudget = getInlineBudget
        self.getListedTools = getListedTools
        self.modelRuntime = modelRuntime
    }
}

public func getCodemodeCallableTools(_ tools: [AgentTool]) -> [AgentTool] {
    tools.filter { $0.name != CODEMODE_TOOL_NAME }
}

public func isCodemodeTool(_ tool: ToolInfo) -> Bool {
    tool.name == CODEMODE_TOOL_NAME && tool.sourceInfo?.path == "builtin:codemode"
}

private func describeScripts(models: Bool) -> String {
    let modelsText = models ? "`models`: classifiers and image generation, described in the same file. " : ""
    return codemodeDescription + "\n" + modelsText + "When a script does not work as described: \(CODEMODE_DOCS_PATH)."
        + "\nScripts run in a JavaScriptCore sandbox without a per-script heap limit."
}

/// Capture the tools and namespaces that scripts can use at the start of this prompt.
func createCodemodeSection(_ tools: [ToolInfo], active: Set<String>, mode: CodemodeMode, budget: Double,
                           options: CodemodeToolOptions = .init()) -> String? {
    let hidden = Set(tools.lazy.filter {
        mode == .only && $0.exposure == .direct && active.contains($0.name)
    }.map(\.name))
    let listed = tools.filter { $0.exposure == .codemode || $0.exposure == .deferred || hidden.contains($0.name) }

    // JavaScript Map keeps the first position and the last record for each name.
    var namespaces: [DiscoveryNamespace] = []
    var positions: [Data: Int] = [:]
    for namespace in listed.compactMap(\.namespace) {
        let key = Data(namespace.name.utf8)
        if let position = positions[key] {
            namespaces[position] = codemodeDiscoveryNamespace(namespace)
        } else {
            positions[key] = namespaces.count
            namespaces.append(codemodeDiscoveryNamespace(namespace))
        }
    }
    let declarations = listed.filter { $0.exposure != .deferred }.map {
        codemodeDiscoveryTool($0, omitInlineOutputSchemas: options.omitInlineOutputSchemas,
                              inlineEnumValueLimit: options.inlineEnumValueLimit)
    }
    return codemodeSection(DiscoveryCatalog(tools: declarations, namespaces: namespaces),
                           budget: budget, inline: hidden)
}

public func prepareCodemodeLoadout(_ loadout: ToolLoadout,
                                   options: CodemodeToolOptions = .init()) -> ToolLoadoutChanges {
    let callable = Set(getCodemodeCallableTools(loadout.callable).map(\.name))
    let declared = loadout.declared.filter { callable.contains($0.name) }
    if options.getMode?() == .only {
        let listed = options.getListedTools?()
        let hidden = declared.filter { loadout.getExposure($0.name) == .direct && (listed?.contains($0.name) ?? true) }
        return ToolLoadoutChanges(hiddenDeclarations: hidden.map(\.name))
    }
    let metadata = Dictionary((options.getDiscoveryTools?() ?? []).map { ($0.name, $0) },
                              uniquingKeysWith: { first, _ in first })
    var descriptions: [String: String] = [:]
    for tool in declared {
        guard let schema = metadata[tool.name]?.discoveryOutputSchema?.value
            ?? tool.outputSchema.map({ DiscoverySchema(dictionary: $0).value }),
              let output = describeToolOutput(tool.name, schema: schema) else { continue }
        descriptions[tool.name] = PiSwiftCodemodeDiscovery.jsTrim(tool.description)
            + "\n\nCodemode: `tools.\(toCodemodeIdentifier(tool.name))(args)` resolves to \(output)."
    }
    return ToolLoadoutChanges(descriptions: descriptions)
}

// ECMAScript uses ASCII words and includes the byte order mark in whitespace.
private let scriptWord = "[A-Za-z0-9_]"
private let scriptSpace = #"[\t-\r\p{Zs}\u2028\u2029\uFEFF]*"#
private let scriptDot = scriptSpace + #"\."# + scriptSpace
private let discoveryPattern = try! NSRegularExpression(
    pattern: #"(?<!\#(scriptWord))(?:api\#(scriptSpace)\(|(?:searchTools|describeNamespace|describeTool|ALL_TOOLS)(?!\#(scriptWord)))"#)
private let chainPattern = try! NSRegularExpression(pattern: #"\#(scriptWord)+(?:\#(scriptDot)\#(scriptWord)+)*"#)
private let dotPattern = try! NSRegularExpression(pattern: scriptDot)

private func codemodeScriptReach(_ input: [String: AnyCodable]) -> ToolReach {
    guard let code = input["code"]?.value as? String else { return .words([]) }
    let range = NSRange(code.startIndex..., in: code)
    if discoveryPattern.firstMatch(in: code, range: range) != nil { return .all }
    let source = code as NSString
    let words = chainPattern.matches(in: code, range: range).map { match in
        let chain = source.substring(with: match.range)
        return dotPattern.stringByReplacingMatches(in: chain, range: NSRange(chain.startIndex..., in: chain),
                                                   withTemplate: "__")
    }
    return .words(words)
}

public func createCodemodeToolDefinition(options: CodemodeToolOptions = .init()) -> CustomTool {
    CustomTool(
        name: CODEMODE_TOOL_NAME,
        label: CODEMODE_TOOL_NAME,
        description: describeScripts(models: options.models),
        parameters: [
            "type": AnyCodable("object"),
            "properties": AnyCodable(["code": [
                "type": "string",
                "description": "Raw JavaScript source."
            ]]),
            "required": AnyCodable(["code"])
        ],
        execute: { toolCallId, params, onUpdate, context, signal in
            try await executeCodemode(toolCallId: toolCallId, params: params, signal: signal,
                                      onUpdate: onUpdate, context: context, options: options)
        },
        promptGuidelines: ["Use codemode to batch independent tool calls (Promise.allSettled), chain them, or filter large output, instead of many separate calls."],
        promptSnippet: "Run JavaScript that calls other tools",
        constrainedSampling: codemodeConstrainedSampling,
        exposure: .modelOnly,
        defaultActive: false,
        prepareLoadout: { loadout in prepareCodemodeLoadout(loadout, options: options) },
        reachesTools: { codemodeScriptReach($0) })
}

/// Create a standalone tool with the same script description as the registered tool.
/// Add the result of `codemodeSection(_:budget:inline:)` to the system prompt
/// to list the tools and namespaces that scripts can call.
///
/// - Parameter tools: Retained for source compatibility. Pass tool metadata to
///   `codemodeSection(_:budget:inline:)` to include it in the prompt.
public func createCodemodeTool(_ tools: [AgentTool] = [], options: CodemodeToolOptions = .init()) -> AgentTool {
    let definition = createCodemodeToolDefinition(options: options)
    return AgentTool(
        label: definition.label, name: definition.name,
        description: definition.description,
        parameters: definition.parameters ?? [:],
        execute: { id, params, signal, onUpdate in
            try await executeCodemode(toolCallId: id, params: params, signal: signal,
                                      onUpdate: onUpdate, context: nil, options: options)
        },
        constrainedSampling: definition.constrainedSampling,
        outputSchema: definition.outputSchema)
}
