import Foundation
import PiSwiftAI
import PiSwiftChord

/// A tool result can add tools, end the run, or hand off to another agent.
public struct ToolControl: Sendable, Equatable, Codable {
    /// Tool names to add to the conversation offer policy.
    public var addTools: [String]?
    /// Whether the tool requests the current run to end.
    public var terminate: Bool?
    /// Optional text passed to the next agent or conversation boundary.
    public var handoff: String?
    /// Selects tool additions, run termination, or handoff text.
    public init(addTools: [String]? = nil, terminate: Bool? = nil, handoff: String? = nil) {
        self.addTools = addTools; self.terminate = terminate; self.handoff = handoff
    }
}
/// A tool report with a severity, message, and optional stable code.
public struct ToolDiagnostic: Sendable, Equatable, Codable {
    /// The level assigned to a tool diagnostic.
    public enum Severity: String, Sendable, Codable {
        /// Reports information without an execution failure.
        case info
        /// Reports a condition that can require attention.
        case warn
        /// Reports a tool execution error.
        case error
    }
    /// The level assigned to this tool diagnostic.
    public var severity: Severity
    /// Text that describes the error, diagnostic, or model response.
    public var message: String
    /// An optional stable identifier for the diagnostic.
    public var code: String?
    /// Pairs a diagnostic level and message with an optional stable code.
    public init(severity: Severity, message: String, code: String? = nil) {
        self.severity = severity; self.message = message; self.code = code
    }
}
/// Tool content, details, diagnostics, usage, and optional run control.
public struct ToolExecutionResult: Sendable {
    /// The text or content blocks supplied by this result.
    public var output: [ContentBlock]? { didSet { outputIdentity = UUID() } }
    /// The tool value for programs. A declared schema validates this value.
    public var structuredOutput: JSONValue?
    /// Use output for execution results. Transcript messages still use content.
    @available(*, deprecated, renamed: "output")
    public var content: [ContentBlock]? {
        get { output }
        set { output = newValue }
    }
    internal var outputIdentity = UUID()
    /// Whether the tool content reports an execution failure.
    public var isError: Bool?
    /// Application-defined JSON details reported by a tool.
    public var details: JSONValue?
    /// The diagnostics reported by this tool call.
    public var diagnostics: [ToolDiagnostic]?
    /// The recorded model or tool token and cost totals.
    public var usage: Usage?
    /// Optional run control returned by the tool.
    public var control: ToolControl?
    /// Creates a tool result with optional content, details, diagnostics, usage, and control.
    public init(output: [ContentBlock]? = nil, structuredOutput: JSONValue? = nil, isError: Bool? = nil, details: JSONValue? = nil,
                diagnostics: [ToolDiagnostic]? = nil, usage: Usage? = nil, control: ToolControl? = nil) {
        self.output = output; self.structuredOutput = structuredOutput; self.isError = isError; self.details = details
        self.diagnostics = diagnostics; self.usage = usage; self.control = control
    }
    /// Creates a result with the former execution-output label.
    @available(*, deprecated, message: "Use init(output:) for tool execution results")
    public init(content: [ContentBlock]?, isError: Bool? = nil, details: JSONValue? = nil,
                diagnostics: [ToolDiagnostic]? = nil, usage: Usage? = nil, control: ToolControl? = nil) {
        self.init(output: content, isError: isError, details: details, diagnostics: diagnostics, usage: usage, control: control)
    }
}

/// Incremental tool output supplied as text or raw bytes.
public enum ToolOutputChunk: Sendable {
    /// Stores text output.
    case text(String)
    /// The byte limit removed output.
    case bytes(Data)
}

/// The retained text and whether output limits removed earlier content.
public struct RetainedToolOutput: Sendable, Equatable {
    /// The bounded text supplied to the model when a result omits output.
    public let text: String
    /// Whether output limits removed text.
    public let truncated: Bool
    /// Creates a retained output snapshot.
    public init(text: String, truncated: Bool) { self.text = text; self.truncated = truncated }
}

private struct MissingToolClock: Error, Sendable {}

/// Tool operations bound to a task invocation.
public struct ToolExecutionApi: Sendable {
    internal var nestedCalls: NestedToolCalls?
    internal var baseParks = ToolBaseParks()
    internal var cancelOnly = false
    internal var cancelToolName: String?
    internal var abandonCreatedTasks = false
    internal var pendingDetailsCount: @Sendable () -> Int = { 0 }
    /// The optional task runtime bound to this tool invocation.
    public var runtime: TaskRuntime?
    /// The ID of the task bound to this value or invocation.
    public var taskId: TaskID
    /// The conversation that owns or is addressed by this value.
    public var conversationId: ConversationID
    /// The model-supplied identifier of the tool call.
    public var callId: String
    /// Why this run started after a park. Nil on the first run and in cancel.
    public var wake: WakeReason?
    /// The last park's saved value. Nil if no value was saved.
    public var checkpoint: JSONValue?
    /// The installed extension and task definitions used by this harness.
    public var registry: RegistrySnapshot
    /// The agent configuration used for this conversation.
    public var agent: @Sendable (ChordContext) async throws -> Agent
    /// The model service used by this harness or task.
    public var models: any DurableModels {
        get { modelsProvider() }
        set { modelsProvider = { newValue } }
    }
    private var modelsProvider: @Sendable () -> any DurableModels
    /// Returns the Harness time in epoch milliseconds.
    public var now: @Sendable () throws -> Int64
    /// The optional execution environment for the conversation.
    public var env: (any ExecutionEnv)?
    /// Document snapshot services available to this hook or renderer.
    public var read: HarnessDocumentReader
    /// Publishes incremental output from this tool invocation.
    public var output: @Sendable (ToolOutputChunk, ShellOutputSkip?) throws -> Void
    /// Reads the bounded output buffer while this invocation is live.
    public var retainedOutput: @Sendable () throws -> RetainedToolOutput
    /// The requested output window passed to the environment.
    public var outputWindow: ShellOutputWindow?
    /// Publishes a tool diagnostic during execution.
    public var diagnostic: @Sendable (ToolDiagnostic) throws -> Void
    /// Application-defined JSON details reported by a tool.
    public var details: @Sendable (JSONValue, ChordContext) async throws -> Void
    /// A nil candidate reads; a supplied candidate installs only when no value exists.
    public var memo: @Sendable (String, JSONValue?, ChordContext) async throws -> JSONValue?
    /// Reads a committed signal key in this tool's task.
    public func readSignal<Value: Codable & Sendable>(
        _ token: SignalToken<Value>, key: String, context: ChordContext
    ) async throws -> SignalState<Value>? {
        let name = signalMemoName(token.name, key)
        let stored = try await memo(name, nil, context)
        return try PiSwiftDurable.readSignal(token, key: key, memos: stored.map { [name: $0] })
    }
    /// Binds tool services and publication callbacks to one task invocation.
    public init(taskId: TaskID, conversationId: ConversationID, callId: String, registry: RegistrySnapshot,
                models: @autoclosure @escaping @Sendable () -> any DurableModels, env: (any ExecutionEnv)? = nil, read: HarnessDocumentReader = .init(),
                outputWindow: ShellOutputWindow? = nil, runtime: TaskRuntime? = nil,
                wake: WakeReason? = nil, checkpoint: JSONValue? = nil,
                now: (@Sendable () throws -> Int64)? = nil,
                agent: @escaping @Sendable (ChordContext) async throws -> Agent,
                output: @escaping @Sendable (ToolOutputChunk, ShellOutputSkip?) throws -> Void = { _, _ in },
                retainedOutput: @escaping @Sendable () throws -> RetainedToolOutput = { .init(text: "", truncated: false) },
                diagnostic: @escaping @Sendable (ToolDiagnostic) throws -> Void = { _ in },
                details: @escaping @Sendable (JSONValue, ChordContext) async throws -> Void = { _, _ in },
                memo: @escaping @Sendable (String, JSONValue?, ChordContext) async throws -> JSONValue? = { _, _, _ in nil }) {
        self.runtime = runtime
        self.now = now ?? { guard let runtime else { throw MissingToolClock() }; return try runtime.now() }
        self.taskId = taskId; self.conversationId = conversationId; self.callId = callId; self.registry = registry
        self.wake = wake; self.checkpoint = checkpoint
        self.modelsProvider = models; self.env = env; self.read = read; self.outputWindow = outputWindow; self.agent = agent
        self.output = output; self.retainedOutput = retainedOutput; self.diagnostic = diagnostic; self.details = details; self.memo = memo
    }
    internal init(taskId: TaskID, conversationId: ConversationID, callId: String, registry: RegistrySnapshot,
                  models: @autoclosure @escaping @Sendable () -> any DurableModels, env: (any ExecutionEnv)? = nil, read: HarnessDocumentReader = .init(),
                  outputWindow: ShellOutputWindow? = nil, runtime: TaskRuntime,
                  lifetime: ToolInvocationLifetime,
                  wake: WakeReason? = nil, checkpoint: JSONValue? = nil,
                  now: (@Sendable () throws -> Int64)? = nil,
                  agent: @escaping @Sendable (ChordContext) async throws -> Agent,
                  output: @escaping @Sendable (ToolOutputChunk, ShellOutputSkip?) throws -> Void,
                  retainedOutput: @escaping @Sendable () throws -> RetainedToolOutput,
                  diagnostic: @escaping @Sendable (ToolDiagnostic) throws -> Void,
                  details: @escaping @Sendable (JSONValue, ChordContext) async throws -> Void,
                  memo: @escaping @Sendable (String, JSONValue?, ChordContext) async throws -> JSONValue?) {
        let check: @Sendable () throws -> Void = {
            try runtime.invocation.check()
        }
        self.init(taskId: taskId, conversationId: conversationId, callId: callId, registry: registry,
                  models: models(), env: env, read: toolBoundReader(read, check: check),
                  outputWindow: outputWindow, runtime: runtime, wake: wake, checkpoint: checkpoint,
                  now: { try check(); return try (now ?? { try runtime.now() })() },
                  agent: { context in try check(); return try await agent(context) },
                  output: { chunk, skipped in try lifetime.check(); try check(); try output(chunk, skipped) },
                  retainedOutput: { try lifetime.check(); try check(); return try retainedOutput() },
                  diagnostic: { value in try lifetime.check(); try check(); try diagnostic(value) },
                  details: { value, context in try lifetime.check(); try check(); try await details(value, context) },
                  memo: { name, candidate, context in try check(); return try await memo(name, candidate, context) })
    }

}

/// A caller that can execute an enabled tool.
public enum ToolCaller: String, Sendable, Equatable, Codable {
    /// A call from the model.
    case model
    /// A nested call from another tool.
    case tools
}

/// A tool declaration and execution callback with replay and output policies.
public struct ToolRegistration: Sendable {
    // Keep the dictionary before a legacy declaration edit. The ordered schema can
    // contain distinct property names that this dictionary represents as one key.
    private var parametersBeforeEdit: [String: AnyCodable]?

    /// The model-facing tool name, description, and argument schema.
    public var declaration: AITool {
        didSet {
            if parametersBeforeEdit == nil, declaration.parameters != oldValue.parameters {
                parametersBeforeEdit = oldValue.parameters
            }
            orderedDeclaration["name"] = .string(declaration.name)
            orderedDeclaration["description"] = .string(declaration.description)
        }
    }
    /// Full declaration with the original JSON member order, including nested schema objects.
    public var orderedDeclaration: JSONObject {
        didSet {
            if oldValue["parameters"] != orderedDeclaration["parameters"] { parametersBeforeEdit = nil }
        }
    }
    /// The code-mode namespace for this tool. Nil uses the extension's namespace.
    public var namespace: ToolNamespace?
    /// An optional override of the tool replay policy.
    public var replay: ToolReplay?
    /// Permitted callers. Nil permits both caller types; an empty list permits none.
    public var callers: [ToolCaller]?
    /// Whether the model must load this tool before it is offered by default.
    public var deferred: Bool?
    /// An optional per-tool execution policy.
    public var executionMode: ToolExecutionMode?
    /// An optional repair callback applied before tool argument validation.
    public var prepareArguments: (@Sendable (JSONValue) throws -> JSONValue)?
    /// Optional per-tool limits for retained output.
    public var outputLimits: OutputLimitOverrides?
    /// The schema for the separate program value. This schema is not sent to the model.
    public var structuredOutputSchema: JSONObject?
    /// Cleanup for external work left by a parked call. It cannot start children.
    public var cancel: (@Sendable (JSONValue, ToolExecutionApi, ChordContext) async throws -> Void)?
    internal var requiresBasePark = false
    /// The caller supplies repaired and validated arguments. defineTool also checks at the typed boundary.
    public var executeOutcome: @Sendable (JSONValue, ToolExecutionApi, ChordContext) async throws -> ToolExecutionOutcome
    /// Compatibility view for older result-only tools. A parked tool needs the Harness to resume it.
    @available(*, deprecated, message: "Use executeOutcome and handle ToolExecutionOutcome")
    public var execute: @Sendable (JSONValue, ToolExecutionApi, ChordContext) async throws -> ToolExecutionResult {
        get {
            let callback = executeOutcome
            let toolName = name
            return { args, api, context in
                switch try await callback(args, api, context) {
                case .result(let result): return result
                case .park: throw TaskDefinitionError("Tool \(toolName) parked outside the Harness")
                }
            }
        }
        set {
            executeOutcome = { args, api, context in .result(try await newValue(args, api, context)) }
        }
    }
    /// The stable name used to resolve this definition in the registry.
    public var name: String { get { declaration.name } set { declaration.name = newValue; orderedDeclaration["name"] = .string(newValue) } }
    /// Text that describes this value or error to the caller.
    public var description: String { get { declaration.description } set { declaration.description = newValue; orderedDeclaration["description"] = .string(newValue) } }
    /// Updates the schema without losing its JSON member order.
    public mutating func setParameters(_ parameters: JSONObject) throws {
        let dictionary = try foundationJSON(from: .object(parameters)) as! [String: Any]
        declaration.parameters = dictionary.mapValues(AnyCodable.init)
        orderedDeclaration["parameters"] = .object(parameters)
        parametersBeforeEdit = nil
    }

    /// Preserve the registered schema. Apply only the fields changed through the dictionary interface.
    func discoveryInputSchema() throws -> OrderedJSON {
        guard let registered = orderedDeclaration["parameters"] else {
            return try orderedJSON(from: durableJSON(fromFoundation: declaration.parameters.mapValues(\.value)))
        }
        guard let parametersBeforeEdit else { return try orderedJSON(from: registered) }
        let previous = try durableJSON(fromFoundation: parametersBeforeEdit.mapValues(\.value))
        let current = try durableJSON(fromFoundation: declaration.parameters.mapValues(\.value))
        return try orderedJSON(from: applyingParameterChanges(from: previous, to: current, registered: registered))
    }
    /// Reflects direct AITool edits. Retained schema members keep their prior order.
    /// New members of a dictionary-only edit use the deterministic bridge order.
    public func currentOrderedDeclaration() throws -> JSONObject {
        let encoded = try DurableToolDeclaration(declaration).json
        guard case .object(let object) = mergeDeclarationOrder(old: .object(orderedDeclaration), new: .object(encoded)) else {
            preconditionFailure("The tool declaration is an object")
        }
        return object
    }
    /// Creates a tool declaration and its execution callback, preserving schema member order.
    public init(declaration: AITool, orderedDeclaration: JSONObject? = nil, namespace: ToolNamespace? = nil,
                replay: ToolReplay? = nil, callers: [ToolCaller]? = nil, deferred: Bool? = nil, executionMode: ToolExecutionMode? = nil,
                prepareArguments: (@Sendable (JSONValue) throws -> JSONValue)? = nil,
                outputLimits: OutputLimitOverrides? = nil, structuredOutputSchema: JSONObject? = nil,
                cancel: (@Sendable (JSONValue, ToolExecutionApi, ChordContext) async throws -> Void)? = nil,
                execute: @escaping @Sendable (JSONValue, ToolExecutionApi, ChordContext) async throws -> ToolExecutionOutcome) throws {
        self.declaration = declaration
        self.orderedDeclaration = try orderedDeclaration ?? JSONObject([
            ("name", .string(declaration.name)), ("description", .string(declaration.description)),
            ("parameters", durableJSON(fromFoundation: declaration.parameters.mapValues(\.value)))])
        self.namespace = namespace
        self.replay = replay; self.callers = callers; self.deferred = deferred
        self.executionMode = executionMode; self.prepareArguments = prepareArguments
        self.outputLimits = outputLimits; self.structuredOutputSchema = structuredOutputSchema
        self.cancel = cancel; self.executeOutcome = execute
    }
    /// Creates a tool declaration and its execution callback, preserving schema member order.
    public init(name: String, description: String, parameters: JSONObject, namespace: ToolNamespace? = nil,
                replay: ToolReplay? = nil, callers: [ToolCaller]? = nil, deferred: Bool? = nil, executionMode: ToolExecutionMode? = nil,
                prepareArguments: (@Sendable (JSONValue) throws -> JSONValue)? = nil,
                outputLimits: OutputLimitOverrides? = nil, structuredOutputSchema: JSONObject? = nil,
                cancel: (@Sendable (JSONValue, ToolExecutionApi, ChordContext) async throws -> Void)? = nil,
                execute: @escaping @Sendable (JSONValue, ToolExecutionApi, ChordContext) async throws -> ToolExecutionOutcome) throws {
        let dictionary = try foundationJSON(from: .object(parameters)) as! [String: Any]
        try self.init(declaration: AITool(name: name, description: description, parameters: dictionary.mapValues(AnyCodable.init)),
            orderedDeclaration: ["name": .string(name), "description": .string(description), "parameters": .object(parameters)],
            namespace: namespace, replay: replay, callers: callers, deferred: deferred, executionMode: executionMode, prepareArguments: prepareArguments,
            outputLimits: outputLimits, structuredOutputSchema: structuredOutputSchema, cancel: cancel, execute: execute)
    }
    /// Wraps an older result-only callback in a final outcome.
    @available(*, deprecated, message: "Return ToolExecutionOutcome from execute")
    public init(declaration: AITool, orderedDeclaration: JSONObject? = nil, namespace: ToolNamespace? = nil,
                replay: ToolReplay? = nil, callers: [ToolCaller]? = nil, deferred: Bool? = nil, executionMode: ToolExecutionMode? = nil,
                prepareArguments: (@Sendable (JSONValue) throws -> JSONValue)? = nil,
                outputLimits: OutputLimitOverrides? = nil, structuredOutputSchema: JSONObject? = nil,
                execute: @escaping @Sendable (JSONValue, ToolExecutionApi, ChordContext) async throws -> ToolExecutionResult) throws {
        try self.init(declaration: declaration, orderedDeclaration: orderedDeclaration, namespace: namespace, replay: replay, callers: callers,
                      deferred: deferred, executionMode: executionMode, prepareArguments: prepareArguments,
                      outputLimits: outputLimits, structuredOutputSchema: structuredOutputSchema,
                      execute: { args, api, context -> ToolExecutionOutcome in .result(try await execute(args, api, context)) })
    }
    /// Wraps an older result-only callback in a final outcome.
    @available(*, deprecated, message: "Return ToolExecutionOutcome from execute")
    public init(name: String, description: String, parameters: JSONObject, namespace: ToolNamespace? = nil,
                replay: ToolReplay? = nil, callers: [ToolCaller]? = nil, deferred: Bool? = nil, executionMode: ToolExecutionMode? = nil,
                prepareArguments: (@Sendable (JSONValue) throws -> JSONValue)? = nil,
                outputLimits: OutputLimitOverrides? = nil, structuredOutputSchema: JSONObject? = nil,
                execute: @escaping @Sendable (JSONValue, ToolExecutionApi, ChordContext) async throws -> ToolExecutionResult) throws {
        try self.init(name: name, description: description, parameters: parameters, namespace: namespace, replay: replay, callers: callers,
                      deferred: deferred, executionMode: executionMode, prepareArguments: prepareArguments,
                      outputLimits: outputLimits, structuredOutputSchema: structuredOutputSchema,
                      execute: { args, api, context -> ToolExecutionOutcome in .result(try await execute(args, api, context)) })
    }
}

private func applyingParameterChanges(from previous: JSONValue?, to current: JSONValue,
                                     registered: JSONValue) -> JSONValue {
    if previous == current { return registered }
    switch (previous, current, registered) {
    case let (.object(before), .object(after), .object(original)):
        var result = original
        for key in before.keys where after[key] == nil { result[key] = nil }
        for (key, value) in after where before[key] != value {
            result[key] = original[key].map { applyingParameterChanges(from: before[key], to: value, registered: $0) } ?? value
        }
        return .object(result)
    case let (.array(before), .array(after), .array(original)):
        return .array(after.enumerated().map { index, value in
            guard before.indices.contains(index), original.indices.contains(index) else { return value }
            return applyingParameterChanges(from: before[index], to: value, registered: original[index])
        })
    default:
        return current
    }
}

private func mergeDeclarationOrder(old: JSONValue, new: JSONValue) -> JSONValue {
    switch (old, new) {
    case let (.object(previous), .object(current)):
        var result = JSONObject()
        for (key, value) in previous {
            if let replacement = current[key] { result[key] = mergeDeclarationOrder(old: value, new: replacement) }
        }
        for (key, value) in current where previous[key] == nil { result[key] = value }
        return .object(result)
    case let (.array(previous), .array(current)):
        return .array(current.enumerated().map { index, value in
            index < previous.count ? mergeDeclarationOrder(old: previous[index], new: value) : value
        })
    default: return new
    }
}

/// Per-tool overrides merge with the harness output limits.
public struct OutputLimitOverrides: Sendable, Equatable {
    /// The maximum UTF-8 byte count to retain.
    public var maxBytes: Int?
    /// The maximum number of lines to retain.
    public var maxLines: Int?
    /// Which end of output remains when limits remove content.
    public var retain: OutputRetention?
    /// Selects per-tool byte, line, and retention overrides.
    public init(maxBytes: Int? = nil, maxLines: Int? = nil, retain: OutputRetention? = nil) {
        self.maxBytes = maxBytes; self.maxLines = maxLines; self.retain = retain
    }
}

/// Creates a tool that validates its schema arguments before decoding them for execution.
public func defineTool<Args: Decodable & Sendable>(
    name: String, description: String, parameters: JSONObject, args: Args.Type = Args.self,
    namespace: ToolNamespace? = nil,
    replay: ToolReplay? = nil, callers: [ToolCaller]? = nil, deferred: Bool? = nil, executionMode: ToolExecutionMode? = nil,
    prepareArguments: (@Sendable (JSONValue) throws -> JSONValue)? = nil,
    outputLimits: OutputLimitOverrides? = nil, structuredOutputSchema: JSONObject? = nil,
    cancel: (@Sendable (Args, ToolExecutionApi, ChordContext) async throws -> Void)? = nil,
    execute: @escaping @Sendable (Args, ToolExecutionApi, ChordContext) async throws -> ToolExecutionOutcome
) throws -> ToolRegistration {
    let schema = try foundationJSON(from: .object(parameters)) as! [String: Any]
    let declaration = AITool(name: name, description: description, parameters: schema.mapValues(AnyCodable.init))
    let cancelCallback: (@Sendable (JSONValue, ToolExecutionApi, ChordContext) async throws -> Void)?
    if let cancel {
        cancelCallback = { value, api, context in
            let decoded = try JSONDecoder().decode(Args.self, from: JSONEncoder().encode(value))
            try await cancel(decoded, api, context)
        }
    } else { cancelCallback = nil }
    let executeCallback: @Sendable (JSONValue, ToolExecutionApi, ChordContext) async throws -> ToolExecutionOutcome = { value, api, context in
        guard let object = try foundationJSON(from: value) as? [String: Any] else {
            throw HarnessDefinitionError.argumentsMustBeObject(name)
        }
        let call = ToolCall(id: api.callId, name: name, arguments: object.mapValues(AnyCodable.init))
        let checked = try PiSwiftAI.validateToolArguments(tool: declaration, toolCall: call,
            orderedParameters: OrderedJSON.parse(parameters.jsonText()))
        let decoded = try JSONDecoder().decode(Args.self, from: JSONEncoder().encode(checked))
        return try await execute(decoded, api, context)
    }
    return try ToolRegistration(name: name, description: description, parameters: parameters, namespace: namespace,
        replay: replay, callers: callers, deferred: deferred, executionMode: executionMode, prepareArguments: prepareArguments,
        outputLimits: outputLimits, structuredOutputSchema: structuredOutputSchema,
        cancel: cancelCallback, execute: executeCallback)
}

/// Creates a typed tool from a result-only callback.
@available(*, deprecated, message: "Return ToolExecutionOutcome from execute")
public func defineTool<Args: Decodable & Sendable>(
    name: String, description: String, parameters: JSONObject, args: Args.Type = Args.self,
    namespace: ToolNamespace? = nil,
    replay: ToolReplay? = nil, callers: [ToolCaller]? = nil, deferred: Bool? = nil, executionMode: ToolExecutionMode? = nil,
    prepareArguments: (@Sendable (JSONValue) throws -> JSONValue)? = nil,
    outputLimits: OutputLimitOverrides? = nil, structuredOutputSchema: JSONObject? = nil,
    execute: @escaping @Sendable (Args, ToolExecutionApi, ChordContext) async throws -> ToolExecutionResult
) throws -> ToolRegistration {
    try defineTool(name: name, description: description, parameters: parameters, args: args, namespace: namespace, replay: replay,
                   callers: callers, deferred: deferred, executionMode: executionMode,
                   prepareArguments: prepareArguments, outputLimits: outputLimits, structuredOutputSchema: structuredOutputSchema,
                   execute: { args, api, context -> ToolExecutionOutcome in .result(try await execute(args, api, context)) })
}
