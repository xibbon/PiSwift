import Foundation
import PiSwiftAI

/// Usage that an extension charges to a session outside its conversation messages.
public struct UsageRecord: Sendable {
    public var kind: String
    public var provider: String
    public var model: String
    public var usage: Usage
    public var note: String?

    public init(kind: String, provider: String, model: String, usage: Usage, note: String? = nil) {
        self.kind = kind
        self.provider = provider
        self.model = model
        self.usage = usage
        self.note = note
    }
}

/// Options for a dialog shown by an extension.
public struct ExtensionUIDialogOptions: Sendable {
    public var signal: CancellationToken?
    public var timeout: Int?
    /// The status kind reported while the dialog waits for input.
    /// The host defaults to permission for confirm and question for select and input.
    public var blockedKind: HookBlockedStatus.Kind?

    public init(signal: CancellationToken? = nil, timeout: Int? = nil,
                blockedKind: HookBlockedStatus.Kind? = nil) {
        self.signal = signal
        self.timeout = timeout
        self.blockedKind = blockedKind
    }
}

private final class ExtensionDialogCompletion<Value: Sendable>: Sendable {
    private struct State: Sendable {
        var completed = false
        var request: Task<Void, Never>?
        var timer: Task<Void, Never>?
        var removeSignal: (@Sendable () -> Void)?
    }

    private let state = LockedState(State())
    private let continuation: CheckedContinuation<Value, Never>

    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }

    var isCompleted: Bool { state.withLock { $0.completed } }

    func finish(_ value: Value) {
        let cleanup = state.withLock { state -> (Task<Void, Never>?, Task<Void, Never>?, (@Sendable () -> Void)?)? in
            guard !state.completed else { return nil }
            state.completed = true
            return (state.request, state.timer, state.removeSignal)
        }
        guard let cleanup else { return }
        cleanup.0?.cancel()
        cleanup.1?.cancel()
        cleanup.2?()
        continuation.resume(returning: value)
    }

    func setRequest(_ task: Task<Void, Never>) {
        if state.withLock({ state -> Bool in
            if state.completed { return false }
            state.request = task
            return true
        }) == false { task.cancel() }
    }

    func setTimer(_ task: Task<Void, Never>) {
        if state.withLock({ state -> Bool in
            if state.completed { return false }
            state.timer = task
            return true
        }) == false { task.cancel() }
    }

    func setSignalRemoval(_ remove: @escaping @Sendable () -> Void) {
        if state.withLock({ state -> Bool in
            if state.completed { return false }
            state.removeSignal = remove
            return true
        }) == false { remove() }
    }
}

/// Run an extension dialog with the RPC default-on-cancel and default-on-timeout behavior.
/// The timeout is in milliseconds. Hosts can use this around their own dialog operation.
@MainActor
public func runExtensionDialog<Value: Sendable>(
    options: ExtensionUIDialogOptions?, defaultValue: Value,
    operation: @escaping @MainActor @Sendable () async -> Value
) async -> Value {
    if options?.signal?.isCancelled == true { return defaultValue }
    return await withCheckedContinuation { continuation in
        let completion = ExtensionDialogCompletion(continuation)
        if let signal = options?.signal {
            let remove = signal.onCancel { completion.finish(defaultValue) }
            completion.setSignalRemoval(remove)
        }
        if let timeout = options?.timeout, timeout > 0 {
            let timer = Task {
                try? await Task.sleep(for: .milliseconds(timeout))
                if !Task.isCancelled { completion.finish(defaultValue) }
            }
            completion.setTimer(timer)
        }
        if completion.isCompleted { return }
        let request = Task {
            guard !Task.isCancelled else { return }
            completion.finish(await operation())
        }
        completion.setRequest(request)
    }
}

// MARK: - Extension Formats

/// How the extension was loaded
public enum ExtensionFormat: Sendable {
    case singleFile(url: URL)
    case packageDirectory(url: URL)
    case inline(name: String)
}

/// A named, in-process extension factory. Inline extensions avoid dylib compilation
/// while retaining the same registration surface as file-based extensions.
public struct InlineExtension: Sendable {
    public let name: String
    public let builtin: Bool
    public let replaceable: Bool
    public let factory: @Sendable (HookAPI) throws -> Void

    public init(name: String, builtin: Bool = false, replaceable: Bool = false,
                factory: @escaping @Sendable (HookAPI) throws -> Void) {
        self.name = name
        self.builtin = builtin
        self.replaceable = replaceable
        self.factory = factory
    }
}

// MARK: - Extension Errors

/// Error types for extension loading and execution
public enum ExtensionLoadError: Sendable, LocalizedError {
    /// Extension file not found at path
    case fileNotFound(path: String)

    /// Invalid extension format or missing entry point
    case invalidExtension(path: String, reason: String)

    /// Compilation error when loading extension
    case compilationError(path: String, error: String)

    /// Error loading package dependencies
    case packageLoadError(path: String, error: String)

    /// Runtime loading error (dlopen/dlsym)
    case loadError(path: String, error: String)

    /// IO error reading extension
    case ioError(path: String, error: Error)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "Extension not found: \(path)"
        case .invalidExtension(let path, let reason):
            return "Invalid extension '\(path)': \(reason)"
        case .compilationError(let path, let error):
            return "Compilation error in '\(path)': \(error)"
        case .packageLoadError(let path, let error):
            return "Package load error in '\(path)': \(error)"
        case .loadError(let path, let error):
            return "Load error in '\(path)': \(error)"
        case .ioError(let path, let error):
            return "IO error loading '\(path)': \(error)"
        }
    }
}

// MARK: - Tool Types

/// Definition of a custom tool that can be registered by extensions
public struct ToolDefinition: Sendable, Decodable {
    /// Tool name (used in LLM tool calls)
    public let name: String
    
    /// Label for display purposes
    public let label: String
    
    /// Description shown to the LLM
    public let description: String
    /// Rule bullets in the default system prompt while this tool is active.
    public let promptGuidelines: [String]?
    
    /// Tool parameters schema (JSON Schema-like)
    public let parameters: [String: AnyCodable]?
    
    /// Custom rendering for tool calls
    public let renderCall: (@Sendable ([String: AnyCodable], Theme) -> HookComponent)?

    /// Custom call rendering with the host's configured keybinding hints.
    public let renderCallWithContext: (@Sendable ([String: AnyCodable], Theme, HookToolRenderContext) -> HookComponent)?

    /// Custom rendering for tool results
    public let renderResult: (@Sendable (HookMessage, HookMessageRenderOptions, Theme) -> HookComponent)?

    /// Custom result rendering with the host's configured keybinding hints.
    public let renderResultWithContext: (@Sendable (HookMessage, HookMessageRenderOptions, Theme, HookToolRenderContext) -> HookComponent)?

    public var renderShell: ToolRenderShell
    
    public init(
        name: String,
        label: String,
        description: String,
        parameters: [String: AnyCodable]? = nil,
        promptGuidelines: [String]? = nil,
        renderCall: (@Sendable ([String: AnyCodable], Theme) -> HookComponent)? = nil,
        renderResult: (@Sendable (HookMessage, HookMessageRenderOptions, Theme) -> HookComponent)? = nil,
        renderCallWithContext: (@Sendable ([String: AnyCodable], Theme, HookToolRenderContext) -> HookComponent)? = nil,
        renderResultWithContext: (@Sendable (HookMessage, HookMessageRenderOptions, Theme, HookToolRenderContext) -> HookComponent)? = nil,
        renderShell: ToolRenderShell = .default
    ) {
        self.name = name
        self.label = label
        self.description = description
        self.promptGuidelines = promptGuidelines
        self.parameters = parameters
        self.renderCall = renderCall
        self.renderResult = renderResult
        self.renderCallWithContext = renderCallWithContext
        self.renderResultWithContext = renderResultWithContext
        self.renderShell = renderShell
    }

    private enum CodingKeys: String, CodingKey {
        case name, label, description, parameters, promptGuidelines, renderShell
    }

    /// Decode metadata. JSON does not contain render functions.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            name: try container.decode(String.self, forKey: .name),
            label: try container.decode(String.self, forKey: .label),
            description: try container.decode(String.self, forKey: .description),
            parameters: try container.decodeIfPresent([String: AnyCodable].self, forKey: .parameters),
            promptGuidelines: try container.decodeIfPresent([String].self, forKey: .promptGuidelines),
            renderShell: try container.decodeIfPresent(String.self, forKey: .renderShell) == "self" ? .self : .default
        )
    }
}

/// A tool that has been loaded from an extension
public struct LoadedTool: Sendable {
    public let definition: ToolDefinition
    public let execute: @Sendable (String, [String: AnyCodable], CancellationToken?, ToolUpdateCallback?, HookContext) async throws -> ToolResult
    
    public init(
        definition: ToolDefinition,
        execute: @escaping @Sendable (String, [String: AnyCodable], CancellationToken?, ToolUpdateCallback?, HookContext) async throws -> ToolResult
    ) {
        self.definition = definition
        self.execute = execute
    }
}

// MARK: - Extension Result Types

/// Result from loading a single extension
public struct LoadedExtension: Sendable {
    /// Original path provided by user
    public let path: String
    
    /// Resolved absolute path
    public let resolvedPath: String
    
    /// How the extension was loaded
    public let format: ExtensionFormat
    
    /// Event handlers registered by extension
    public let handlers: [String: [HookHandler]]
    
    /// Message renderers registered by extension
    public let messageRenderers: [String: HookMessageRenderer]

    /// Display-only session-entry renderers registered by extension.
    public let entryRenderers: [String: EntryRenderer]
    
    /// Commands registered by extension
    public let commands: [String: RegisteredCommand]
    
    /// Flags registered by extension
    public let flags: [String: HookFlag]
    
    /// Shortcuts registered by extension
    public let shortcuts: [KeyId: HookShortcut]
    
    /// API setter methods (called by runner)
    public let setSendMessageHandler: HookSendMessageSetter
    public let setAppendEntryHandler: HookAppendEntrySetter
    public let setSetSessionNameHandler: @Sendable (@escaping HookSetSessionNameHandler) -> Void
    public let setGetSessionNameHandler: @Sendable (@escaping HookGetSessionNameHandler) -> Void
    public let setGetActiveToolsHandler: HookGetActiveToolsSetter
    public let setGetAllToolsHandler: HookGetAllToolsSetter
    public let setSetActiveToolsHandler: HookSetActiveToolsSetter
    public let setFlagValue: HookSetFlagValue
    
    /// Custom tools registered by extension
    public let tools: [LoadedTool]?
    
    public init(
        path: String,
        resolvedPath: String,
        format: ExtensionFormat,
        handlers: [String: [HookHandler]] = [:],
        messageRenderers: [String: HookMessageRenderer] = [:],
        entryRenderers: [String: EntryRenderer] = [:],
        commands: [String: RegisteredCommand] = [:],
        flags: [String: HookFlag] = [:],
        shortcuts: [KeyId: HookShortcut] = [:],
        setSendMessageHandler: @escaping HookSendMessageSetter,
        setAppendEntryHandler: @escaping HookAppendEntrySetter,
        setSetSessionNameHandler: @escaping @Sendable (@escaping HookSetSessionNameHandler) -> Void,
        setGetSessionNameHandler: @escaping @Sendable (@escaping HookGetSessionNameHandler) -> Void,
        setGetActiveToolsHandler: @escaping HookGetActiveToolsSetter,
        setGetAllToolsHandler: @escaping HookGetAllToolsSetter,
        setSetActiveToolsHandler: @escaping HookSetActiveToolsSetter,
        setFlagValue: @escaping HookSetFlagValue,
        tools: [LoadedTool]? = nil
    ) {
        self.path = path
        self.resolvedPath = resolvedPath
        self.format = format
        self.handlers = handlers
        self.messageRenderers = messageRenderers
        self.entryRenderers = entryRenderers
        self.commands = commands
        self.flags = flags
        self.shortcuts = shortcuts
        self.setSendMessageHandler = setSendMessageHandler
        self.setAppendEntryHandler = setAppendEntryHandler
        self.setSetSessionNameHandler = setSetSessionNameHandler
        self.setGetSessionNameHandler = setGetSessionNameHandler
        self.setGetActiveToolsHandler = setGetActiveToolsHandler
        self.setGetAllToolsHandler = setGetAllToolsHandler
        self.setSetActiveToolsHandler = setSetActiveToolsHandler
        self.setFlagValue = setFlagValue
        self.tools = tools
    }
}

/// Result from loading multiple extensions
public struct LoadExtensionsResult: Sendable {
    /// Successfully loaded hooks (extensions produce LoadedHooks for HookRunner)
    public let hooks: [LoadedHook]

    /// Errors encountered during loading
    public let errors: [ExtensionLoadError]
    public let warnings: [ResourceDiagnostic]
    var activatePendingNamespaces: (@Sendable () -> Void)?

    public init(hooks: [LoadedHook] = [], errors: [ExtensionLoadError] = [], warnings: [ResourceDiagnostic] = []) {
        self.hooks = hooks
        self.errors = errors
        self.warnings = warnings
    }
}

// MARK: - Tool Callback Types

/// Callback for streaming tool updates
public typealias ToolUpdateCallback = @Sendable (_ update: ToolResult) -> Void

/// Tool result from extension tool execution
public struct ToolResult: Sendable {
    /// Content sent to the LLM
    public let content: [ContentBlock]
    
    /// Additional data for UI/state (not sent to LLM)
    public let details: [String: AnyCodable]?
    
    /// Whether this is an error result
    public let isError: Bool
    
    public init(content: [ContentBlock], details: [String: AnyCodable]? = nil, isError: Bool = false) {
        self.content = content
        self.details = details
        self.isError = isError
    }
}
