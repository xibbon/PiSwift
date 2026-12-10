import Foundation
import Darwin
import PiSwiftAI
import PiSwiftAgent

public final class HookRunner: Sendable {
    private static let reservedShortcuts: Set<String> = [
        "ctrl+c",
        "ctrl+d",
        "ctrl+z",
        "ctrl+k",
        "ctrl+p",
        "ctrl+l",
        "ctrl+o",
        "ctrl+t",
        "ctrl+g",
        "shift+tab",
        "shift+ctrl+p",
        "alt+enter",
        "escape",
        "enter",
    ]

    public let cwd: String
    private let sessionManager: SessionManager
    private let modelRegistry: ModelRegistry
    public let mcpServers: McpServerRegistry
    private let settingsManager: SettingsManager?
    private let state: LockedState<State>
    private let eventObservers = LockedState<[UUID: @Sendable (any HookEvent) -> Void]>([:])
    private let lifecycleState = LockedState((bound: false, afterStart: Optional<@Sendable (SessionStartEvent) async -> Void>.none))

    /// Record that a host installed extension bindings, including an empty binding.
    public var extensionsBound: Bool { lifecycleState.withLock { $0.bound } }

    /// The session constructor wires the runner before a host binds extensions.
    public func markExtensionsUnbound() { lifecycleState.withLock { $0.bound = false } }

    /// Runs after every ordinary session start emission. Session owners use this to discover
    /// resources registered by a session_start handler.
    public func setAfterSessionStart(_ handler: (@Sendable (SessionStartEvent) async -> Void)?) {
        lifecycleState.withLock { $0.afterStart = handler }
    }

    private struct State: Sendable {
        var hooks: [LoadedHook]
        var getModel: @Sendable () -> Model?
        var getScopedModels: @Sendable () -> [ScopedModel]
        var getSystemPrompt: @Sendable () -> String?
        var getSystemPromptOptions: @Sendable () -> BuildSystemPromptOptions
        var isProjectTrusted: @Sendable () -> Bool
        var isIdle: @Sendable () -> Bool
        var waitForIdle: @Sendable () async -> Void
        var abort: @Sendable () -> Void
        var shutdownHandler: HookShutdownHandler
        var hasPendingMessages: @Sendable () -> Bool
        var getContextUsage: HookGetContextUsageHandler
        var compactHandler: HookCompactHandler
        var newSessionHandler: HookNewSessionHandler
        var forkHandler: HookForkHandler
        var navigateTreeHandler: HookNavigateTreeHandler
        var switchSessionHandler: HookSwitchSessionHandler
        var switchSessionOptionsHandler: HookSwitchSessionOptionsHandler?
        var reloadHandler: HookReloadHandler
        var sendUserMessageHandler: HookSendUserMessageHandler
        var setLabelHandler: HookSetLabelHandler
        var getCommandsHandler: HookGetCommandsHandler
        var setModelHandler: HookSetModelHandler
        var getThinkingLevelHandler: HookGetThinkingLevelHandler
        var setThinkingLevelHandler: HookSetThinkingLevelHandler
        var uiContext: HookUIContext
        var mode: HookMode
        var hasUI: Bool
        var errorListeners: [UUID: @Sendable (HookError) -> Void]
        var eventBusSessionGeneration = UUID()
        var reportedMcpServers: Set<String>
        /// Per-hook setters captured at initialize() so they can be re-applied to hooks
        /// added via `replaceExtensionHooks(_:)` without re-plumbing the whole TUI.
        var wiring: HookWiring?
    }

    /// Captures the setter closures that `initialize(...)` plumbs into each LoadedHook.
    /// Stored on State so the same wiring can be re-applied to hooks loaded later by `/reload`.
    private struct HookWiring: Sendable {
        var sendMessageHandler: HookSendMessageHandler
        var sendUserMessageHandler: HookSendUserMessageHandler
        var appendEntryHandler: HookAppendEntryHandler
        var appendUsageHandler: HookAppendUsageHandler
        var setSessionNameHandler: HookSetSessionNameHandler
        var getSessionNameHandler: HookGetSessionNameHandler
        var setLabelHandler: HookSetLabelHandler
        var getActiveToolsHandler: HookGetActiveToolsHandler
        var getAllToolsHandler: HookGetAllToolsHandler
        var setActiveToolsHandler: HookSetActiveToolsHandler
        var getCommandsHandler: HookGetCommandsHandler
        var setModelHandler: HookSetModelHandler
        var getThinkingLevelHandler: HookGetThinkingLevelHandler
        var setThinkingLevelHandler: HookSetThinkingLevelHandler
        var registerToolHandler: HookRegisterToolHandler
        var unregisterToolHandler: HookUnregisterToolHandler
        var registerOwnedToolHandler: HookRegisterOwnedToolHandler
        var unregisterOwnedToolHandler: HookUnregisterOwnedToolHandler

        func apply(to hook: LoadedHook) {
            hook.setSendMessageHandler(sendMessageHandler)
            hook.setSendUserMessageHandler(sendUserMessageHandler)
            hook.setAppendEntryHandler(appendEntryHandler)
            hook.setAppendUsageHandler(appendUsageHandler)
            hook.setSetSessionNameHandler(setSessionNameHandler)
            hook.setGetSessionNameHandler(getSessionNameHandler)
            hook.setSetLabelHandler(setLabelHandler)
            hook.setGetActiveToolsHandler(getActiveToolsHandler)
            hook.setGetAllToolsHandler(getAllToolsHandler)
            hook.setSetActiveToolsHandler(setActiveToolsHandler)
            hook.setGetCommandsHandler(getCommandsHandler)
            hook.setSetModelHandler(setModelHandler)
            hook.setGetThinkingLevelHandler(getThinkingLevelHandler)
            hook.setSetThinkingLevelHandler(setThinkingLevelHandler)
            hook.setRegisterToolHandler(registerToolHandler)
            hook.setUnregisterToolHandler(unregisterToolHandler)
            hook.setRegisterOwnedToolHandler(registerOwnedToolHandler)
            hook.setUnregisterOwnedToolHandler(unregisterOwnedToolHandler)
        }
    }

    private var hooks: [LoadedHook] {
        get { state.withLock { $0.hooks } }
        set { state.withLock { $0.hooks = newValue } }
    }

    private var getModel: @Sendable () -> Model? {
        get { state.withLock { $0.getModel } }
        set { state.withLock { $0.getModel = newValue } }
    }

    private var getScopedModels: @Sendable () -> [ScopedModel] {
        get { state.withLock { $0.getScopedModels } }
        set { state.withLock { $0.getScopedModels = newValue } }
    }

    private var getSystemPrompt: @Sendable () -> String? {
        get { state.withLock { $0.getSystemPrompt } }
        set { state.withLock { $0.getSystemPrompt = newValue } }
    }

    private var isIdle: @Sendable () -> Bool {
        get { state.withLock { $0.isIdle } }
        set { state.withLock { $0.isIdle = newValue } }
    }

    private var waitForIdle: @Sendable () async -> Void {
        get { state.withLock { $0.waitForIdle } }
        set { state.withLock { $0.waitForIdle = newValue } }
    }

    private var abort: @Sendable () -> Void {
        get { state.withLock { $0.abort } }
        set { state.withLock { $0.abort = newValue } }
    }

    private var hasPendingMessages: @Sendable () -> Bool {
        get { state.withLock { $0.hasPendingMessages } }
        set { state.withLock { $0.hasPendingMessages = newValue } }
    }

    private var getContextUsage: HookGetContextUsageHandler {
        get { state.withLock { $0.getContextUsage } }
        set { state.withLock { $0.getContextUsage = newValue } }
    }

    private var compactHandler: HookCompactHandler {
        get { state.withLock { $0.compactHandler } }
        set { state.withLock { $0.compactHandler = newValue } }
    }

    private var newSessionHandler: HookNewSessionHandler {
        get { state.withLock { $0.newSessionHandler } }
        set { state.withLock { $0.newSessionHandler = newValue } }
    }

    private var forkHandler: HookForkHandler {
        get { state.withLock { $0.forkHandler } }
        set { state.withLock { $0.forkHandler = newValue } }
    }

    private var navigateTreeHandler: HookNavigateTreeHandler {
        get { state.withLock { $0.navigateTreeHandler } }
        set { state.withLock { $0.navigateTreeHandler = newValue } }
    }

    private var switchSessionHandler: HookSwitchSessionHandler {
        get { state.withLock { $0.switchSessionHandler } }
        set { state.withLock { $0.switchSessionHandler = newValue } }
    }

    /// Install a host shutdown request after SDK session construction.
    public func setShutdownHandler(_ handler: @escaping HookShutdownHandler) {
        state.withLock { $0.shutdownHandler = handler }
        installCustomToolShutdownHandler(for: sessionManager, handler)
    }

    /// Install the options-aware switch path after SDK session construction.
    public func setSwitchSessionOptionsHandler(_ handler: @escaping HookSwitchSessionOptionsHandler) {
        state.withLock { $0.switchSessionOptionsHandler = handler }
    }

    private var reloadHandler: HookReloadHandler {
        get { state.withLock { $0.reloadHandler } }
        set { state.withLock { $0.reloadHandler = newValue } }
    }

    private var sendUserMessageHandler: HookSendUserMessageHandler {
        get { state.withLock { $0.sendUserMessageHandler } }
        set { state.withLock { $0.sendUserMessageHandler = newValue } }
    }

    private var setLabelHandler: HookSetLabelHandler {
        get { state.withLock { $0.setLabelHandler } }
        set { state.withLock { $0.setLabelHandler = newValue } }
    }

    private var getCommandsHandler: HookGetCommandsHandler {
        get { state.withLock { $0.getCommandsHandler } }
        set { state.withLock { $0.getCommandsHandler = newValue } }
    }

    private var setModelHandler: HookSetModelHandler {
        get { state.withLock { $0.setModelHandler } }
        set { state.withLock { $0.setModelHandler = newValue } }
    }

    private var getThinkingLevelHandler: HookGetThinkingLevelHandler {
        get { state.withLock { $0.getThinkingLevelHandler } }
        set { state.withLock { $0.getThinkingLevelHandler = newValue } }
    }

    private var setThinkingLevelHandler: HookSetThinkingLevelHandler {
        get { state.withLock { $0.setThinkingLevelHandler } }
        set { state.withLock { $0.setThinkingLevelHandler = newValue } }
    }

    private var uiContext: HookUIContext {
        get { state.withLock { $0.uiContext } }
        set { state.withLock { $0.uiContext = newValue } }
    }

    private var hasUI: Bool {
        get { state.withLock { $0.hasUI } }
        set { state.withLock { $0.hasUI = newValue } }
    }

    public init(_ hooks: [LoadedHook], _ cwd: String, _ sessionManager: SessionManager, _ modelRegistry: ModelRegistry,
                settingsManager: SettingsManager? = nil) {
        self.mcpServers = hooks.compactMap(\.mcpServerRegistry).first ?? McpServerRegistry()
        self.cwd = cwd
        self.sessionManager = sessionManager
        self.modelRegistry = modelRegistry
        self.settingsManager = settingsManager
        self.state = LockedState(State(
            hooks: hooks,
            getModel: { nil },
            getScopedModels: { [] },
            getSystemPrompt: { nil },
            getSystemPromptOptions: { BuildSystemPromptOptions(cwd: cwd) },
            isProjectTrusted: { true },
            isIdle: { true },
            waitForIdle: {},
            abort: {},
            shutdownHandler: {},
            hasPendingMessages: { false },
            getContextUsage: { nil },
            compactHandler: { _ in },
            newSessionHandler: { _ in HookCommandResult(cancelled: false) },
            forkHandler: { _ in HookCommandResult(cancelled: false) },
            navigateTreeHandler: { _, _ in HookCommandResult(cancelled: false) },
            switchSessionHandler: { _ in HookCommandResult(cancelled: false) },
            switchSessionOptionsHandler: nil,
            reloadHandler: {},
            sendUserMessageHandler: { _, _ in },
            setLabelHandler: { _, _ in },
            getCommandsHandler: { [] },
            setModelHandler: { _ in false },
            getThinkingLevelHandler: { .off },
            setThinkingLevelHandler: { _ in },
            uiContext: NoOpHookUIContext(),
            mode: .print,
            hasUI: false,
            errorListeners: [:],
            reportedMcpServers: [],
            wiring: nil
        ))
        for hook in hooks {
            wireProviderHandlers(for: hook)
        }
    }

    private func wireProviderHandlers(for hook: LoadedHook) {
        hook.setGetSettingsHandler { [settingsManager] in settingsManager?.getSettings() ?? Settings() }
        wireEventBusErrors(for: hook)
        let sourceId = hook.resolvedPath
        hook.setRegisterProviderHandler { [modelRegistry] config in
            modelRegistry.registerProvider(config, sourceId: sourceId)
        }
        hook.setUnregisterProviderHandler { [modelRegistry] provider in
            modelRegistry.unregisterProvider(provider, sourceId: sourceId)
        }
        hook.setRegisterMcpServerHandler { [mcpServers] name, config in
            try mcpServers.checkedRegister(RegisteredMcpServer(name: name, config: config, extensionPath: sourceId))
        }
        hook.setUnregisterMcpServerHandler { [mcpServers] name in
            mcpServers.unregister(name: name, extensionPath: sourceId)
        }
        hook.setGetMcpServersHandler { [mcpServers] in mcpServers.list() }
        let registerVirtual: HookRegisterVirtualModelHandler = { [weak self, modelRegistry] definition in
            try modelRegistry.registerVirtualModel(
                definition.withContext { [weak self] in
                    guard let self else { throw HookAPIError.inactive(sourceId) }
                    return self.createContext()
                }, sourceId: sourceId)
        }
        hook.setRegisterVirtualModelHandler(registerVirtual)
        hook.setUnregisterVirtualModelHandler { [modelRegistry] provider, id in
            modelRegistry.unregisterVirtualModel(provider: provider, id: id, sourceId: sourceId)
        }
        for config in hook.providerRegistrations.values {
            modelRegistry.registerProvider(config, sourceId: sourceId)
        }
        for (name, config) in hook.mcpServerRegistrations {
            if hook.mcpServerRegistry === mcpServers { continue }
            do {
                try mcpServers.checkedRegister(RegisteredMcpServer(name: name, config: config, extensionPath: sourceId))
            } catch {
                emitError(HookError(hookPath: hook.path, event: "register_mcp_server", error: error.localizedDescription))
            }
        }
        for models in hook.virtualModelRegistrations.values {
            for definition in models.values {
                do {
                    try registerVirtual(definition)
                } catch {
                    emitError(HookError(hookPath: hook.path, event: "register_virtual_model",
                                        error: error.localizedDescription))
                }
            }
        }
    }

    public func initialize(
        getModel: @escaping @Sendable () -> Model?,
        getScopedModels: @escaping @Sendable () -> [ScopedModel] = { [] },
        getSystemPrompt: @escaping @Sendable () -> String? = { nil },
        getSystemPromptOptions: (@Sendable () -> BuildSystemPromptOptions)? = nil,
        isProjectTrusted: (@Sendable () -> Bool)? = nil,
        sendMessageHandler: @escaping HookSendMessageHandler = { _, _ in },
        appendEntryHandler: @escaping HookAppendEntryHandler = { _, _ in },
        appendUsageHandler: HookAppendUsageHandler? = nil,
        setSessionNameHandler: @escaping HookSetSessionNameHandler = { _ in },
        getSessionNameHandler: @escaping HookGetSessionNameHandler = { nil },
        getActiveToolsHandler: HookGetActiveToolsHandler? = nil,
        getAllToolsHandler: HookGetAllToolsHandler? = nil,
        setActiveToolsHandler: HookSetActiveToolsHandler? = nil,
        getCommandsHandler: HookGetCommandsHandler? = nil,
        setModelHandler: HookSetModelHandler? = nil,
        getThinkingLevelHandler: HookGetThinkingLevelHandler? = nil,
        setThinkingLevelHandler: HookSetThinkingLevelHandler? = nil,
        registerToolHandler: HookRegisterToolHandler? = nil,
        unregisterToolHandler: HookUnregisterToolHandler? = nil,
        registerOwnedToolHandler: HookRegisterOwnedToolHandler? = nil,
        unregisterOwnedToolHandler: HookUnregisterOwnedToolHandler? = nil,
        sendUserMessageHandler: HookSendUserMessageHandler? = nil,
        setLabelHandler: HookSetLabelHandler? = nil,
        getContextUsage: HookGetContextUsageHandler? = nil,
        compactHandler: HookCompactHandler? = nil,
        newSessionHandler: HookNewSessionHandler? = nil,
        forkHandler: HookForkHandler? = nil,
        navigateTreeHandler: HookNavigateTreeHandler? = nil,
        switchSessionHandler: HookSwitchSessionHandler? = nil,
        switchSessionOptionsHandler: HookSwitchSessionOptionsHandler? = nil,
        shutdownHandler: HookShutdownHandler? = nil,
        reloadHandler: HookReloadHandler? = nil,
        isIdle: (@Sendable () -> Bool)? = nil,
        waitForIdle: (@Sendable () async -> Void)? = nil,
        abort: (@Sendable () -> Void)? = nil,
        hasPendingMessages: (@Sendable () -> Bool)? = nil,
        uiContext: HookUIContext? = nil,
        mode: HookMode = .print,
        hasUI: Bool = false
    ) {
        lifecycleState.withLock { $0.bound = true }
        self.getModel = getModel
        self.getScopedModels = getScopedModels
        self.getSystemPrompt = getSystemPrompt
        self.state.withLock { state in
            state.getSystemPromptOptions = getSystemPromptOptions ?? { BuildSystemPromptOptions(cwd: self.cwd) }
            state.isProjectTrusted = isProjectTrusted ?? { true }
            state.mode = mode
        }
        self.isIdle = isIdle ?? { true }
        self.waitForIdle = waitForIdle ?? {}
        self.abort = abort ?? {}
        if let shutdownHandler { setShutdownHandler(shutdownHandler) }
        self.hasPendingMessages = hasPendingMessages ?? { false }
        self.getContextUsage = getContextUsage ?? { nil }
        self.compactHandler = compactHandler ?? { _ in }
        self.sendUserMessageHandler = sendUserMessageHandler ?? { _, _ in }
        self.setLabelHandler = setLabelHandler ?? { _, _ in }
        self.getCommandsHandler = getCommandsHandler ?? { [] }
        self.setModelHandler = setModelHandler ?? { _ in false }
        self.getThinkingLevelHandler = getThinkingLevelHandler ?? { .off }
        self.setThinkingLevelHandler = setThinkingLevelHandler ?? { _ in }
        if let newSessionHandler {
            self.newSessionHandler = newSessionHandler
        }
        if let forkHandler {
            self.forkHandler = forkHandler
        }
        if let navigateTreeHandler {
            self.navigateTreeHandler = navigateTreeHandler
        }
        if let switchSessionHandler {
            self.switchSessionHandler = switchSessionHandler
        }
        if let switchSessionOptionsHandler {
            state.withLock { $0.switchSessionOptionsHandler = switchSessionOptionsHandler }
        }
        if let reloadHandler {
            self.reloadHandler = reloadHandler
        }
        self.uiContext = PromptHookUIContext(base: uiContext ?? NoOpHookUIContext(), runner: self)
        self.hasUI = hasUI

        let previousUsageHandler = state.withLock { $0.wiring?.appendUsageHandler }
        let unboundUsageHandler: HookAppendUsageHandler = { _ in throw ExtensionRuntimeNotInitialized() }
        let usageHandler = appendUsageHandler ?? previousUsageHandler ?? unboundUsageHandler
        let wiring = HookWiring(
            sendMessageHandler: sendMessageHandler,
            sendUserMessageHandler: sendUserMessageHandler ?? { _, _ in },
            appendEntryHandler: appendEntryHandler,
            appendUsageHandler: usageHandler,
            setSessionNameHandler: setSessionNameHandler,
            getSessionNameHandler: getSessionNameHandler,
            setLabelHandler: setLabelHandler ?? { _, _ in },
            getActiveToolsHandler: getActiveToolsHandler ?? { [] },
            getAllToolsHandler: getAllToolsHandler ?? { [] },
            setActiveToolsHandler: setActiveToolsHandler ?? { _ in },
            getCommandsHandler: getCommandsHandler ?? { [] },
            setModelHandler: setModelHandler ?? { _ in false },
            getThinkingLevelHandler: getThinkingLevelHandler ?? { .off },
            setThinkingLevelHandler: setThinkingLevelHandler ?? { _ in },
            registerToolHandler: registerToolHandler ?? { _ in },
            unregisterToolHandler: unregisterToolHandler ?? { _ in },
            registerOwnedToolHandler: registerOwnedToolHandler ?? { _, _ in .success(()) },
            unregisterOwnedToolHandler: unregisterOwnedToolHandler ?? { _, _ in }
        )
        state.withLock { $0.wiring = wiring }
        for hook in hooks {
            wireProviderHandlers(for: hook)
            wiring.apply(to: hook)
        }
        mcpServers.setChangeListener { [weak self] in
            guard let self else { return }
            let event = McpServersChangeEvent(servers: self.mcpServers.list())
            Task { _ = await self.emit(event) }
            self.reportUnhandledMcpServers()
        }
        reportUnhandledMcpServers()
    }

    /// Attach a host UI without re-running `initialize`, which resets handlers only
    /// `AgentSession` can rebuild.
    public func attachUI(_ ui: HookUIContext, hasUI: Bool, mode: HookMode = .tui) {
        self.uiContext = PromptHookUIContext(base: ui, runner: self)
        self.hasUI = hasUI
        state.withLock { $0.mode = mode }
    }

    public func getUIContext() -> HookUIContext {
        uiContext
    }

    public func getHasUI() -> Bool {
        hasUI
    }

    public func getHookPaths() -> [String] {
        hooks.map { $0.path }
    }

    /// Paths of currently-loaded hooks that originated from extensions (not settings hooks).
    public func getExtensionHookPaths() -> [String] {
        hooks.filter { $0.isExtension }.map { $0.path }
    }

    /// All custom tools registered by extensions (across every loaded extension hook).
    /// On name collision the last hook in iteration order wins; this matches the
    /// command-collision policy in `getRegisteredCommands()`.
    public func getExtensionTools() -> [CustomTool] {
        getExtensionToolDefinitions().map(\.tool)
    }

    public func getExtensionToolDefinitions() -> [LoadedCustomTool] {
        var byName: [String: LoadedCustomTool] = [:]
        var order: [String] = []
        for hook in hooks where hook.isExtension {
            let tools = hook.currentTools()
            for name in hook.currentToolOrder() {
                guard let tool = tools[name] else {
                    continue
                }
                if byName[name] == nil {
                    order.append(name)
                }
                byName[name] = LoadedCustomTool(path: hook.path, resolvedPath: hook.resolvedPath, tool: tool)
            }
        }
        return order.compactMap { byName[$0] }
    }

    /// Names of every extension-registered tool currently loaded. Used by
    /// `AgentSession.reloadExtensions()` to drop stale tools before adding new ones.
    public func getExtensionToolNames() -> Set<String> {
        var names: Set<String> = []
        for hook in hooks where hook.isExtension {
            for name in hook.currentTools().keys { names.insert(name) }
        }
        return names
    }

    /// Replace the extension-sourced hooks while preserving settings-defined hooks.
    /// Re-applies the wiring captured at `initialize(...)` to the new extension hooks
    /// so their `sendMessage` / `appendEntry` / etc. callbacks are connected.
    /// Returns the paths of extension hooks that were dropped (caller may want to log them).
    @discardableResult
    public func replaceExtensionHooks(_ newExtensionHooks: [LoadedHook]) -> [String] {
        let droppedHooks: [LoadedHook] = state.withLock { state in
            let dropped = state.hooks.filter { $0.isExtension }
            let kept = state.hooks.filter { !$0.isExtension }
            state.hooks = kept + newExtensionHooks
            return dropped
        }
        for hook in droppedHooks {
            modelRegistry.unregisterProviders(sourceId: hook.resolvedPath)
            // New hooks are loaded before this call. A reload of the same path has
            // already replaced its registrations in the shared registry.
            let keepNames = Set(newExtensionHooks
                .filter { $0.resolvedPath == hook.resolvedPath }
                .flatMap { $0.mcpServerRegistrations.keys })
            for server in mcpServers.list() where server.extensionPath == hook.resolvedPath && !keepNames.contains(server.name) {
                mcpServers.unregister(name: server.name, extensionPath: hook.resolvedPath)
            }
            hook.dispose()
        }
        for hook in newExtensionHooks {
            wireProviderHandlers(for: hook)
        }
        if let wiring = state.withLock({ $0.wiring }) {
            for hook in newExtensionHooks {
                wiring.apply(to: hook)
            }
        }
        return droppedHooks.map { $0.path }
    }

    /// Remove registrations before reload so a new normalized name can replace an old name.
    public func unregisterExtensionMcpServers() {
        for hook in hooks where hook.isExtension {
            mcpServers.unregisterAll(extensionPath: hook.resolvedPath)
        }
    }

    public func unregisterExtensionProviders() {
        let extensionHooks = hooks.filter { $0.isExtension }
        for hook in extensionHooks {
            modelRegistry.unregisterProviders(sourceId: hook.resolvedPath)
        }
    }

    public func dispose() {
        removeCustomToolShutdownHandler(for: sessionManager)
        let oldHooks = state.withLock { state -> [LoadedHook] in
            let oldHooks = state.hooks
            state.hooks = []
            return oldHooks
        }
        for hook in oldHooks {
            if hook.isExtension {
                modelRegistry.unregisterProviders(sourceId: hook.resolvedPath)
            }
            mcpServers.unregisterAll(extensionPath: hook.resolvedPath)
            hook.dispose()
        }
        mcpServers.setChangeListener(nil)
    }

    public func emitResourcesDiscover(cwd: String, reason: ResourcesDiscoverReason) async -> ResourceExtensionPaths {
        var skillPaths: [ResourceExtensionPath] = []
        var promptPaths: [ResourceExtensionPath] = []
        var themePaths: [ResourceExtensionPath] = []
        await dispatchEvent(ResourcesDiscoverEvent(cwd: cwd, reason: reason), extensionsOnly: true, consume: { result, hook in
            guard let result = result as? ResourcesDiscoverResult else { return false }
            let metadata = self.extensionResourceMetadata(for: hook)
            skillPaths.append(contentsOf: result.skillPaths.map { ResourceExtensionPath(path: $0, metadata: metadata) })
            promptPaths.append(contentsOf: result.promptPaths.map { ResourceExtensionPath(path: $0, metadata: metadata) })
            themePaths.append(contentsOf: result.themePaths.map { ResourceExtensionPath(path: $0, metadata: metadata) })
            return false
        })

        return ResourceExtensionPaths(skillPaths: skillPaths, promptPaths: promptPaths, themePaths: themePaths)
    }

    private func extensionResourceMetadata(for hook: LoadedHook) -> PathMetadata {
        let source = extensionSourceLabel(for: hook.resolvedPath)
        let baseDir: String? = isSyntheticPath(hook.resolvedPath)
            ? nil
            : URL(fileURLWithPath: hook.resolvedPath).deletingLastPathComponent().path
        return PathMetadata(source: source, scope: "temporary", origin: "top-level", baseDir: baseDir)
    }

    private func extensionSourceLabel(for path: String) -> String {
        if path.hasPrefix(BUILTIN_PATH_PREFIX) { return "builtin" }
        if path.hasPrefix("<") {
            return "extension:\(path.replacingOccurrences(of: "<", with: "").replacingOccurrences(of: ">", with: ""))"
        }
        let filename = URL(fileURLWithPath: path).lastPathComponent
        let name = (filename as NSString).deletingPathExtension
        return "extension:\(name)"
    }

    /// Emit an event only to hooks loaded from extensions (skips settings-defined hooks).
    /// Used by the reload lifecycle to fire `session_shutdown` / `session_start(reason: .reload)`
    /// at the extensions being swapped, without disturbing built-in hooks.
    public func emitToExtensions(_ event: HookEvent) async {
        await dispatchEvent(event, extensionsOnly: true)
    }

    /// Resolve display settings in hook load order, then use the base tool.
    public func resolveToolRenderers(_ toolName: String,
                                     base: () -> CustomToolRenderers?) -> CustomToolRenderers? {
        let resolvers = hooks.flatMap { $0.currentToolRenderers() }
        func resolve(_ index: Int) -> CustomToolRenderers? {
            guard index < resolvers.count else { return base() }
            return resolvers[index](toolName, { resolve(index + 1) })
        }
        return resolve(0)
    }

    public func getMessageRenderer(_ customType: String) -> HookMessageRenderer? {
        for hook in hooks {
            if let renderer = hook.messageRenderers[customType] {
                return renderer
            }
        }
        return nil
    }

    /// Returns display-only Markdown transformers in hook load and registration order.
    public func getMarkdownTransformers() -> [MarkdownTransformer] {
        hooks.flatMap(\.markdownTransformers)
    }

    /// Applies display-only Markdown transforms without changing session or model messages.
    public func transformMarkdown(_ markdown: String, context: MarkdownTransformContext) -> String {
        getMarkdownTransformers().reduce(markdown) { current, transformer in
            transformer(current, context)
        }
    }

    /// Returns the first entry renderer registered for `customType`, in extension
    /// load order. Entry rendering is intentionally a library surface; terminal
    /// presentation is owned by PiSwiftCodingAgentTui.
    public func getEntryRenderer(_ customType: String) -> EntryRenderer? {
        for hook in hooks {
            if let renderer = hook.entryRenderers[customType] {
                return renderer
            }
        }
        return nil
    }

    /// v0.62.0: when multiple extensions register commands with the same name, conflicting
    /// commands receive numeric invocation suffixes in load order — e.g., the first wins
    /// the bare name, the second becomes `<name>:1`, the third `<name>:2`, etc. This
    /// disambiguates extension command names so users can still invoke each one explicitly.
    public func getRegisteredCommands() -> [RegisteredCommand] {
        var commands: [RegisteredCommand] = []
        var nameCount: [String: Int] = [:]
        for hook in hooks {
            for command in hook.currentCommands().values {
                let baseName = command.name
                let count = nameCount[baseName] ?? 0
                if count == 0 {
                    commands.append(command)
                } else {
                    var renamed = command
                    renamed.name = "\(baseName):\(count)"
                    commands.append(renamed)
                }
                nameCount[baseName] = count + 1
            }
        }
        return commands
    }

    public func getFlags() -> [String: HookFlag] {
        var allFlags: [String: HookFlag] = [:]
        for hook in hooks {
            for (name, flag) in hook.flags {
                allFlags[name] = flag
            }
        }
        return allFlags
    }

    public func setFlagValue(_ name: String, _ value: HookFlagValue) {
        for hook in hooks {
            if hook.flags[name] != nil {
                hook.setFlagValue(name, value)
            }
        }
    }

    public func getShortcuts() -> [KeyId: HookShortcut] {
        var allShortcuts: [KeyId: HookShortcut] = [:]
        for hook in hooks {
            for (key, shortcut) in hook.shortcuts {
                let normalizedKey = key.lowercased()
                if Self.reservedShortcuts.contains(normalizedKey) {
                    logHookWarning("Hook shortcut '\(key)' from \(shortcut.hookPath) conflicts with built-in shortcut. Skipping.")
                    continue
                }
                if let existing = allShortcuts[normalizedKey] {
                    logHookWarning("Hook shortcut conflict: '\(key)' registered by both \(existing.hookPath) and \(shortcut.hookPath). Using \(shortcut.hookPath).")
                }
                allShortcuts[normalizedKey] = shortcut
            }
        }
        return allShortcuts
    }

    public func getCommand(_ name: String) -> RegisteredCommand? {
        for hook in hooks {
            if let command = hook.currentCommands()[name] {
                return command
            }
        }
        return nil
    }

    public func getToolSourceInfo(_ name: String) -> SourceInfo? {
        for hook in hooks.reversed() where hook.currentTools()[name] != nil {
            let path = hook.path
            return SourceInfo(path: path,
                source: getSyntheticPathSource(path) ?? extensionSourceLabel(for: path),
                scope: "temporary", origin: "top-level")
        }
        return nil
    }

    public func onError(_ listener: @escaping @Sendable (HookError) -> Void) -> @Sendable () -> Void {
        let id = UUID()
        state.withLock { $0.errorListeners[id] = listener }
        return { [weak self] in
            self?.state.withLock { $0.errorListeners[id] = nil }
        }
    }

    func advanceEventBusSessionGeneration() {
        state.withLock { $0.eventBusSessionGeneration = UUID() }
    }

    private func wireEventBusErrors(for hook: LoadedHook) {
        guard let eventBus = hook.trackedEventBus else { return }
        let hookPath = hook.path
        eventBus.setErrorReporterFactory { [weak self, weak eventBus] channel in
            guard let self, let eventBus else { return nil }
            let sessionId = self.sessionManager.getSessionId()
            let generation = self.state.withLock { $0.eventBusSessionGeneration }
            return { [weak self, weak eventBus] error in
                guard let self, let eventBus,
                      self.sessionManager.getSessionId() == sessionId else { return }
                // Reload can keep the same path. Check the bus instance for this load.
                let listeners = self.state.withLock { state -> [@Sendable (HookError) -> Void] in
                    guard state.eventBusSessionGeneration == generation,
                          state.hooks.contains(where: { $0.trackedEventBus === eventBus }) else { return [] }
                    return Array(state.errorListeners.values)
                }
                guard !listeners.isEmpty else { return }
                let report = HookError(hookPath: hookPath, event: "events:\(channel)",
                                       error: error.localizedDescription, stack: captureStack())
                for listener in listeners { listener(report) }
            }
        }
    }

    public func emitError(_ error: HookError) {
        let listeners = state.withLock { Array($0.errorListeners.values) }
        for listener in listeners {
            listener(error)
        }
    }

    public func hasHandlers(_ type: String) -> Bool {
        for hook in hooks {
            if let handlers = hook.currentHandlers()[type], !handlers.isEmpty {
                return true
            }
        }
        return false
    }

    public func getMcpServers() -> [RegisteredMcpServer] { mcpServers.list() }

    /// Report registrations that no loaded extension can connect.
    public func reportUnhandledMcpServers() {
        guard !hasHandlers("mcp_servers_change") else { return }
        for server in mcpServers.list() {
            let shouldReport = state.withLock { state in state.reportedMcpServers.insert(server.name).inserted }
            guard shouldReport else { continue }
            emitError(HookError(hookPath: server.extensionPath, event: "register_mcp_server",
                error: "MCP server \"\(server.name)\" is registered, but no loaded extension connects MCP servers; another extension may have replaced the built-in MCP support"))
        }
    }

    private func createContext() -> HookContext {
        HookContext(
            ui: uiContext,
            mode: state.withLock { $0.mode },
            hasUI: hasUI,
            cwd: cwd,
            sessionManager: sessionManager,
            modelRegistry: modelRegistry,
            model: { [weak self] in
                self?.getModel()
            },
            scopedModels: { [weak self] in
                self?.getScopedModels() ?? []
            },
            systemPrompt: { [weak self] in
                self?.getSystemPrompt()
            },
            isProjectTrusted: { [weak self] in
                self?.state.withLock { $0.isProjectTrusted() } ?? true
            },
            systemPromptOptions: { [weak self] in
                self?.state.withLock { $0.getSystemPromptOptions() } ?? BuildSystemPromptOptions(cwd: self?.cwd)
            },
            isIdle: { [weak self] in self?.isIdle() ?? true },
            abort: { [weak self] in self?.abort() },
            shutdown: { [weak self] in
                let handler = self?.state.withLock { $0.shutdownHandler }
                handler?()
            },
            hasPendingMessages: { [weak self] in self?.hasPendingMessages() ?? false },
            getContextUsage: { [weak self] in self?.getContextUsage() },
            compact: { [weak self] options in self?.compactHandler(options) }
        )
    }

    public func createShortcutContext() -> HookContext {
        createContext()
    }

    public func createCommandContext() -> HookCommandContext {
        HookCommandContext(
            ui: uiContext,
            mode: state.withLock { $0.mode },
            hasUI: hasUI,
            cwd: cwd,
            sessionManager: sessionManager,
            modelRegistry: modelRegistry,
            model: { [weak self] in
                self?.getModel()
            },
            scopedModels: { [weak self] in
                self?.getScopedModels() ?? []
            },
            systemPrompt: { [weak self] in
                self?.getSystemPrompt()
            },
            isProjectTrusted: { [weak self] in
                self?.state.withLock { $0.isProjectTrusted() } ?? true
            },
            systemPromptOptions: { [weak self] in
                self?.state.withLock { $0.getSystemPromptOptions() } ?? BuildSystemPromptOptions(cwd: self?.cwd)
            },
            isIdle: { [weak self] in self?.isIdle() ?? true },
            abort: { [weak self] in self?.abort() },
            shutdown: { [weak self] in
                let handler = self?.state.withLock { $0.shutdownHandler }
                handler?()
            },
            hasPendingMessages: { [weak self] in self?.hasPendingMessages() ?? false },
            waitForIdle: { [weak self] in await self?.waitForIdle() },
            newSession: { [weak self] options in
                guard let self else { return HookCommandResult(cancelled: true) }
                return await self.newSessionHandler(options)
            },
            fork: { [weak self] entryId in
                guard let self else { return HookCommandResult(cancelled: true) }
                return await self.forkHandler(entryId)
            },
            navigateTree: { [weak self] targetId, options in
                guard let self else { return HookCommandResult(cancelled: true) }
                return await self.navigateTreeHandler(targetId, options)
            },
            switchSession: { [weak self] sessionPath in
                guard let self else { return HookCommandResult(cancelled: true) }
                return await self.switchSessionHandler(sessionPath)
            },
            switchSessionWithOptions: { [weak self] sessionPath, options in
                guard let self else { return HookCommandResult(cancelled: true) }
                if let handler = self.state.withLock({ $0.switchSessionOptionsHandler }) {
                    return await handler(sessionPath, options)
                }
                return await self.switchSessionHandler(sessionPath)
            },
            reload: { [weak self] in
                await self?.reloadHandler()
            },
            sendMessage: { [weak self] message, options in
                let handler = self?.state.withLock { $0.wiring?.sendMessageHandler }
                handler?(message, options)
            },
            sendUserMessage: { [weak self] content, options in
                self?.sendUserMessageHandler(content, options)
            },
            setLabel: { [weak self] entryId, label in
                self?.setLabelHandler(entryId, label)
            },
            getCommands: { [weak self] in
                self?.getCommandsHandler() ?? []
            },
            setModel: { [weak self] model in
                guard let self else { return false }
                return await self.setModelHandler(model)
            },
            getThinkingLevel: { [weak self] in
                self?.getThinkingLevelHandler() ?? .off
            },
            setThinkingLevel: { [weak self] level in
                self?.setThinkingLevelHandler(level)
            },
            getContextUsage: { [weak self] in
                self?.getContextUsage()
            },
            compact: { [weak self] options in
                self?.compactHandler(options)
            }
        )
    }

    /// Observe each event before its handlers run.
    /// Calls are synchronous on the emitter's executor, outside the storage lock.
    /// Concurrent emissions can call the observer concurrently.
    /// Unsubscribe excludes later snapshots. An event already in progress can still arrive.
    public func addEventObserver(_ observer: @escaping @Sendable (any HookEvent) -> Void) -> @Sendable () -> Void {
        let id = UUID()
        eventObservers.withLock { $0[id] = observer }
        return { [weak self] in
            self?.eventObservers.withLock { $0[id] = nil }
        }
    }

    /// Use this path for all event delivery and handler calls.
    private func snapshotHandlers(_ type: String, extensionsOnly: Bool = false) -> [(LoadedHook, [HookHandler])] {
        hooks.filter { !extensionsOnly || $0.isExtension }.map { ($0, $0.currentHandlers()[type] ?? []) }
    }

    private func dispatchEvent(
        _ event: any HookEvent,
        extensionsOnly: Bool = false,
        eventForHandler: (() -> any HookEvent)? = nil,
        contextOverride: HookContext? = nil,
        consume: (Any, LoadedHook) -> Bool = { _, _ in false }
    ) async {
        let handlersSnapshot = snapshotHandlers(event.type, extensionsOnly: extensionsOnly)
        let observers = eventObservers.withLock { Array($0.values) }
        for observer in observers { observer(event) }
        let context = contextOverride ?? createContext()
        for (hook, handlers) in handlersSnapshot {
            for handler in handlers {
                do {
                    if let result = try await handler(eventForHandler?() ?? event, context), consume(result, hook) {
                        return
                    }
                } catch {
                    emitError(HookError(hookPath: hook.path, event: event.type, error: error.localizedDescription, stack: captureStack()))
                }
            }
        }
    }

    public func emit(_ event: HookEvent) async -> Any? {
        guard !(event is any HookBoundaryEvent) else {
            emitError(HookError(hookPath: "<runner>", event: event.type, error: "Use emitBoundary for boundary events"))
            return nil
        }
        if let start = event as? SessionStartEvent {
            if start.reason == .new || start.reason == .resume || start.reason == .fork {
                advanceEventBusSessionGeneration()
            }
            lifecycleState.withLock { $0.bound = true }
        }
        var lastResult: Any?
        await dispatchEvent(event, consume: { result, _ in
            lastResult = result
            if let result = result as? SessionBeforeCompactResult, result.cancel { return true }
            if let result = result as? SessionBeforeTreeResult, result.cancel { return true }
            if let result = result as? SessionBeforeForkResult, result.cancel { return true }
            if let result = result as? SessionBeforeSwitchResult, result.cancel { return true }
            return false
        })
        if let start = event as? SessionStartEvent,
           let afterStart = lifecycleState.withLock({ $0.afterStart }) {
            await afterStart(start)
        }
        return lastResult
    }

    /// Run extension input handlers in registration order. A handled result stops dispatch.
    public func emitInput(_ event: InputEvent) async -> InputEventResult {
        var text = event.text
        var images = event.images
        var handled = false
        await dispatchEvent(event, extensionsOnly: true, eventForHandler: {
            InputEvent(text: text, images: images, source: event.source,
                       streamingBehavior: event.streamingBehavior)
        }) { result, _ in
            guard let result = result as? InputEventResult else { return false }
            switch result {
            case .continue:
                return false
            case .transform(let nextText, let nextImages):
                text = nextText
                images = nextImages ?? images
                return false
            case .handled:
                handled = true
                return true
            }
        }
        if handled { return .handled }
        return .transform(text: text, images: images)
    }

    /// Apply each extension's decision in registration order. The last override wins.
    public func emitCacheWarmingDecision(_ event: CacheWarmingDecisionEvent) async -> CacheWarmingAction {
        var action = event.action
        await dispatchEvent(event, consume: { result, _ in
            if let result = result as? CacheWarmingDecisionEventResult,
               let override = result.action {
                action = override
            }
            return false
        })
        return action
    }

    @available(*, unavailable, message: "Use emitBoundary(_:buildContext:) for turn_end")
    public func emit(_ event: TurnEndEvent) async -> Any? { nil }

    @available(*, unavailable, message: "Use emitBoundary(_:buildContext:) for agent_before_settle")
    public func emit(_ event: AgentBeforeSettleEvent) async -> Any? { nil }

    /// Apply payload replacements in handler order. Each handler receives the
    /// current payload. Return nil when no handler replaces the payload.
    public func emitBeforeProviderRequest(_ payload: String) async -> String? {
        var currentPayload = payload
        var modified = false
        await dispatchEvent(BeforeProviderRequestEvent(payload: payload), eventForHandler: {
            BeforeProviderRequestEvent(payload: currentPayload)
        }) { result, _ in
            if let result = result as? BeforeProviderRequestEventResult {
                currentPayload = result.payload
                modified = true
            }
            return false
        }
        return modified ? currentPayload : nil
    }

    /// Apply each returned header set in handler order.
    /// A nil value deletes a provider or API default header.
    public func emitBeforeProviderHeaders(_ headers: ProviderHeaders) async -> ProviderHeaders {
        var currentHeaders = headers
        await dispatchEvent(BeforeProviderHeadersEvent(headers: headers), eventForHandler: {
            BeforeProviderHeadersEvent(headers: currentHeaders)
        }) { result, _ in
            if let result = result as? BeforeProviderHeadersEventResult {
                currentHeaders = mergeProviderHeaders(currentHeaders, result.headers) ?? [:]
            }
            return false
        }
        return currentHeaders
    }

    public func emitProjectTrust(_ event: ProjectTrustEvent) async -> ProjectTrustEventResult? {
        var decision: ProjectTrustEventResult?
        await dispatchEvent(event, consume: { result, _ in
            guard let result = result as? ProjectTrustEventResult else { return false }
            switch result.trusted {
            case .yes, .no:
                decision = result
                return true
            case .undecided:
                return false
            }
        })
        return decision
    }

    public func emitToolCall(_ event: ToolCallEvent, signal: CancellationToken? = nil) async -> ToolCallEventResult? {
        var lastResult: ToolCallEventResult?
        var context = createContext()
        context.signal = signal
        await dispatchEvent(event, contextOverride: context, consume: { result, _ in
            guard let result = result as? ToolCallEventResult else { return false }
            lastResult = result
            return result.block
        })
        return lastResult
    }

    /// Apply tool-result changes in handler order. Replacing model content without
    /// structured content drops the old machine-readable value.
    public func emitToolResult(_ event: ToolResultEvent) async -> ToolResultEventResult? {
        var current = event
        var modified = false
        await dispatchEvent(event, eventForHandler: { current }) { value, _ in
            guard let result = value as? ToolResultEventResult else { return false }
            if let content = result.content {
                current.content = content
                if result.structuredContent == nil { current.structuredContent = nil }
                modified = true
            }
            if let details = result.details {
                current.details = details
                modified = true
            }
            if let structured = result.structuredContent {
                current.structuredContent = structured
                modified = true
            }
            if let isError = result.isError {
                current.isError = isError
                modified = true
            }
            if let usage = result.usage {
                current.usage = usage
                modified = true
            }
            return false
        }
        guard modified else { return nil }
        return ToolResultEventResult(content: current.content, details: current.details,
                                     isError: current.isError,
                                     structuredContent: current.structuredContent,
                                     usage: current.usage)
    }

    public func emitUserBash(_ event: UserBashEvent) async throws -> UserBashEventResult? {
        let handlersSnapshot = snapshotHandlers(event.type)
        let observers = eventObservers.withLock { Array($0.values) }
        for observer in observers { observer(event) }
        let context = createContext()
        for (hook, handlers) in handlersSnapshot {
            for handler in handlers {
                do {
                    guard let value = try await handler(event, context) else { continue }
                    guard let result = value as? UserBashEventResult,
                          (result.operations == nil) != (result.result == nil) else {
                        throw HookDispatchError.invalidUserBashResult
                    }
                    return result
                } catch {
                    emitError(HookError(hookPath: hook.path, event: event.type, error: error.localizedDescription, stack: captureStack()))
                    throw error
                }
            }
        }
        return nil
    }

    public func emitContext(_ messages: [AgentMessage], signal: CancellationToken? = nil) async -> [AgentMessage] {
        _ = signal
        var currentMessages = deepCopyMessages(messages)
        let context = createContext()
        let contextHandlers = snapshotHandlers("context")
        let fullContextHandlers = snapshotHandlers("context_with_system")
        let observers = eventObservers.withLock { Array($0.values) }
        let initialEvent = ContextEvent(messages: currentMessages.filter { $0.role != "system" })
        for observer in observers { observer(initialEvent) }
        for (hook, handlers) in contextHandlers {
            for handler in handlers {
                let visible = currentMessages.filter { $0.role != "system" }
                do {
                    guard let result = try await handler(ContextEvent(messages: deepCopyMessages(visible)), context) as? ContextEventResult,
                          let replacement = result.messages else { continue }
                    if !sameMessageIdentities(replacement, visible) {
                        let prompt = getCurrentSystemMessage(currentMessages)
                        currentMessages = prompt.map { [.system($0)] + replacement } ?? replacement
                    }
                } catch {
                    emitError(HookError(hookPath: hook.path, event: "context", error: error.localizedDescription, stack: captureStack()))
                }
            }
        }
        if fullContextHandlers.contains(where: { !$0.1.isEmpty }) {
            let fullEvent = ContextWithSystemEvent(messages: currentMessages)
            for observer in observers { observer(fullEvent) }
        }
        for (hook, handlers) in fullContextHandlers {
            for handler in handlers {
                let hadLeadingSystem = currentMessages.first?.role == "system"
                do {
                    let result = try await handler(ContextWithSystemEvent(messages: deepCopyMessages(currentMessages)), context)
                    if let replacement = (result as? ContextEventResult)?.messages { currentMessages = replacement }
                    if hadLeadingSystem && currentMessages.first?.role != "system" {
                        emitError(HookError(hookPath: hook.path, event: "context_with_system", error: "Handler removed the leading system message; the request has no prompt or initial tool declarations."))
                    }
                } catch {
                    emitError(HookError(hookPath: hook.path, event: "context_with_system", error: error.localizedDescription, stack: captureStack()))
                }
            }
        }
        return currentMessages
    }

    /// Preview each accumulated draft list before the next handler runs.
    public func emitBoundary(
        _ baseEvent: any HookBoundaryBaseEvent,
        buildContext: @Sendable ([SessionBoundaryDraft]) async throws -> BoundaryContextPreview
    ) async throws -> BoundaryDispatchResult {
        var entries: [SessionBoundaryDraft] = []
        var shouldContinue = false
        var preview = try await buildContext(entries)
        var valid = true
        let context = createContext()
        let handlersSnapshot = snapshotHandlers(baseEvent.type)
        let initialEvent = baseEvent.makeEvent(entries: entries, shouldContinue: shouldContinue, context: preview)
        let observers = eventObservers.withLock { Array($0.values) }
        for observer in observers { observer(initialEvent) }
        for (hook, handlers) in handlersSnapshot {
            for handler in handlers {
                let event = baseEvent.makeEvent(entries: entries, shouldContinue: shouldContinue, context: preview)
                do {
                    if let value = try await handler(event, context) {
                        guard let result = value as? BoundaryResult else { throw HookDispatchError.invalidBoundaryResult }
                        if let replacement = result.entries { entries = replacement }
                        if let continuation = result.shouldContinue { shouldContinue = continuation }
                    }
                } catch {
                    emitError(HookError(hookPath: hook.path, event: baseEvent.type, error: error.localizedDescription, stack: captureStack()))
                }
                do {
                    preview = try await buildContext(entries)
                    valid = true
                } catch {
                    valid = false
                    emitError(HookError(hookPath: hook.path, event: baseEvent.type, error: "Invalid boundary entries: \(error.localizedDescription)", stack: captureStack()))
                }
            }
        }
        return valid
            ? BoundaryDispatchResult(entries: entries, shouldContinue: shouldContinue, context: preview, valid: true)
            : BoundaryDispatchResult(entries: [], shouldContinue: false, context: preview, valid: false)
    }

    @available(*, deprecated, message: "Use emitBeforeAgentStart(_:) with a user or custom payload")
    public func emitBeforeAgentStart(_ prompt: String, _ images: [ImageContent]?) async -> BeforeAgentStartCombinedResult? {
        await emitBeforeAgentStart(.user(prompt: prompt, images: images))
    }

    public func emitBeforeAgentStart(_ payload: BeforeAgentStartEvent.Payload) async -> BeforeAgentStartCombinedResult? {
        await emitBeforeAgentStart(payload, sections: SystemPromptSections([]))
    }

    public func emitBeforeAgentStart(_ payload: BeforeAgentStartEvent.Payload,
                                     sections initialSections: SystemPromptSections) async -> BeforeAgentStartCombinedResult? {
        var messages: [HookMessageInput] = []
        var systemPromptAppends: [String] = []
        var forcedSystemPrompt: String?
        var sections: [String: String?] = [:]
        await dispatchEvent(BeforeAgentStartEvent(payload: payload, sections: initialSections), eventForHandler: {
            var currentSections = initialSections
            currentSections.applyHookChanges(sections)
            return BeforeAgentStartEvent(payload: payload, sections: currentSections)
        }, consume: { result, _ in
            if let result = result as? BeforeAgentStartEventResult {
                if let message = result.message { messages.append(message) }
                if let append = result.systemPromptAppend, !append.isEmpty { systemPromptAppends.append(append) }
                if let prompt = result.systemPrompt { forcedSystemPrompt = prompt }
                for (name, value) in result.sections { sections.updateValue(value, forKey: name) }
            }
            return false
        })
        if messages.isEmpty && systemPromptAppends.isEmpty && forcedSystemPrompt == nil && sections.isEmpty { return nil }
        return BeforeAgentStartCombinedResult(
            messages: messages.isEmpty ? nil : messages,
            systemPromptAppend: systemPromptAppends.isEmpty ? nil : systemPromptAppends.joined(separator: "\n\n"),
            systemPrompt: forcedSystemPrompt,
            sections: sections
        )
    }

}

private func logHookWarning(_ message: String) {
    fputs("Warning: \(message)\n", stderr)
}

public enum HookDispatchError: LocalizedError, Sendable {
    case invalidUserBashResult
    case invalidBoundaryResult

    public var errorDescription: String? {
        switch self {
        case .invalidUserBashResult:
            return "Invalid user_bash handler result: return nil for local execution or exactly one operations or result value"
        case .invalidBoundaryResult:
            return "Invalid boundary handler result"
        }
    }
}

private func sameMessageIdentities(_ left: [AgentMessage], _ right: [AgentMessage]) -> Bool {
    guard left.count == right.count else { return false }
    return zip(left, right).allSatisfy { String(reflecting: $0) == String(reflecting: $1) }
}

private func captureStack() -> String {
    Thread.callStackSymbols.joined(separator: "\n")
}

private func deepCopyMessages(_ messages: [AgentMessage]) -> [AgentMessage] {
    messages.map { deepCopyAgentMessage($0) }
}

private func deepCopyAgentMessage(_ message: AgentMessage) -> AgentMessage {
    switch message {
    case .system(let system):
        return .system(system)
    case .user(let user):
        return .user(deepCopyUserMessage(user))
    case .assistant(let assistant):
        return .assistant(deepCopyAssistantMessage(assistant))
    case .toolResult(let toolResult):
        return .toolResult(deepCopyToolResultMessage(toolResult))
    case .custom(let custom):
        return .custom(AgentCustomMessage(
            role: custom.role,
            payload: custom.payload.map(deepCopyAnyCodable),
            timestamp: custom.timestamp
        ))
    }
}

private func deepCopyUserMessage(_ message: UserMessage) -> UserMessage {
    switch message.content {
    case .text(let text):
        return UserMessage(content: .text(text), timestamp: message.timestamp)
    case .blocks(let blocks):
        return UserMessage(content: .blocks(blocks.map(deepCopyContentBlock)), timestamp: message.timestamp)
    }
}

private func deepCopyAssistantMessage(_ message: AssistantMessage) -> AssistantMessage {
    var copy = message
    copy.content = message.content.map(deepCopyContentBlock)
    return copy
}

private func deepCopyToolResultMessage(_ message: ToolResultMessage) -> ToolResultMessage {
    var copy = message
    copy.content = message.content.map(deepCopyContentBlock)
    copy.details = message.details.map(deepCopyAnyCodable)
    return copy
}

private func deepCopyContentBlock(_ block: ContentBlock) -> ContentBlock {
    switch block {
    case .text(let text):
        return .text(TextContent(text: text.text, textSignature: text.textSignature))
    case .thinking(let thinking):
        return .thinking(ThinkingContent(thinking: thinking.thinking, thinkingSignature: thinking.thinkingSignature, redacted: thinking.redacted))
    case .image(let image):
        return .image(ImageContent(data: image.data, mimeType: image.mimeType))
    case .toolCall(let call):
        return .toolCall(ToolCall(
            id: call.id,
            name: call.name,
            arguments: deepCopyAnyCodableMap(call.arguments),
            thoughtSignature: call.thoughtSignature,
            namespace: call.namespace,
            argumentsJSON: call.argumentsJSON,
            argumentsError: call.argumentsError
        ))
    }
}

private func deepCopyAnyCodableMap(_ dict: [String: AnyCodable]) -> [String: AnyCodable] {
    toolArgumentsWithOrder(dict.mapValues { deepCopyAnyCodable($0) }, argumentsJSON: toolArgumentsSource(dict))
}

private func deepCopyAnyCodable(_ value: AnyCodable) -> AnyCodable {
    AnyCodable(value.jsonValue)
}
