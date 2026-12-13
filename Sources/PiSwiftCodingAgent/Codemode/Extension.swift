import Foundation
import PiSwiftAI

/// The information returned by the code mode `searchTools` helper.
public enum CodemodeSearchResultDetail: String, Sendable {
    case full
    case summary
}

public struct CodemodeExtensionOptions: Sendable {
    var pendingWait: Duration?
    public var mode: CodemodeMode?
    public var inlineBudget: Double?
    public var searchResultDetail: CodemodeSearchResultDetail
    /// Observe each discovery helper call without changes to its results.
    public var recordDiscoveryCall: (@Sendable (String) -> Void)?
    public var models: Bool
    /// Keep full return schemas in discovery but omit them from the inline catalog.
    public var omitInlineOutputSchemas: Bool
    public var inlineEnumValueLimit: Int?
    public var collisionPolicy: ToolNameCollisionPolicy?
    public var defaultTimeoutMs: Int?
    public var maxTimeoutMs: Int?
    public var validationErrorPrefix: String?

    public init(mode: CodemodeMode? = nil, inlineBudget: Double? = nil, models: Bool = true,
                collisionPolicy: ToolNameCollisionPolicy? = nil,
                defaultTimeoutMs: Int? = nil, maxTimeoutMs: Int? = nil,
                validationErrorPrefix: String? = nil, omitInlineOutputSchemas: Bool = false,
                inlineEnumValueLimit: Int? = nil, searchResultDetail: CodemodeSearchResultDetail = .full,
                recordDiscoveryCall: (@Sendable (String) -> Void)? = nil) {
        self.mode = mode
        self.inlineBudget = inlineBudget
        self.searchResultDetail = searchResultDetail
        self.recordDiscoveryCall = recordDiscoveryCall
        self.models = models
        self.omitInlineOutputSchemas = omitInlineOutputSchemas
        self.inlineEnumValueLimit = inlineEnumValueLimit.map { max(0, $0) }
        self.collisionPolicy = collisionPolicy
        self.defaultTimeoutMs = defaultTimeoutMs
        self.maxTimeoutMs = maxTimeoutMs
        self.validationErrorPrefix = validationErrorPrefix
    }
}

/// The built-in registers codemode inactive. A host can activate it with +codemode or --tools.
public func createCodemodeExtension(options: CodemodeExtensionOptions = .init()) -> InlineExtension {
    InlineExtension(name: "codemode", builtin: true, replaceable: true) { api in
        let listed = LockedState<Set<String>?>(nil)
        var toolOptions = CodemodeToolOptions(
            models: options.models,
            appendEntry: { type, data in
                api.appendEntry(type, ["set": data.set.mapValues(\.value), "delete": data.delete])
            },
            getMode: { options.mode ?? api.getSettings().codemode?.mode ?? .on },
            getInlineBudget: {
                if let budget = options.inlineBudget { return budget }
                guard let budget = api.getSettings().codemode?.inlineBudget, budget.isFinite, budget >= 0 else {
                    return defaultCodemodeInlineBudget
                }
                return budget
            },
            collisionPolicy: options.collisionPolicy ?? api.toolNameCollisionPolicy,
            defaultTimeoutMs: options.defaultTimeoutMs,
            maxTimeoutMs: options.maxTimeoutMs,
            validationErrorPrefix: options.validationErrorPrefix,
            getDefaultTimeoutMs: { api.getSettings().codemode?.defaultTimeoutMs },
            getMaxTimeoutMs: { api.getSettings().codemode?.maxTimeoutMs },
            recordLateCall: { parentId, call in
                var row: [String: Any] = ["id": call.id, "name": call.name,
                                          "args": call.args, "status": call.status.rawValue]
                if let error = call.error {
                    row["error"] = error
                }
                if let duration = call.durationMs {
                    row["durationMs"] = duration
                }
                api.appendEntry(CODEMODE_LATE_CALL_ENTRY_TYPE,
                                ["parentToolCallId": parentId, "call": row])
            },
            omitInlineOutputSchemas: options.omitInlineOutputSchemas,
            inlineEnumValueLimit: options.inlineEnumValueLimit,
            searchResultDetail: options.searchResultDetail,
            recordDiscoveryCall: options.recordDiscoveryCall,
            getListedTools: { listed.withLock { $0 } },
            getPendingNamespaces: { api.getPendingNamespaces() })
        if let wait = options.pendingWait { toolOptions.pendingWait = wait }
        toolOptions.getDiscoveryTools = { api.getAllTools() }
        _ = api.registerTool(createCodemodeToolDefinition(options: toolOptions))
        api.on("before_agent_start") { [toolOptions] (_: BeforeAgentStartEvent, _) in
            let active = Set(api.getActiveTools())
            let pending = active.contains(CODEMODE_TOOL_NAME) ? api.getPendingNamespaces() : []
            let tools = api.getAllTools()
            let direct = tools.filter { $0.exposure == .direct && active.contains($0.name) }
            listed.withLock { $0 = Set(direct.map(\.name)) }
            let section = active.contains(CODEMODE_TOOL_NAME)
                ? createCodemodeSection(tools, pending: pending, active: active,
                                        mode: toolOptions.getMode?() ?? .on,
                                        budget: toolOptions.getInlineBudget?() ?? defaultCodemodeInlineBudget,
                                        options: toolOptions)
                : nil
            return BeforeAgentStartEventResult(sections: [CODEMODE_TOOL_NAME: section])
        }
    }
}
