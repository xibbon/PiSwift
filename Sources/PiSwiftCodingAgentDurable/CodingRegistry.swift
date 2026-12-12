import PiSwiftCodingAgent
import PiSwiftDurable
import PiSwiftDurableJSC

/// A deferred tool setting names a tool that the host did not register.
public enum CodingRegistryError: Error, Sendable, Equatable, CustomStringConvertible {
    case unknownDeferredTool(String)

    public var description: String {
        switch self {
        case .unknownDeferredTool(let name): "Unknown durable deferred tool: \(name)"
        }
    }
}

/// Creates a registry with coding tools, code mode, and pi's prompt sections.
/// Supply a sandbox to own its lifetime. Close the Harness before the sandbox.
/// Unknown deferred names are reported once per registry through `onReport`.
public func createCodingRegistry(settingsManager: SettingsManager, cwd: String,
                                 sandbox: JSCCodemodeSandbox = JSCCodemodeSandbox(),
                                 modelName: @escaping @Sendable (ModelRef) -> String? = builtinPiPromptModelName,
                                 onReport: @Sendable (any Error, ReportInfo) -> Void = { _, _ in }) throws -> Registry {
    try codingRegistry(settingsManager: settingsManager, sandbox: sandbox, onReport: onReport,
        prompt: createPiPrompt(settingsManager: settingsManager, fallbackCwd: cwd, modelName: modelName), fitToolImages: false)
}

internal func createCodingRegistry(settingsManager: SettingsManager, cwd: String,
                                   agentDirectory: String,
                                   sandbox: JSCCodemodeSandbox = JSCCodemodeSandbox(),
                                   modelName: @escaping @Sendable (ModelRef) -> String? = builtinPiPromptModelName,
                                   onReport: @Sendable (any Error, ReportInfo) -> Void = { _, _ in }) throws -> Registry {
    try codingRegistry(settingsManager: settingsManager, sandbox: sandbox, onReport: onReport,
        prompt: createPiPrompt(settingsManager: settingsManager, fallbackCwd: cwd,
                               agentDirectory: agentDirectory, modelName: modelName),
        additional: [try subagentExtension()], fitToolImages: true)
}

private func codingRegistry(settingsManager: SettingsManager, sandbox: JSCCodemodeSandbox,
                            onReport: @Sendable (any Error, ReportInfo) -> Void,
                            prompt: Extension, additional: [Extension] = [],
                            fitToolImages: Bool) throws -> Registry {
    let registry = createRegistry()
    let images = NativeImageProcessor()
    var extensions = [try createCodingTools(images: images), prompt,
                      try createCodemodeExtension(options: .init(sandbox: sandbox, models: true))] + additional
    if fitToolImages { extensions.append(createFitImagesExtension(processor: images)) }
    let deferred = settingsManager.getDurableDeferredTools()
    if !deferred.isEmpty { extensions.append(try createToolSearchExtension()) }
    let requested = Set(deferred.map { Array($0.utf16) })
    let registered = Set(extensions.flatMap(\.tools).map { Array($0.name.utf16) })
    var reported = Set<[UInt16]>()
    for name in deferred where !registered.contains(Array(name.utf16)) {
        if reported.insert(Array(name.utf16)).inserted { onReport(CodingRegistryError.unknownDeferredTool(name), .extensionError(extension: "coding-agent")) }
    }
    for var item in extensions {
        for index in item.tools.indices where requested.contains(Array(item.tools[index].name.utf16)) {
            item.tools[index].deferred = true
        }
        try registry.install(item)
    }
    return registry
}

/// Creates a registry with a callback that accepts only the error.
public func createCodingRegistry(settingsManager: SettingsManager, cwd: String,
                                 sandbox: JSCCodemodeSandbox = JSCCodemodeSandbox(),
                                 modelName: @escaping @Sendable (ModelRef) -> String? = builtinPiPromptModelName,
                                 onReport: @escaping @Sendable (any Error) -> Void) throws -> Registry {
    try createCodingRegistry(settingsManager: settingsManager, cwd: cwd, sandbox: sandbox, modelName: modelName,
                             onReport: { error, _ in onReport(error) })
}

internal func createCodingRegistry(settingsManager: SettingsManager, cwd: String,
                                   agentDirectory: String,
                                   sandbox: JSCCodemodeSandbox = JSCCodemodeSandbox(),
                                   modelName: @escaping @Sendable (ModelRef) -> String? = builtinPiPromptModelName,
                                   onReport: @escaping @Sendable (any Error) -> Void) throws -> Registry {
    try createCodingRegistry(settingsManager: settingsManager, cwd: cwd, agentDirectory: agentDirectory,
                             sandbox: sandbox, modelName: modelName, onReport: { error, _ in onReport(error) })
}
