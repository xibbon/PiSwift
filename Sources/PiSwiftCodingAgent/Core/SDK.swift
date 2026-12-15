import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodemodeRuntime

public typealias HookFactory = @Sendable (HookAPI) -> Void

public struct HookDefinition: Sendable {
    public var path: String?
    public var factory: HookFactory

    public init(path: String? = nil, factory: @escaping HookFactory) {
        self.path = path
        self.factory = factory
    }
}


public enum SystemPromptInput: Sendable {
    case text(String)
    case builder(@Sendable (String) -> String)
}

/// v0.68.0 / v0.70.0: NoToolsMode controls scope of `--no-tools` / `noTools` SDK option.
/// `.all` disables every tool (built-in + extension + custom). `.builtin` disables only
/// the default built-in set, keeping extension/custom tools active.
public enum NoToolsMode: String, Sendable {
    case all
    case builtin
}

public struct CreateAgentSessionOptions: Sendable {
    public var cwd: String?
    public var agentDir: String?
    public var authStorage: AuthStorage?
    public var modelRegistry: ModelRegistry?
    /// Read for each model request and merged over the SDK and registry defaults.
    public var clientIdentityProvider: ClientIdentityProvider?
    public var model: Model?
    public var thinkingLevel: ThinkingLevel?
    public var scopedModels: [ScopedModel]?
    /// Scope patterns for this session. An explicit list takes precedence over enabledModels and scopedModels.
    public var modelPatterns: [String]?
    public var sessionId: String?
    public var projectTrusted: Bool?
    public var offline: Bool?
    public var systemPrompt: SystemPromptInput?
    /// Optional allowlist of tool names or patterns. `*` matches any characters.
    /// When omitted, the resolved `defaultTools` setting selects the first tools,
    /// or the standard built-ins are used. Extension and custom tools use their
    /// defaults unless `noTools` changes them. An explicit list activates only
    /// matching tools. MCP tools stay registered for codemode and tool search
    /// unless an entry starts with `mcp__`; then only matching MCP tools remain.
    /// An empty list, like `noTools: .all`, disables MCP tools too.
    /// A list of only `+name`/`-name` entries changes the default selection.
    /// Modifiers take exact names. A mixed list or a modifier pattern throws.
    public var toolNames: [String]?
    /// Optional denylist of tool names or patterns. Applies after `toolNames`,
    /// including to MCP tools. `*` matches any characters.
    public var excludeTools: [String]?
    /// v0.68.0 / v0.70.0: disable tools in batch.
    /// `.all`: disable everything (no built-ins, no extensions, no custom tools).
    /// `.builtin`: keep extension/custom tools, disable only the default built-in set.
    public var noTools: NoToolsMode?
    public var toolNameCollisionPolicy: ToolNameCollisionPolicy
    public var customTools: [CustomToolDefinition]?
    public var additionalCustomToolPaths: [String]?
    public var resourceLoader: ResourceLoader?
    public var packageCommandOutput: PackageCommandOutput
    public var onPackageProgress: ProgressCallback?
    public var hooks: [HookDefinition]?
    public var additionalHookPaths: [String]?
    public var additionalExtensionPaths: [String]?
    /// Named in-process extensions that use the same API as dylib extensions.
    public var inlineExtensions: [InlineExtension]?
    public var noExtensions: Bool?
    /// Built-in extension names to disable, even when settings or explicit paths enable them.
    public var disabledBuiltinExtensions: [String]
    public var eventBus: EventBus?
    public var skills: [Skill]?
    public var contextFiles: [ContextFile]?
    public var slashCommands: [FileSlashCommand]?
    public var promptTemplates: [PromptTemplate]?
    public var sessionManager: SessionManager?
    public var settingsManager: SettingsManager?
    /// Runs this session's bash: the bash tool, subagent bash tools, and user `!` commands.
    /// When nil, they use `BashExecutorRegistry`, which is shared by every session in the
    /// process.
    public var bashOperations: BashOperations?

    public init(
        cwd: String? = nil,
        agentDir: String? = nil,
        authStorage: AuthStorage? = nil,
        modelRegistry: ModelRegistry? = nil,
        model: Model? = nil,
        thinkingLevel: ThinkingLevel? = nil,
        scopedModels: [ScopedModel]? = nil,
        sessionId: String? = nil,
        projectTrusted: Bool? = nil,
        offline: Bool? = nil,
        systemPrompt: SystemPromptInput? = nil,
        toolNames: [String]? = nil,
        excludeTools: [String]? = nil,
        noTools: NoToolsMode? = nil,
        toolNameCollisionPolicy: ToolNameCollisionPolicy = .overwrite,
        customTools: [CustomToolDefinition]? = nil,
        additionalCustomToolPaths: [String]? = nil,
        resourceLoader: ResourceLoader? = nil,
        packageCommandOutput: PackageCommandOutput = .inherit,
        onPackageProgress: ProgressCallback? = nil,
        hooks: [HookDefinition]? = nil,
        additionalHookPaths: [String]? = nil,
        additionalExtensionPaths: [String]? = nil,
        inlineExtensions: [InlineExtension]? = nil,
        noExtensions: Bool? = nil,
        disabledBuiltinExtensions: [String] = [],
        eventBus: EventBus? = nil,
        skills: [Skill]? = nil,
        contextFiles: [ContextFile]? = nil,
        slashCommands: [FileSlashCommand]? = nil,
        promptTemplates: [PromptTemplate]? = nil,
        sessionManager: SessionManager? = nil,
        settingsManager: SettingsManager? = nil,
        bashOperations: BashOperations? = nil,
        clientIdentityProvider: ClientIdentityProvider? = nil,
        modelPatterns: [String]? = nil
    ) {
        self.cwd = cwd
        self.agentDir = agentDir
        self.authStorage = authStorage
        self.modelRegistry = modelRegistry
        self.clientIdentityProvider = clientIdentityProvider
        self.model = model
        self.thinkingLevel = thinkingLevel
        self.scopedModels = scopedModels
        self.modelPatterns = modelPatterns
        self.sessionId = sessionId
        self.projectTrusted = projectTrusted
        self.offline = offline
        self.systemPrompt = systemPrompt
        self.toolNames = toolNames
        self.excludeTools = excludeTools
        self.noTools = noTools
        self.toolNameCollisionPolicy = toolNameCollisionPolicy
        self.customTools = customTools
        self.additionalCustomToolPaths = additionalCustomToolPaths
        self.resourceLoader = resourceLoader
        self.packageCommandOutput = packageCommandOutput
        self.onPackageProgress = onPackageProgress
        self.hooks = hooks
        self.additionalHookPaths = additionalHookPaths
        self.additionalExtensionPaths = additionalExtensionPaths
        self.inlineExtensions = inlineExtensions
        self.noExtensions = noExtensions
        self.disabledBuiltinExtensions = disabledBuiltinExtensions
        self.eventBus = eventBus
        self.skills = skills
        self.contextFiles = contextFiles
        self.slashCommands = slashCommands
        self.promptTemplates = promptTemplates
        self.sessionManager = sessionManager
        self.settingsManager = settingsManager
        self.bashOperations = bashOperations
    }
}

public struct CreateAgentSessionResult: Sendable {
    public var session: AgentSession
    public var customToolsResult: CustomToolsLoadResult
    public var modelFallbackMessage: String?
    public var diagnostics: [ResourceDiagnostic]

    public init(session: AgentSession, customToolsResult: CustomToolsLoadResult, modelFallbackMessage: String?, diagnostics: [ResourceDiagnostic] = []) {
        self.diagnostics = diagnostics
        self.session = session
        self.customToolsResult = customToolsResult
        self.modelFallbackMessage = modelFallbackMessage
    }
}

public struct SettingsSnapshot: Sendable {
    public var defaultProvider: String?
    public var defaultModel: String?
    public var defaultThinkingLevel: String?
    public var steeringMode: String
    public var followUpMode: String
    public var transport: Transport
    public var defaultProjectTrust: DefaultProjectTrust
    public var theme: String?
    public var compaction: CompactionSettings
    public var retry: RetrySettings
    public var hideThinkingBlock: Bool
    public var shellPath: String?
    public var collapseChangelog: Bool
    public var hooks: [String]
    public var customTools: [String]
    public var skills: SkillsSettings
    public var terminal: TerminalSettings
    public var images: ImageSettings
    public var enabledModels: [String]?
    public var doubleEscapeAction: String
    public var editorPaddingX: Int
    public var showHardwareCursor: Bool
    public var codeBlockIndent: String
    public var enableAnalytics: Bool
    public var trackingId: String?
    public var httpIdleTimeoutMs: Int
    public var websocketConnectTimeoutMs: Int?
    public var thinkingBudgets: ThinkingBudgets?

    public init(
        defaultProvider: String?,
        defaultModel: String?,
        defaultThinkingLevel: String?,
        steeringMode: String,
        followUpMode: String,
        transport: Transport,
        defaultProjectTrust: DefaultProjectTrust,
        theme: String?,
        compaction: CompactionSettings,
        retry: RetrySettings,
        hideThinkingBlock: Bool,
        shellPath: String?,
        collapseChangelog: Bool,
        hooks: [String],
        customTools: [String],
        skills: SkillsSettings,
        terminal: TerminalSettings,
        images: ImageSettings,
        enabledModels: [String]?,
        doubleEscapeAction: String,
        editorPaddingX: Int,
        showHardwareCursor: Bool,
        codeBlockIndent: String,
        enableAnalytics: Bool,
        trackingId: String?,
        httpIdleTimeoutMs: Int,
        websocketConnectTimeoutMs: Int?,
        thinkingBudgets: ThinkingBudgets?
    ) {
        self.defaultProvider = defaultProvider
        self.defaultModel = defaultModel
        self.defaultThinkingLevel = defaultThinkingLevel
        self.steeringMode = steeringMode
        self.followUpMode = followUpMode
        self.transport = transport
        self.defaultProjectTrust = defaultProjectTrust
        self.theme = theme
        self.compaction = compaction
        self.retry = retry
        self.hideThinkingBlock = hideThinkingBlock
        self.shellPath = shellPath
        self.collapseChangelog = collapseChangelog
        self.hooks = hooks
        self.customTools = customTools
        self.skills = skills
        self.terminal = terminal
        self.images = images
        self.enabledModels = enabledModels
        self.doubleEscapeAction = doubleEscapeAction
        self.editorPaddingX = editorPaddingX
        self.showHardwareCursor = showHardwareCursor
        self.codeBlockIndent = codeBlockIndent
        self.enableAnalytics = enableAnalytics
        self.trackingId = trackingId
        self.httpIdleTimeoutMs = httpIdleTimeoutMs
        self.websocketConnectTimeoutMs = websocketConnectTimeoutMs
        self.thinkingBudgets = thinkingBudgets
    }
}

private func writeStderr(_ message: String) {
    if let data = message.data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

package let defaultModelPerProvider: [(KnownProvider, String)] = [
    (.amazonBedrock, "us.anthropic.claude-opus-5-5"),
    (.antLing, "Ling-3.1-flash"),
    (.anthropic, "claude-opus-5-5"),
    (.openai, "gpt-6.2-sol"),
    (.azure, "gpt-6.2-sol"),
    (.openaiCodex, "gpt-6.2-sol"),
    (.radius, "deepseek-v4.1-flash"),
    (.nvidia, "nvidia/nemotron-3.5-super-vl-120b-a12b"),
    (.deepseek, "deepseek-v4-pro"),
    (.google, "gemini-4-argon"),
    (.googleVertex, "gemini-4-argon"),
    (.googleAIUltra, "gemini-4-hydrogen"),
    (.githubCopilot, "gpt-6.1-sol"),
    (.openrouter, "moonshotai/kimi-k2.7-code"),
    (.vercelAiGateway, "zai/glm-5.3"),
    (.xai, "grok-4.7"),
    (.groq, "openai/gpt-oss-120b"),
    (.cerebras, "gpt-oss-120b"),
    (.zai, "glm-5.3"),
    (.zaiCodingCn, "glm-5.3"),
    (.mistral, "mistral-medium-latest"),
    (.minimax, "MiniMax-M3"),
    (.minimaxCn, "MiniMax-M3"),
    (.moonshotai, "kimi-k2.7-code"),
    (.moonshotaiCn, "kimi-k2.7-code"),
    (.huggingface, "moonshotai/Kimi-K2.7-Code"),
    (.fireworks, "accounts/fireworks/models/kimi-k3"),
    (.together, "moonshotai/Kimi-K3"),
    (.baseten, "zai-org/GLM-5.3"),
    (.opencode, "kimi-k3.1-pro"),
    (.opencodeGo, "kimi-k3.1-pro"),
    (.kimiCoding, "kimi-for-coding"),
    (.meta, "muse-spark-1.3"),
    (.cloudflareWorkersAi, "@cf/zai-org/glm-5.3"),
    (.cloudflareAiGateway, "workers-ai/@cf/zai-org/glm-5.3"),
    (.qwenTokenPlan, "qwen3.8-max"),
    (.qwenTokenPlanCn, "qwen3.8-max"),
    (.qwenTokenPlanIndividual, "qwen3.8-max"),
    (.qwenTokenPlanIndividualCn, "qwen3.8-max"),
    (.xiaomi, "mimo-v2.6-pro"),
    (.xiaomiTokenPlanCn, "mimo-v2.6-pro"),
    (.xiaomiTokenPlanAms, "mimo-v2.6-pro"),
    (.xiaomiTokenPlanSgp, "mimo-v2.6-pro"),
]

/// Returns the default chat model id for an exact provider id, or nil if none is set.
public func defaultModelId(forProvider provider: String) -> String? {
    defaultModelPerProvider.first { $0.0.rawValue == provider }?.1
}

public func selectDefaultModel(available: [Model], registry: ModelRegistry) async -> Model? {
    for (provider, modelId) in defaultModelPerProvider {
        if let match = available.first(where: { $0.provider == provider.rawValue && $0.id == modelId }),
           registry.hasConfiguredAuth(match) {
            return match
        }
    }
    return nil
}

public func discoverAuthStorage(agentDir: String = getAgentDir()) -> AuthStorage {
    AuthStorage.create((agentDir as NSString).appendingPathComponent("auth.json"))
}

public func discoverModels(authStorage: AuthStorage, agentDir: String = getAgentDir()) -> ModelRegistry {
    ModelRegistry(authStorage, agentDir)
}

public func discoverHooks(_ eventBus: EventBus, cwd: String? = nil, agentDir: String? = nil) async -> [HookDefinition] {
    let resolvedCwd = cwd ?? FileManager.default.currentDirectoryPath
    let resolvedAgentDir = agentDir ?? getAgentDir()

    let result = discoverAndLoadHooks([], resolvedCwd, resolvedAgentDir, eventBus)
    for error in result.errors {
        writeStderr("Failed to load hook \"\(error.path)\": \(error.error)\n")
    }

    return result.hooks.map { loaded in
        HookDefinition(path: loaded.path, factory: createFactoryFromLoadedHook(loaded))
    }
}

public func discoverHooks(cwd: String? = nil, agentDir: String? = nil) async -> [HookDefinition] {
    await discoverHooks(createEventBus(), cwd: cwd, agentDir: agentDir)
}

public func discoverCustomTools(_ eventBus: EventBus, cwd: String? = nil, agentDir: String? = nil) async -> [CustomToolDefinition] {
    let resolvedCwd = cwd ?? FileManager.default.currentDirectoryPath
    let resolvedAgentDir = agentDir ?? getAgentDir()

    var builtInToolNames = createAllTools(cwd: resolvedCwd).keys.map { $0.rawValue }
    if !builtInToolNames.contains("subagent") {
        builtInToolNames.append("subagent")
    }
    let result = discoverAndLoadCustomTools([], resolvedCwd, builtInToolNames, resolvedAgentDir, eventBus)
    for error in result.errors {
        writeStderr("Failed to load custom tool \"\(error.path)\": \(error.error)\n")
    }

    return result.tools.map { CustomToolDefinition(path: $0.path, tool: $0.tool) }
}

public func discoverCustomTools(cwd: String? = nil, agentDir: String? = nil) async -> [CustomToolDefinition] {
    await discoverCustomTools(createEventBus(), cwd: cwd, agentDir: agentDir)
}

public func discoverSkills(cwd: String? = nil, agentDir: String? = nil, settings: SkillsSettings? = nil) -> [Skill] {
    let resolvedCwd = cwd ?? FileManager.default.currentDirectoryPath
    let resolvedAgentDir = agentDir ?? getAgentDir()
    let settings = settings ?? SkillsSettings()
    return loadSkills(LoadSkillsOptions(
        cwd: resolvedCwd,
        agentDir: resolvedAgentDir,
        enableCodexUser: settings.enableCodexUser,
        enableClaudeUser: settings.enableClaudeUser,
        enableClaudeProject: settings.enableClaudeProject,
        enablePiUser: settings.enablePiUser,
        enablePiProject: settings.enablePiProject,
        customDirectories: settings.customDirectories,
        ignoredSkills: settings.ignoredSkills,
        includeSkills: settings.includeSkills
    )).skills
}

public func discoverContextFiles(cwd: String? = nil, agentDir: String? = nil) -> [ContextFile] {
    loadProjectContextFiles(LoadContextFilesOptions(
        cwd: cwd ?? FileManager.default.currentDirectoryPath,
        agentDir: agentDir ?? getAgentDir()
    ))
}

public func discoverSlashCommands(cwd: String? = nil, agentDir: String? = nil) -> [FileSlashCommand] {
    loadSlashCommands(LoadSlashCommandsOptions(
        cwd: cwd ?? FileManager.default.currentDirectoryPath,
        agentDir: agentDir ?? getAgentDir()
    ))
}

public func discoverPromptTemplates(cwd: String? = nil, agentDir: String? = nil) -> [PromptTemplate] {
    loadPromptTemplates(LoadPromptTemplatesOptions(
        cwd: cwd ?? FileManager.default.currentDirectoryPath,
        agentDir: agentDir ?? getAgentDir()
    ))
}

public func discoverSubagents(cwd: String? = nil, agentDir: String? = nil, scope: SubagentScope? = nil) -> SubagentDiscoveryResult {
    loadSubagents(LoadSubagentsOptions(
        cwd: cwd ?? FileManager.default.currentDirectoryPath,
        agentDir: agentDir ?? getAgentDir(),
        scope: scope
    ))
}

public func loadSettings(cwd: String? = nil, agentDir: String? = nil) -> SettingsSnapshot {
    let manager = SettingsManager.create(cwd ?? FileManager.default.currentDirectoryPath, agentDir ?? getAgentDir())
    return SettingsSnapshot(
        defaultProvider: manager.getDefaultProvider(),
        defaultModel: manager.getDefaultModel(),
        defaultThinkingLevel: manager.getDefaultThinkingLevel(),
        steeringMode: manager.getSteeringMode(),
        followUpMode: manager.getFollowUpMode(),
        transport: manager.getTransport(),
        defaultProjectTrust: manager.getDefaultProjectTrust(),
        theme: manager.getTheme(),
        compaction: manager.getCompactionSettings(),
        retry: manager.getRetrySettings(),
        hideThinkingBlock: manager.getHideThinkingBlock(),
        shellPath: manager.getShellPath(),
        collapseChangelog: manager.getCollapseChangelog(),
        hooks: manager.getHooks(),
        customTools: manager.getCustomTools(),
        skills: manager.getSkillsSettings(),
        terminal: manager.getTerminalSettings(),
        images: ImageSettings(autoResize: manager.getAutoResizeImages(), blockImages: manager.getBlockImages()),
        enabledModels: manager.getEnabledModels(),
        doubleEscapeAction: manager.getDoubleEscapeAction(),
        editorPaddingX: manager.getEditorPaddingX(),
        showHardwareCursor: manager.getShowHardwareCursor(),
        codeBlockIndent: manager.getCodeBlockIndent(),
        enableAnalytics: manager.getEnableAnalytics(),
        trackingId: manager.getTrackingId(),
        httpIdleTimeoutMs: manager.getHttpIdleTimeoutMs(),
        websocketConnectTimeoutMs: manager.getWebSocketConnectTimeoutMs(),
        thinkingBudgets: manager.getThinkingBudgets()
    )
}

private func createLoadedHooksFromDefinitions(_ definitions: [HookDefinition], eventBus: EventBus,
                                              pendingNamespaces: LockedState<PendingNamespaceRegistry>) -> [LoadedHook] {
    definitions.map { definition in
        let path = definition.path ?? "<inline>"
        let api = HookAPI(events: eventBus, hookPath: path, classicPendingNamespaces: pendingNamespaces)
        api.setExecCwd(FileManager.default.currentDirectoryPath)
        definition.factory(api)
        return LoadedHook(
            path: path,
            resolvedPath: path,
            handlers: api.handlers,
            messageRenderers: api.messageRenderers,
            markdownTransformers: api.markdownTransformers,
            entryRenderers: api.entryRenderers,
            commands: api.commands,
            currentCommands: { api.commands },
            flags: api.flags,
            shortcuts: api.shortcuts,
            tools: api.tools,
            currentTools: { api.tools },
            currentToolOrder: { api.toolRegistrationOrder },
            toolRegistrationErrors: api.toolRegistrationErrors,
            toolRenderers: api.toolRenderers,
            currentToolRenderers: { api.toolRenderers },
            providerRegistrations: api.providerRegistrations,
            virtualModelRegistrations: api.virtualModelRegistrations,
            setSendMessageHandler: api.setSendMessageHandler,
            setSendUserMessageHandler: api.setSendUserMessageHandler,
            setAppendEntryHandler: api.setAppendEntryHandler,
            setAppendUsageHandler: api.setAppendUsageHandler,
            setSetSessionNameHandler: api.setSetSessionNameHandler,
            setGetSessionNameHandler: api.setGetSessionNameHandler,
            setSetLabelHandler: api.setSetLabelHandler,
            setGetActiveToolsHandler: api.setGetActiveToolsHandler,
            setGetAllToolsHandler: api.setGetAllToolsHandler,
            setGetSettingsHandler: api.setGetSettingsHandler,
            setSetActiveToolsHandler: api.setSetActiveToolsHandler,
            setGetCommandsHandler: api.setGetCommandsHandler,
            setSetModelHandler: api.setSetModelHandler,
            setGetThinkingLevelHandler: api.setGetThinkingLevelHandler,
            setSetThinkingLevelHandler: api.setSetThinkingLevelHandler,
            setRegisterProviderHandler: api.setRegisterProviderHandler,
            setUnregisterProviderHandler: api.setUnregisterProviderHandler,
            setRegisterVirtualModelHandler: api.setRegisterVirtualModelHandler,
            setUnregisterVirtualModelHandler: api.setUnregisterVirtualModelHandler,
            setRegisterToolHandler: api.setRegisterToolHandler,
            setUnregisterToolHandler: api.setUnregisterToolHandler,
            setRegisterOwnedToolHandler: api.setRegisterOwnedToolHandler,
            setUnregisterOwnedToolHandler: api.setUnregisterOwnedToolHandler,
            setFlagValue: api.setFlagValue,
            dispose: api.disposeRuntime
        ).withTrackedEventBus(api.trackedEventBus)
    }
}

private func createFactoryFromLoadedHook(_ loaded: LoadedHook) -> HookFactory {
    { api in
        for (eventType, handlers) in loaded.handlers {
            for handler in handlers {
                api.onAny(eventType, handler)
            }
        }
        for (customType, renderer) in loaded.messageRenderers {
            api.registerMessageRenderer(customType, renderer)
        }
        for resolver in loaded.currentToolRenderers() {
            api.registerToolRenderer(resolver)
        }
        for transformer in loaded.markdownTransformers {
            api.registerMarkdownTransformer(transformer)
        }
        for (customType, renderer) in loaded.entryRenderers {
            api.registerEntryRenderer(customType, renderer)
        }
        for command in loaded.commands.values {
            api.registerCommand(command.name, description: command.description, handler: command.handler)
        }
        for flag in loaded.flags.values {
            api.registerFlag(flag.name, HookFlagOptions(
                description: flag.description,
                type: flag.type,
                defaultValue: flag.defaultValue
            ))
        }
        for shortcut in loaded.shortcuts.values {
            api.registerShortcut(shortcut.shortcut, description: shortcut.description, handler: shortcut.handler)
        }
        let tools = loaded.currentTools()
        for name in loaded.currentToolOrder() {
            if let tool = tools[name] {
                api.registerTool(tool)
            }
        }
        for provider in loaded.providerRegistrations.values {
            api.registerProvider(provider)
        }
        for models in loaded.virtualModelRegistrations.values {
            for model in models.values { try? api.registerVirtualModel(model) }
        }
    }
}

private func extensionLoadDiagnostic(_ failure: ExtensionLoadError) -> ResourceDiagnostic {
    let path: String
    let error: String
    switch failure {
    case .fileNotFound(let source):
        (path, error) = (source, "Extension not found")
    case .invalidExtension(let source, let detail), .compilationError(let source, let detail),
         .packageLoadError(let source, let detail), .loadError(let source, let detail):
        (path, error) = (source, detail)
    case .ioError(let source, let cause):
        (path, error) = (source, cause.localizedDescription)
    }
    return ResourceDiagnostic(type: "error", message: "Failed to load extension \"\(path)\": \(error)", path: path)
}

public func createAgentSession(_ options: CreateAgentSessionOptions = CreateAgentSessionOptions()) async throws -> CreateAgentSessionResult {
    if let sessionId = options.sessionId { try SessionManager.validateSessionId(sessionId) }
    if let names = options.toolNames, let problem = getToolListError(names) {
        throw ToolSelectionError.invalidToolsOption(problem)
    }
    let cwd = options.cwd ?? FileManager.default.currentDirectoryPath
    let agentDir = options.agentDir ?? getAgentDir()
    let eventBus = options.eventBus ?? createEventBus()
    var resourceLoader = options.resourceLoader

    let authStorage = options.authStorage ?? discoverAuthStorage(agentDir: agentDir)
    let modelRegistry = options.modelRegistry ?? discoverModels(authStorage: authStorage, agentDir: agentDir)
    time("discoverModels")

    let projectTrusted = options.projectTrusted ?? true
    let settingsManager = options.settingsManager ?? SettingsManager.create(cwd, agentDir, projectTrusted: projectTrusted)
    time("settingsManager")
    let hostIdentityProvider = options.clientIdentityProvider
    let clientIdentityProvider: ClientIdentityProvider = {
        mergeClientIdentity(getCodingAgentClientIdentity(settingsManager),
                            modelRegistry.clientIdentityProvider?(), hostIdentityProvider?())
    }
    let sessionManager = try options.sessionManager ?? SessionManager.create(
        cwd, getProfileSessionDir(cwd: cwd, agentDir: agentDir), sessionId: options.sessionId)
    time("sessionManager")

    if resourceLoader == nil {
        let loader = DefaultResourceLoader(DefaultResourceLoaderOptions(
            cwd: cwd,
            agentDir: agentDir,
            settingsManager: settingsManager,
            packageCommandOutput: options.packageCommandOutput,
            onPackageProgress: options.onPackageProgress,
            noExtensions: options.noExtensions,
            builtinExtensions: (options.inlineExtensions ?? []).filter(\.builtin).map(\.name),
            disabledBuiltinExtensions: options.disabledBuiltinExtensions,
            projectTrusted: projectTrusted,
            offline: options.offline ?? false
        ))
        await loader.reload()
        time("resourceLoader.reload")
        resourceLoader = loader
    }

    let resolvedResourceLoader = resourceLoader!

    let toolRegistrationRegistry = ToolRegistrationRegistry(collisionPolicy: options.toolNameCollisionPolicy)
    let classicPendingNamespaces = LockedState(toolRegistrationRegistry.pendingNamespaces)
    var allLoadedHooks: [LoadedHook] = []
    var extensionDiagnostics: [ResourceDiagnostic] = []

    if let hooks = options.hooks {
        if !hooks.isEmpty {
            allLoadedHooks = createLoadedHooksFromDefinitions(hooks, eventBus: eventBus,
                                                             pendingNamespaces: classicPendingNamespaces)
        }
    } else {
        let hookPaths = settingsManager.getHooks() + (options.additionalHookPaths ?? [])
        let loadResult = discoverAndLoadHooks(hookPaths, cwd, agentDir, eventBus,
                                              pendingNamespaces: classicPendingNamespaces)
        time("discoverAndLoadHooks")
        extensionDiagnostics += loadResult.errors.map {
            ResourceDiagnostic(type: "error", message: "Failed to load hook \"\($0.path)\": \($0.error)", path: $0.path)
        }
        allLoadedHooks = loadResult.hooks
    }

    // Load extensions (plain .swift files) before model selection so provider
    // registrations are visible to restored/default model resolution.
    let noExtensions = (options.noExtensions ?? false) || resolvedResourceLoader.areExtensionsDisabled()
    let configuredExtensionPaths = settingsManager.getExtensionPaths()
    let explicitExtensionPaths = options.additionalExtensionPaths ?? []
    let extensionPaths = (noExtensions ? explicitExtensionPaths : configuredExtensionPaths + explicitExtensionPaths)
        .filter { path in
            // Built-in selectors belong to inline extension selection, not the file loader.
            !["", "+", "-", "!"].contains { path.hasPrefix($0 + BUILTIN_PATH_PREFIX) }
        }
    let inlineExtensions = options.inlineExtensions ?? []
    let globalExtensionEntries = settingsManager.getGlobalSettings().extensions ?? []
    let projectExtensionEntries = projectTrusted ? settingsManager.getProjectSettings().extensions ?? [] : []
    let projectExtensionBaseDir = URL(fileURLWithPath: cwd).appendingPathComponent(CONFIG_DIR_NAME).path
    let disabledBuiltinExtensions = Set(options.disabledBuiltinExtensions)
    let explicitBuiltinPaths = Set(explicitExtensionPaths.filter {
        $0.hasPrefix(BUILTIN_PATH_PREFIX) &&
            !disabledBuiltinExtensions.contains(String($0.dropFirst(BUILTIN_PATH_PREFIX.count)))
    })
    let knownBuiltinPaths = Set(inlineExtensions.filter(\.builtin).map { BUILTIN_PATH_PREFIX + $0.name })
    let selectedInlineExtensions = inlineExtensions.filter { item in
        if !item.builtin { return !noExtensions }
        if disabledBuiltinExtensions.contains(item.name) { return false }
        let path = BUILTIN_PATH_PREFIX + item.name
        return explicitBuiltinPaths.contains(path) || (!noExtensions && resolveBuiltinExtension(path: path,
            globalEntries: globalExtensionEntries, projectEntries: projectExtensionEntries,
            globalBaseDir: agentDir, projectBaseDir: projectExtensionBaseDir).enabled)
    }
    // Only the built-in tools that this session creates reserve their names.
    let builtInToolNames = availableBuiltInToolNames(bash: BashToolOptions(operations: options.bashOperations),
                                                     includesSubagent: true).map(\.rawValue)
    var customToolsResult: CustomToolsLoadResult
    if options.noTools == .all, options.toolNames == nil {
        // v0.68.0/v0.70.0: --no-tools disables extension/custom tools too. Don't load any.
        customToolsResult = CustomToolsLoadResult(tools: [], errors: [])
    } else if let customTools = options.customTools {
        let loadedTools = customTools.map { definition in
            let path = definition.path ?? "<inline>"
            return LoadedCustomTool(path: path, resolvedPath: path, tool: definition.tool)
        }
        customToolsResult = CustomToolsLoadResult(tools: loadedTools, errors: [])
    } else {
        let configuredPaths = settingsManager.getCustomTools() + (options.additionalCustomToolPaths ?? [])
        customToolsResult = discoverAndLoadCustomTools(configuredPaths, cwd, builtInToolNames, agentDir, eventBus)
        extensionDiagnostics += customToolsResult.errors.map {
            ResourceDiagnostic(type: "error", message: "Failed to load custom tool \"\($0.path)\": \($0.error)", path: $0.path)
        }
    }

    // Every load starts with the built-in and custom tool names, so extensions see the same owners.
    let startupCustomTools = customToolsResult.tools
    let seedToolRegistrationRegistry: @Sendable (ToolRegistrationRegistry) -> HookAPIError? = { registry in
        for name in builtInToolNames {
            _ = registry.register(name: name, ownerPath: BUILTIN_PATH_PREFIX + name, kind: .fixed)
        }
        var firstError: HookAPIError?
        for loaded in startupCustomTools {
            if let error = registry.register(name: loaded.tool.name, ownerPath: loaded.path,
                                             exposure: loaded.tool.exposure ?? .direct, kind: .fixed) {
                firstError = firstError ?? error
            }
        }
        return firstError
    }
    if let customToolCollision = seedToolRegistrationRegistry(toolRegistrationRegistry) {
        throw customToolCollision
    }
    let loadInlineExtensions: @Sendable (ToolRegistrationRegistry) -> LoadExtensionsResult = { registry in
        var hooks: [LoadedHook] = []
        var errors: [ExtensionLoadError] = explicitBuiltinPaths.subtracting(knownBuiltinPaths).sorted().map {
            .invalidExtension(path: $0, reason: "Unknown built-in extension: \($0)")
        }
        for inlineExtension in selectedInlineExtensions {
            let result = ExtensionLoader.load(inlineExtension, cwd: cwd, eventBus: eventBus, toolRegistrationRegistry: registry)
            if let hook = result.hook {
                hooks.append(hook)
            }
            if let error = result.error {
                errors.append(error)
            }
        }
        return LoadExtensionsResult(hooks: hooks, errors: errors)
    }
    let extensionResult = await discoverAndLoadExtensions(
        extensionPaths,
        cwd,
        agentDir,
        eventBus,
        includeProjectExtensions: projectTrusted,
        discoverDefaults: !noExtensions,
        toolRegistrationRegistry: toolRegistrationRegistry
    )
    time("discoverAndLoadExtensions")
    let inlineExtensionResult = loadInlineExtensions(toolRegistrationRegistry)
    let replacementResult = omitReplacedExtensions(extensionResult.hooks + inlineExtensionResult.hooks)
    allLoadedHooks += replacementResult.hooks
    extensionDiagnostics += extensionResult.warnings + inlineExtensionResult.warnings + replacementResult.warnings
    extensionDiagnostics += (extensionResult.errors + inlineExtensionResult.errors).map(extensionLoadDiagnostic)
    extensionDiagnostics += allLoadedHooks.flatMap { hook in
        hook.toolRegistrationErrors.map { error in
            ResourceDiagnostic(type: "error", message: error.localizedDescription, path: hook.path)
        }
    }

    // Closure used by AgentSession.reloadExtensions() so /reload can swap extensions live.
    // Captures the same paths/cwd/agentDir/eventBus the initial load used. SDK extension
    // resolution is repeated inside discoverAndLoadExtensions so it picks up newly-installed
    // SDKs too.
    let reloadExtensionsHook: @Sendable () async -> LoadExtensionsResult = {
        let registry = ToolRegistrationRegistry(collisionPolicy: options.toolNameCollisionPolicy)
        _ = seedToolRegistrationRegistry(registry)
        let fileExtensions = await discoverAndLoadExtensions(
            extensionPaths,
            cwd,
            agentDir,
            eventBus,
            includeProjectExtensions: projectTrusted,
            discoverDefaults: !noExtensions,
            toolRegistrationRegistry: registry
        )
        let inlineExtensions = loadInlineExtensions(registry)
        let replaced = omitReplacedExtensions(fileExtensions.hooks + inlineExtensions.hooks)
        var result = LoadExtensionsResult(hooks: replaced.hooks,
            errors: fileExtensions.errors + inlineExtensions.errors,
            warnings: fileExtensions.warnings + inlineExtensions.warnings + replaced.warnings)
        result.activatePendingNamespaces = {
            classicPendingNamespaces.withLock { $0 = registry.pendingNamespaces }
        }
        return result
    }

    // Always create a HookRunner — even with zero hooks at startup, /reload can add
    // extensions later, and the agent's beforeToolCall/onPayload/onResponse closures need
    // a runner instance to forward events to. The closures gate at call-time on
    // `hasHandlers(...)`, so empty runners cost nothing.
    let hookRunner = HookRunner(allLoadedHooks, cwd, sessionManager, modelRegistry, settingsManager: settingsManager)

    _ = await modelRegistry.refresh(ModelsRefreshOptions(allowNetwork: false))
    await modelRegistry.resolveUnknownStoredProviderAuth()
    if let modelsJsonError = modelRegistry.getError() {
        extensionDiagnostics.append(ResourceDiagnostic(type: "warning", message: "models.json error: \(modelsJsonError)"))
    }

    let existingSession = sessionManager.buildSessionContext()
    time("loadSession")
    let hasExistingSession = !existingSession.messages.isEmpty
    let sessionModel = getBranchSelection(sessionManager.getBranch(), getModel: modelRegistry.find)
    let resolvesModelScope = options.modelPatterns != nil || options.scopedModels == nil
    let scopePatterns = options.modelPatterns ?? (resolvesModelScope ? settingsManager.getEnabledModels() : nil)
    let scope = await resolveModelScopeWithDiagnostics(scopePatterns ?? [], modelRegistry)
    let scopedModels = resolvesModelScope ? scope.scopedModels : options.scopedModels ?? []

    var model = options.model
    var unavailableSessionModel: (provider: String, modelId: String)?

    if model == nil, hasExistingSession, let existingModel = sessionModel {
        if let restored = modelRegistry.find(existingModel.provider, existingModel.modelId),
           await modelRegistry.isAvailable(restored) {
            model = restored
        }
        if model == nil {
            unavailableSessionModel = existingModel
        }
    }

    if model == nil, !hasExistingSession, let scoped = scopedModels.first {
        model = scoped.model
    }

    if model == nil {
        model = await findSessionDefaultModel(settingsManager, modelRegistry)
        time("findAvailableModel")
    }

    let modelFallbackMessage: String?
    var sessionDiagnostics = collectSettingsDiagnostics(settingsManager) + scope.resourceDiagnostics
    if let model, let unavailableSessionModel {
        let message = modelRestoreFallbackMessage(provider: unavailableSessionModel.provider,
                                                  modelID: unavailableSessionModel.modelId, fallback: model)
        modelFallbackMessage = message
        sessionDiagnostics.append(ResourceDiagnostic(type: "warning", message: message))
    } else {
        modelFallbackMessage = model == nil
            ? "No models available. Use /login or set an API key environment variable." : nil
    }

    let resolvedModel = model ?? getModel(provider: .openai, modelId: "gpt-4o-mini")

    var thinkingLevel = options.thinkingLevel
    if thinkingLevel == nil, hasExistingSession {
        thinkingLevel = ThinkingLevel(rawValue: existingSession.thinkingLevel) ?? .off
    }
    if thinkingLevel == nil, options.model == nil, !hasExistingSession,
       let scoped = scopedModels.first,
       scoped.model.provider == resolvedModel.provider, scoped.model.id == resolvedModel.id,
       scoped.isThinkingExplicit {
        thinkingLevel = scoped.thinkingLevel
    }
    if thinkingLevel == nil {
        thinkingLevel = settingsManager.getModelThinkingLevel(resolvedModel.provider, resolvedModel.id)
    }
    if thinkingLevel == nil {
        thinkingLevel = ThinkingLevel(rawValue: settingsManager.getDefaultThinkingLevel() ?? DEFAULT_THINKING_LEVEL.rawValue) ?? DEFAULT_THINKING_LEVEL
    }

    if !resolvedModel.reasoning {
        thinkingLevel = .off
    } else if let requested = thinkingLevel {
        let modelLevel = PiSwiftAI.ModelThinkingLevel(rawValue: requested.rawValue) ?? .off
        let clamped = PiSwiftAI.clampThinkingLevel(model: resolvedModel, requested: modelLevel)
        thinkingLevel = ThinkingLevel(rawValue: clamped.rawValue) ?? .off
    }

    let resolvedThinkingLevel = thinkingLevel ?? .off
    let agentBox = LockedState<Agent?>(nil)
    let sessionBox = LockedState<AgentSession?>(nil)
    let sendMessageHandlerBox = LockedState<HookSendMessageHandler>({ _, _ in })
    let subagentContext = SubagentToolContext()
    subagentContext.update(SubagentToolDependencies(
        cwd: cwd,
        agentDir: agentDir,
        modelRegistry: modelRegistry,
        settingsManager: settingsManager,
        defaultModel: resolvedModel,
        defaultThinkingLevel: resolvedThinkingLevel,
        bashOperations: options.bashOperations
    ))

    let loaderSkills = resolvedResourceLoader.getSkills().skills
    _ = options.skills ?? loaderSkills
    time("discoverSkills")

    let loaderContextFiles = resolvedResourceLoader.getAgentsFiles()
    _ = options.contextFiles ?? loaderContextFiles
    time("discoverContextFiles")

    let blockImages = settingsManager.getBlockImages()
    let toolsOptions = ToolsOptions(
        read: ReadToolOptions(
            autoResizeImages: settingsManager.getAutoResizeImages(),
            blockImages: blockImages,
            modelProvider: { agentBox.withLock { $0?.state.model } }
        ),
        bash: BashToolOptions(operations: options.bashOperations, sessionEnvironment: { [agentBox, sessionManager] in
            let current = agentBox.withLock { $0?.state }
            return makePiSessionEnvironment(
                sessionId: sessionManager.getSessionId(),
                sessionFile: sessionManager.getSessionFile(),
                provider: current?.model.provider,
                model: current?.model.id,
                reasoningLevel: current?.thinkingLevel.rawValue
            )
        })
    )
    let excludedToolNames = Set(options.excludeTools ?? [])
    let excludedTools = ToolNameMatcher(options.excludeTools ?? [])
    let allBuiltInToolsMap = createAllTools(cwd: cwd, options: toolsOptions, subagentContext: subagentContext)
    time("createCodingTools")

    let getCustomToolContext: @Sendable (String, CancellationToken?) -> CustomToolContext = { [sessionManager, modelRegistry, eventBus] toolCallId, signal in
        let agent = agentBox.withLock { $0 }
        let session = sessionBox.withLock { $0 }
        let sendMessageHandler = sendMessageHandlerBox.withLock { $0 }
        var context = CustomToolContext(
            sessionManager: sessionManager,
            modelRegistry: modelRegistry,
            model: agent?.state.model,
            isIdle: { session?.isIdle ?? false },
            hasPendingMessages: { (session?.pendingMessageCount ?? 0) > 0 },
            abort: { Task { await session?.abort() } },
            events: eventBus,
            sendMessage: { message, options in
                sendMessageHandler(message, options)
            },
            tools: session?.getCallableTools() ?? [],
            toolCallId: toolCallId,
            signal: signal,
            nestedToolExecute: { name, args, options in
                guard let session else {
                    let call = AgentToolCall(id: "\(toolCallId)/0", name: name, arguments: [:])
                    let result = AgentToolResult(
                        content: [.text(TextContent(text: "Nested tool calls are not available in this context"))],
                        details: AnyCodable([String: AnyCodable]()), isError: true
                    )
                    return AgentToolCallOutcome(toolCall: call, result: result, isError: true)
                }
                return await session.executeNestedTool(callerId: toolCallId, name: name, args: args,
                                                       options: options)
            },
            clientIdentityProvider: clientIdentityProvider
        )
        context.liveTools = { session?.getCallableTools() ?? [] }
        context.mcpUnshortenedName = { session?.mcpUnshortenedName(for: $0) }
        return context
    }
    let wrappedCustomTools = wrapCustomTools(customToolsResult.tools, contextFactory: getCustomToolContext)
        .filter { !excludedTools.matches($0.name) }

    // Tools registered by extensions via `pi.registerTool(_:)`. Wrapped through the same
    // CustomTool→AgentTool bridge as settings-defined custom tools.
    let extensionToolDefinitions = hookRunner.getExtensionToolDefinitions()
    let wrappedExtensionTools = wrapCustomTools(extensionToolDefinitions, contextFactory: getCustomToolContext)
        .filter { !excludedTools.matches($0.name) }

    // The registration registry already applied the collision policy to these tools.
    var toolOwnerPaths = Dictionary(uniqueKeysWithValues: allBuiltInToolsMap.keys.map {
        ($0.rawValue, BUILTIN_PATH_PREFIX + $0.rawValue)
    })
    for loaded in customToolsResult.tools + extensionToolDefinitions {
        toolOwnerPaths[loaded.tool.name] = loaded.path
    }
    var toolRegistry: [String: AgentTool] = [:]
    for (name, tool) in allBuiltInToolsMap {
        toolRegistry[name.rawValue] = tool
    }
    for tool in wrappedCustomTools + wrappedExtensionTools {
        toolRegistry[tool.name] = tool
    }
    let allToolDefinitions = Dictionary(
        (customToolsResult.tools + extensionToolDefinitions).map { ($0.tool.name, $0.tool) },
        uniquingKeysWith: { _, newer in newer }
    )
    let builtinNames = Set(ToolName.allCases.map(\.rawValue))
    let registryOrder = ToolName.allCases.map(\.rawValue) + (wrappedCustomTools + wrappedExtensionTools).map(\.name)
    let selection = selectInitialTools(
        registeredTools: registryOrder.compactMap { name in
            guard toolRegistry[name] != nil else { return nil }
            let definition = allToolDefinitions[name]
            return InitialToolRegistration(name: name, isBuiltin: builtinNames.contains(name) && definition == nil,
                exposure: definition?.exposure ?? .direct, defaultActive: definition?.defaultActive ?? true)
        },
        toolNames: options.toolNames,
        excludeTools: options.excludeTools ?? [],
        noTools: options.noTools,
        defaultToolNames: settingsManager.getDefaultTools() ??
            createCodingTools(cwd: cwd, options: toolsOptions, subagentContext: subagentContext).map(\.name)
    )
    let registeredNames = Set(selection.registeredToolNames)
    toolRegistry = toolRegistry.filter { registeredNames.contains($0.key) }
    let toolDefinitions = allToolDefinitions.filter { registeredNames.contains($0.key) }
    let toolRegistryOrder = selection.registeredToolNames
    let allTools = selection.activeToolNames.compactMap { toolRegistry[$0] }
    time("combineTools")

    let makeSystemPromptOptions: @Sendable ([String]) -> BuildSystemPromptOptions = { toolNames in
        let validToolNames = toolNames.compactMap { ToolName(rawValue: $0) }
        let loaderSystemPrompt = resolvedResourceLoader.getSystemPrompt()
        let loaderAppend = resolvedResourceLoader.getAppendSystemPrompt()
        let appendSystemPrompt = loaderAppend.isEmpty ? nil : loaderAppend.joined(separator: "\n\n")
        let activeSkills = options.skills ?? resolvedResourceLoader.getSkills().skills
        let activeContextFiles = options.contextFiles ?? resolvedResourceLoader.getAgentsFiles()
        let overridePrompt: String?
        if case .text(let text) = options.systemPrompt { overridePrompt = text }
        else { overridePrompt = loaderSystemPrompt }
        return BuildSystemPromptOptions(
            customPrompt: overridePrompt,
            selectedTools: validToolNames,
            appendSystemPrompt: appendSystemPrompt,
            cwd: cwd,
            agentDir: agentDir,
            contextFiles: activeContextFiles,
            skills: activeSkills
        )
    }

    let rebuildSystemPrompt: @Sendable ([String]) -> String = { toolNames in
        let promptOptions = makeSystemPromptOptions(toolNames)
        // SDK options have no custom sections, so section validation cannot fail.
        let defaultPrompt = try! buildSystemPrompt(promptOptions)
        if let systemPromptInput = options.systemPrompt {
            switch systemPromptInput {
            case .text(let text):
                var customOptions = promptOptions
                customOptions.customPrompt = text
                return try! buildSystemPrompt(customOptions)
            case .builder(let builder):
                return builder(defaultPrompt)
            }
        }
        return defaultPrompt
    }

    let initialActiveToolNames = allTools.map { $0.name }
    let systemPrompt = rebuildSystemPrompt(initialActiveToolNames)
    time("buildSystemPrompt")

    let slashCommands = options.slashCommands ?? discoverSlashCommands(cwd: cwd, agentDir: agentDir)
    time("discoverSlashCommands")
    let loaderPrompts = resolvedResourceLoader.getPrompts().prompts
    let promptTemplates = options.promptTemplates ?? loaderPrompts
    time("discoverPromptTemplates")

    let transformContext: (@Sendable ([AgentMessage], CancellationToken?) async throws -> [AgentMessage])? = { [hookRunner] messages, signal in
        await hookRunner.emitContext(messages, signal: signal)
    }

    let convertToLlmWithBlockImages: @Sendable ([AgentMessage]) -> [Message] = { messages in
        let converted = convertToLlm(messages)
        guard blockImages else { return converted }
        let filtered = filterImagesFromMessages(converted)
        if filtered.filtered > 0 {
            if let data = "[blockImages] Defense-in-depth: filtered \(filtered.filtered) image(s) at convertToLlm layer\n".data(using: .utf8) {
                FileHandle.standardError.write(data)
            }
        }
        return filtered.messages
    }

    // Wire agent-level beforeToolCall/afterToolCall from hook runner (extensions + hooks).
    // The closures are always installed; they cheaply gate on `hasHandlers(...)` at call
    // time so a `/reload` that introduces new tool_call hooks Just Works.
    let beforeToolCallHook: BeforeToolCallFn? = makeHookRunnerBeforeToolCallHook(hookRunner)
    let afterToolCallHook: AfterToolCallFn? = makeHookRunnerAfterToolCallHook(hookRunner)

    // Wire onPayload to emit BeforeProviderRequestEvent to extensions.
    let onPayloadHook: OnPayloadFn? = { [hookRunner] snapshot in
        guard hookRunner.hasHandlers("before_provider_request") else { return nil }
        guard let payload = await hookRunner.emitBeforeProviderRequest(snapshot.json) else { return nil }
        return PayloadSnapshot(json: payload)
    }

    // v0.68.0: wire onResponse to emit AfterProviderResponseEvent so extensions can
    // inspect provider HTTP status / headers immediately after the response arrives
    // and before the stream is consumed.
    let onResponseHook: ResponseHandler? = { [hookRunner] snapshot in
        guard hookRunner.hasHandlers("after_provider_response") else { return }
        let event = AfterProviderResponseEvent(status: snapshot.statusCode, headers: snapshot.headers)
        Task {
            _ = await hookRunner.emit(event)
        }
    }

    let onProviderStreamEvent: ProviderStreamEventHandler? = { [hookRunner] data, model in
        guard hookRunner.hasHandlers("provider_stream_event") else { return }
        _ = await hookRunner.emit(ProviderStreamEvent(
            provider: model.provider, api: model.api, model: model.id, data: data
        ))
    }

    let streamWithSDKOptions: StreamFn = { model, context, options in
        var request = options
        let summary = SummarizationRequestContext.current
        if summary?.headersPrepared != true {
            let requestIdentity: ClientIdentity?
            if let summary {
                requestIdentity = summary.identity
            } else if options.sessionId == sessionManager.getSessionId(),
                      options.identity == mergeClientIdentity(ClientIdentity(attribution: .value(PI_ATTRIBUTION)), agentBox.withLock({ $0?.identity })) {
                // The loop adds pi attribution. Use its actual configured identity
                // so that this automatic default cannot override telemetry opt-out.
                requestIdentity = agentBox.withLock { $0?.identity }
            } else {
                requestIdentity = options.identity
            }
            request.identity = mergeClientIdentity(clientIdentityProvider(), requestIdentity)
        }
        // Normal loop headers have already passed through getModelAuth.
        // A standalone summary callback reaches this boundary on each attempt.
        if summary != nil, summary?.headersPrepared != true {
            request.headers = mergeProviderHeaders(model.headers, request.headers)
            request.headers = openCodeSessionHeaders(model: model, sessionId: request.sessionId, headers: request.headers)
            if hookRunner.hasHandlers("before_provider_headers") {
                request.headers = await hookRunner.emitBeforeProviderHeaders(request.headers ?? [:])
            }
        }
        return try modelRegistry.streamSimpleWithPreparedHeaders(model: model, context: Context(messages: context.messages), options: request)
    }

    let providerRetrySettings = settingsManager.getProviderRetrySettings()
    let createdAgent = Agent(AgentOptions(
        initialState: AgentState(
            systemPrompt: systemPrompt,
            model: resolvedModel,
            thinkingLevel: thinkingLevel ?? .off,
            tools: allTools
        ),
        convertToLlm: { messages in
            convertToLlmWithBlockImages(messages)
        },
        transformContext: transformContext,
        steeringMode: AgentSteeringMode(rawValue: settingsManager.getSteeringMode()),
        followUpMode: AgentFollowUpMode(rawValue: settingsManager.getFollowUpMode()),
        sessionId: sessionManager.getSessionId(),
        transport: settingsManager.getTransport(),
        maxTokens: settingsManager.getMaxTokens(),
        thinkingBudgets: settingsManager.getThinkingBudgets(),
        maxRetryDelayMs: providerRetrySettings.maxRetryDelayMs,
        getApiKey: { provider in
            await modelRegistry.getApiKeyForProvider(provider)
        },
        getModelAuth: { model in
            let resolved = await modelRegistry.resolveModelRequest(model)
            let auth = resolved.auth
            var headers = mergeProviderHeaders(resolved.model.headers, auth.headers)
            headers = openCodeSessionHeaders(model: resolved.model, sessionId: sessionManager.getSessionId(), headers: headers)
            if hookRunner.hasHandlers("before_provider_headers") {
                headers = await hookRunner.emitBeforeProviderHeaders(headers ?? [:])
            }
            return AgentModelAuth(
                apiKey: auth.apiKey,
                headers: headers,
                baseUrl: auth.baseUrl,
                env: auth.env,
                error: auth.error
            )
        },
        onPayload: onPayloadHook,
        onResponse: onResponseHook,
        onProviderStreamEvent: onProviderStreamEvent,
        timeoutMs: providerRetrySettings.timeoutMs ?? settingsManager.getHttpIdleTimeoutMs(),
        websocketConnectTimeoutMs: settingsManager.getWebSocketConnectTimeoutMs(),
        maxRetries: providerRetrySettings.maxRetries,
        beforeToolCall: beforeToolCallHook,
        afterToolCall: afterToolCallHook
    ))
    time("createAgent")
    agentBox.withLock { $0 = createdAgent }

    let cacheWarmer = CacheWarmer(
        stream: { model, context, options in
            let resolved = await modelRegistry.resolveModelRequest(model, signal: options.signal, env: options.env)
            guard options.signal?.isCancelled != true else { throw CancellationError() }
            guard modelRegistry.acceptsRequestAuth(resolved.auth, provider: model.provider,
                                                  suppliedKey: options.apiKey, suppliedHeaders: options.headers) else {
                throw AgentSessionError.missingApiKey(provider: resolved.model.provider)
            }
            var request = options
            request.apiKey = request.apiKey ?? resolved.auth.apiKey
            request.env = mergeConfigEnvironment(resolved.auth.env, request.env)
            request.headers = mergeProviderHeaders(resolved.auth.headers, request.headers)
            // A replay inherits the current SDK policy, not the saved request identity.
            request.identity = clientIdentityProvider()
            request.headers = mergeProviderHeaders(resolved.model.headers, request.headers)
            request.headers = openCodeSessionHeaders(model: resolved.model, sessionId: request.sessionId, headers: request.headers)
            if hookRunner.hasHandlers("before_provider_headers") {
                request.headers = await hookRunner.emitBeforeProviderHeaders(request.headers ?? [:])
            }
            return try await modelRegistry.streamSimpleWithPreparedHeaders(model: resolved.model, context: context, options: request).result()
        },
        sessionManager: sessionManager,
        getMode: { settingsManager.getCacheWarmingMode() },
        decide: { event in
            guard hookRunner.hasHandlers(event.type) else { return event.action }
            return await hookRunner.emitCacheWarmingDecision(event)
        },
        onWarmed: { entry in
            sessionBox.withLock { $0 }?.emitCacheWarmed(entry)
        }
    )
    createdAgent.streamFn = { model, context, options in
        if options.sessionId == sessionManager.getSessionId() {
            let originalMessages = agentBox.withLock { $0?.state.messages ?? [] }
                .map { encodeAgentMessageJSON($0).serialized() }
            let isCurrent: @Sendable () -> Bool = {
                guard let current = agentBox.withLock({ $0?.state }),
                      current.model.provider == model.provider,
                      current.model.id == model.id,
                      current.messages.count >= originalMessages.count else { return false }
                return zip(originalMessages, current.messages).allSatisfy { expected, message in
                    expected == encodeAgentMessageJSON(message).serialized()
                }
            }
            var warmOptions = options
            if model.provider == KnownProvider.googleAIUltra.rawValue, modelRegistry.authStorage.googleAIUltraClient != nil {
                // The replay resolves the current account token and runs the header hook again.
                warmOptions.headers = warmOptions.headers?.filter { $0.key.caseInsensitiveCompare("Authorization") != .orderedSame }
            }
            await cacheWarmer.start(
                CacheWarmRequest(model: model, context: Context(messages: context.messages), options: warmOptions),
                isCurrent: isCurrent
            )
        }
        return try await streamWithSDKOptions(model, context, options)
    }

    if hasExistingSession {
        createdAgent.messages = existingSession.messages
    } else {
        sessionManager.appendModelChange(resolvedModel.provider, resolvedModel.id)
        sessionManager.appendThinkingLevelChange((thinkingLevel ?? .off).rawValue)
    }

    let createdSession = AgentSession(config: AgentSessionConfig(
        agent: createdAgent,
        sessionManager: sessionManager,
        settingsManager: settingsManager,
        resourceLoader: resolvedResourceLoader,
        projectTrusted: projectTrusted,
        systemPromptOptions: makeSystemPromptOptions(initialActiveToolNames),
        scopedModels: scopedModels,
        fileCommands: slashCommands,
        promptTemplates: promptTemplates,
        hookRunner: hookRunner,
        customTools: customToolsResult.tools,
        modelRegistry: modelRegistry,
        cacheWarmer: cacheWarmer,
        skillsSettings: settingsManager.getSkillsSettings(),
        eventBus: eventBus,
        usesDefaultTools: selection.usesDefaultTools,
        defaultToolModifiers: selection.defaultToolModifiers ?? [],
        excludedToolNames: excludedToolNames,
        allowedToolNames: selection.allowedToolNames,
        toolRegistry: toolRegistry,
        toolRegistryOrder: toolRegistryOrder,
        toolDefinitions: toolDefinitions,
        toolOwnerPaths: toolOwnerPaths,
        toolNameCollisionPolicy: options.toolNameCollisionPolicy,
        rebuildSystemPrompt: rebuildSystemPrompt,
        reloadExtensionsHook: reloadExtensionsHook,
        wrapExtensionTools: { tools in
            let definitions = tools.map { tool in
                LoadedCustomTool(path: "<extension>", resolvedPath: "<extension>", tool: tool)
            }
            let wrapped = wrapCustomTools(definitions, contextFactory: getCustomToolContext)
                .filter { !excludedTools.matches($0.name) }
            return wrapped
        },
        bashOperations: options.bashOperations,
        clientIdentityProvider: clientIdentityProvider,
        diagnostics: extensionDiagnostics
    ))
    let readSettings: (@Sendable () async -> SettingsManager)?
    if options.settingsManager == nil {
        readSettings = {
            await settingsManager.flush()
            return SettingsManager.create(sessionManager.getCwd(), agentDir, projectTrusted: projectTrusted)
        }
    } else {
        readSettings = nil
    }
    createdSession.configureReplacementDiagnostics(
        sessionDiagnostics,
        resolvesModelScope: resolvesModelScope,
        modelPatterns: options.modelPatterns,
        readSettings: readSettings
    )
    time("createAgentSession")
    sessionBox.withLock { $0 = createdSession }
    let sendMessageHandler: HookSendMessageHandler = { [weak createdSession] message, options in
        guard let session = createdSession else { return }
        session.enqueueHookMessage(message, options: options)
    }
    customToolsResult.setSendMessageHandler(sendMessageHandler)
    sendMessageHandlerBox.withLock { $0 = sendMessageHandler }

    return CreateAgentSessionResult(session: createdSession, customToolsResult: customToolsResult,
        modelFallbackMessage: modelFallbackMessage, diagnostics: createdSession.creationDiagnostics)
}
