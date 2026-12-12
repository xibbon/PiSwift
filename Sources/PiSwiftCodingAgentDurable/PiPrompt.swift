import PiSwiftCodingAgent
import PiSwiftDurable
import PiSwiftAI
import Synchronization

private let piPromptKeys = ["preamble", "tools", "rules", "docs", "project_context", "skills", "model", "cwd"]
private let piPromptContributions = [
    "read": readToolSystemPromptContribution,
    "bash": bashToolSystemPromptContribution,
    "edit": editToolSystemPromptContribution,
    "write": writeToolSystemPromptContribution,
]

@usableFromInline
internal func builtinPiPromptModelName(_ model: ModelRef) -> String? {
    PiSwiftAI.getModel(provider: model.provider, modelId: model.modelId)?.name
}

/// Creates pi's prompt sections for the selected tools, model, and working directory.
/// Context files and skills load once per directory. The build cache holds 128 entries.
/// The default `modelName` uses the built-in catalog. A nil result uses the model ID.
public func createPiPrompt(settingsManager: SettingsManager, fallbackCwd: String,
                           modelName: @escaping @Sendable (ModelRef) -> String? = builtinPiPromptModelName) -> PiSwiftDurable.Extension {
    piPromptExtension(cache: PiPromptCache(settings: settingsManager, fallbackCwd: fallbackCwd, modelName: modelName))
}

internal func createPiPrompt(settingsManager: SettingsManager, fallbackCwd: String,
                             agentDirectory: String,
                             modelName: @escaping @Sendable (ModelRef) -> String? = builtinPiPromptModelName) -> PiSwiftDurable.Extension {
    let cache = PiPromptCache(settings: settingsManager, fallbackCwd: fallbackCwd,
                              agentDirectory: { agentDirectory }, modelName: modelName)
    return piPromptExtension(cache: cache)
}

private func piPromptExtension(cache: PiPromptCache) -> PiSwiftDurable.Extension {
    return defineExtension(PiSwiftDurable.Extension(name: "pi-prompt", sections: piPromptKeys.map { key in
        section(key, tag: false) { input, _ in try cache.build(input)[key] }
    }))
}

/// A bounded cache replaces the upstream cache based on request object identity.
internal final class PiPromptCache: Sendable {
    internal static let buildLimit = 128

    private struct Key: Hashable, Sendable {
        let cwd: String
        let selectedNames: [String]
        let model: ModelKey?

        static func == (lhs: Key, rhs: Key) -> Bool {
            lhs.cwd.utf16.elementsEqual(rhs.cwd.utf16)
                && lhs.selectedNames.count == rhs.selectedNames.count
                && zip(lhs.selectedNames, rhs.selectedNames).allSatisfy { pair in
                    pair.0.utf16.elementsEqual(pair.1.utf16)
                }
                && lhs.model == rhs.model
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(Array(cwd.utf16))
            hasher.combine(selectedNames.map { Array($0.utf16) })
            hasher.combine(model)
        }
    }
    private struct ModelKey: Hashable, Sendable {
        let provider: [UInt16]
        let id: [UInt16]
        let name: [UInt16]

        init(_ model: SystemPromptModel) {
            provider = Array(model.provider.utf16)
            id = Array(model.id.utf16)
            name = Array(model.name.utf16)
        }
    }
    private struct Resources: Sendable {
        let contextFiles: [ContextFile]
        let skills: [Skill]
    }
    private struct State: Sendable {
        var resources: [[UInt16]: Resources] = [:]
        var builds: [Key: SystemPromptSections] = [:]
        var order: [Key] = []
    }

    private let settings: SettingsManager
    private let fallbackCwd: String
    private let agentDirectory: @Sendable () -> String
    private let modelName: @Sendable (ModelRef) -> String?
    private let buildSections: @Sendable (BuildSystemPromptOptions) throws -> SystemPromptSections
    private let state = Mutex(State())

    internal init(settings: SettingsManager, fallbackCwd: String,
                  agentDirectory: @escaping @Sendable () -> String = { getAgentDir() },
                  modelName: @escaping @Sendable (ModelRef) -> String? = builtinPiPromptModelName,
                  buildSections: @escaping @Sendable (BuildSystemPromptOptions) throws -> SystemPromptSections = {
                      try buildSystemPromptSections($0)
                  }) {
        self.settings = settings
        self.fallbackCwd = fallbackCwd
        self.agentDirectory = agentDirectory
        self.modelName = modelName
        self.buildSections = buildSections
    }

    internal func build(_ input: PromptInput) throws -> SystemPromptSections {
        let model = input.agent.model.map { ref in
            SystemPromptModel(id: ref.modelId, name: modelName(ref) ?? ref.modelId, provider: ref.provider)
        }
        let key = Key(cwd: input.env?.cwd ?? input.agent.cwd ?? fallbackCwd,
                      selectedNames: input.agent.tools.map(\.name), model: model.map(ModelKey.init))
        return try state.withLock { state in
            if let found = state.builds[key] { return found }
            let directoryKey = Array(key.cwd.utf16)
            let resources: Resources
            if let found = state.resources[directoryKey] {
                resources = found
            } else {
                let agentDir = agentDirectory()
                resources = Resources(
                    contextFiles: loadProjectContextFiles(.init(cwd: key.cwd, agentDir: agentDir)),
                    skills: loadSkills(cwd: key.cwd, agentDir: agentDir,
                                       skillPaths: settings.getSkillPaths(), includeDefaults: true).skills
                )
                state.resources[directoryKey] = resources
            }
            var snippets: [String: String] = [:]
            var guidelines: [String: [String]] = [:]
            for name in key.selectedNames {
                guard let contribution = piPromptContributions[name] else { continue }
                snippets[name] = contribution.snippet
                guidelines[name] = contribution.guidelines
            }
            let sections = try buildSections(BuildSystemPromptOptions(
                selectedToolNames: key.selectedNames, cwd: key.cwd,
                contextFiles: resources.contextFiles, skills: resources.skills,
                toolSnippets: snippets, toolGuidelines: guidelines, model: model
            ))
            if state.order.count == Self.buildLimit {
                state.builds.removeValue(forKey: state.order.removeFirst())
            }
            state.order.append(key)
            state.builds[key] = sections
            return sections
        }
    }
}
