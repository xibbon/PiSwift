import Foundation
import PiSwiftAI
#if canImport(CryptoKit)
import CryptoKit
#endif

public enum MissingSourceAction: String, Sendable {
    case install
    case skip
    case error
}

public struct ProgressEvent: Sendable {
    public var type: String
    public var action: String
    public var source: String
    public var message: String?

    public init(type: String, action: String, source: String, message: String? = nil) {
        self.type = type
        self.action = action
        self.source = source
        self.message = message
    }
}

public typealias ProgressCallback = @Sendable (ProgressEvent) -> Void

/// Where package command output goes. The default keeps the existing process path.
public enum PackageCommandOutput: String, Sendable {
    case inherit
    case capture
}

public struct PackageInstallFailure: Sendable, Hashable {
    public let source: String
    public let scope: String
    public let message: String

    public init(source: String, scope: String, message: String) {
        self.source = source
        self.scope = scope
        self.message = message
    }
}

/// An installed package with an available update.
public struct PackageUpdate: Sendable, Hashable {
    public enum Kind: String, Sendable {
        case npm
        case git
    }

    public let source: String
    public let displayName: String
    public let type: Kind
    public let scope: String
}

public struct PackageUpdateSummary: Sendable {
    public let checked: Int
    public let updated: [String]
    public let skippedOffline: Bool
    public let attempted: Int
    public let warningCount: Int
    public let source: String?

    public var message: String {
        if skippedOffline { return "Skipped package updates (offline mode)" }
        if !updated.isEmpty {
            return "Updated \(updated.count) package\(updated.count == 1 ? "" : "s"):\n" +
                updated.map { "  \($0)" }.joined(separator: "\n")
        }
        if warningCount > 0 || checked == 0 {
            return source.map { "\($0) was not updated, see the warnings above" }
                ?? "No packages were updated, see the warnings above"
        }
        return source.map { "\($0) is already up to date" } ?? "Packages are already up to date"
    }
}

public struct PathMetadata: Sendable, Hashable {
    public var source: String
    public var scope: String
    public var origin: String
    public var baseDir: String?
    public var changelogPath: String?
    public var packageRoot: String?

    public init(source: String, scope: String, origin: String, baseDir: String? = nil, changelogPath: String? = nil, packageRoot: String? = nil) {
        self.source = source
        self.scope = scope
        self.origin = origin
        self.baseDir = baseDir
        self.changelogPath = changelogPath
        self.packageRoot = packageRoot
    }
}

/// v0.62.0: structured provenance attached to resources, commands, tools, skills, and prompt
/// templates. Visible in autocomplete, RPC discovery, and SDK introspection. Mirrors upstream
/// `SourceInfo` shape (`path` + `scope` + `source`).
///
/// In the Swift port this is a typealias to `PathMetadata` plus a `path` field, since the
/// existing `PathMetadata` already carries the same fields. New code should construct
/// `SourceInfo(path:metadata:)` to match upstream usage.
public struct SourceInfo: Sendable, Hashable {
    public var path: String
    public var source: String
    public var scope: String
    public var origin: String?
    public var baseDir: String?
    public var changelogPath: String?
    public var packageRoot: String?

    public init(path: String, source: String, scope: String, origin: String? = nil, baseDir: String? = nil, changelogPath: String? = nil, packageRoot: String? = nil) {
        self.path = path
        self.source = source
        self.scope = scope
        self.origin = origin
        self.baseDir = baseDir
        self.changelogPath = changelogPath
        self.packageRoot = packageRoot
    }

    public init(path: String, metadata: PathMetadata) {
        self.path = path
        self.source = metadata.source
        self.scope = metadata.scope
        self.origin = metadata.origin
        self.baseDir = metadata.baseDir
        self.changelogPath = metadata.changelogPath
        self.packageRoot = metadata.packageRoot
    }
}

public let BUILTIN_PATH_PREFIX = "builtin:"

public func isSyntheticPath(_ path: String) -> Bool {
    path.hasPrefix(BUILTIN_PATH_PREFIX) || path.hasPrefix("<")
}

public func getSyntheticPathSource(_ path: String) -> String? {
    if path.hasPrefix(BUILTIN_PATH_PREFIX) { return "builtin" }
    if path.hasPrefix("<"), path.hasSuffix(">") {
        let name = path.dropFirst().dropLast().split(separator: ":", maxSplits: 1).first
        return name.map(String.init) ?? "temporary"
    }
    return nil
}

public struct ResolvedResource: Sendable, Hashable {
    public var path: String
    public var enabled: Bool
    public var metadata: PathMetadata

    public init(path: String, enabled: Bool, metadata: PathMetadata) {
        self.path = path
        self.enabled = enabled
        self.metadata = metadata
    }
}

public struct ResolvedPaths: Sendable {
    public var extensions: [ResolvedResource]
    public var skills: [ResolvedResource]
    public var prompts: [ResolvedResource]
    public var themes: [ResolvedResource]
    public var installFailures: [PackageInstallFailure]

    public init(
        extensions: [ResolvedResource] = [],
        skills: [ResolvedResource] = [],
        prompts: [ResolvedResource] = [],
        themes: [ResolvedResource] = [],
        installFailures: [PackageInstallFailure] = []
    ) {
        self.extensions = extensions
        self.skills = skills
        self.prompts = prompts
        self.themes = themes
        self.installFailures = installFailures
    }
}

public struct PackageFilter: Sendable, Hashable {
    public var autoload: Bool?
    public var extensions: [String]?
    public var skills: [String]?
    public var prompts: [String]?
    public var themes: [String]?

    public init(
        extensions: [String]? = nil,
        skills: [String]? = nil,
        prompts: [String]? = nil,
        themes: [String]? = nil
    ) {
        self.init(autoload: nil, extensions: extensions, skills: skills, prompts: prompts, themes: themes)
    }

    public init(
        autoload: Bool?,
        extensions: [String]? = nil,
        skills: [String]? = nil,
        prompts: [String]? = nil,
        themes: [String]? = nil
    ) {
        self.autoload = autoload
        self.extensions = extensions
        self.skills = skills
        self.prompts = prompts
        self.themes = themes
    }
}

public struct PackageFilterSource: Sendable, Hashable {
    public var source: String
    public var autoload: Bool?
    public var extensions: [String]?
    public var skills: [String]?
    public var prompts: [String]?
    public var themes: [String]?

    public init(
        source: String,
        extensions: [String]? = nil,
        skills: [String]? = nil,
        prompts: [String]? = nil,
        themes: [String]? = nil
    ) {
        self.init(source: source, autoload: nil, extensions: extensions, skills: skills, prompts: prompts, themes: themes)
    }

    public init(
        source: String,
        autoload: Bool?,
        extensions: [String]? = nil,
        skills: [String]? = nil,
        prompts: [String]? = nil,
        themes: [String]? = nil
    ) {
        self.source = source
        self.autoload = autoload
        self.extensions = extensions
        self.skills = skills
        self.prompts = prompts
        self.themes = themes
    }

    public var filter: PackageFilter {
        PackageFilter(autoload: autoload, extensions: extensions, skills: skills, prompts: prompts, themes: themes)
    }
}

public enum PackageSource: Sendable, Hashable {
    case simple(String)
    case filtered(PackageFilterSource)

    public var source: String {
        switch self {
        case .simple(let value):
            return value
        case .filtered(let value):
            return value.source
        }
    }

    public var filter: PackageFilter? {
        switch self {
        case .simple:
            return nil
        case .filtered(let value):
            return value.filter
        }
    }
}

public protocol PackageManager: Sendable {
    func resolve(onMissing: (@Sendable (String) async -> MissingSourceAction)?) async throws -> ResolvedPaths
    func resolveExtensionSources(
        _ sources: [String],
        options: PackageResolveOptions
    ) async throws -> ResolvedPaths
    func install(_ source: String, options: PackageResolveOptions) async throws
    func remove(_ source: String, options: PackageResolveOptions) async throws
    func update(_ source: String?) async throws
    func setProgressCallback(_ callback: ProgressCallback?)
    func getInstalledPath(_ source: String, scope: String) -> String?
}

public struct PackageResolveOptions: Sendable {
    public var local: Bool
    public var temporary: Bool
    public var offline: Bool

    public init(local: Bool = false, temporary: Bool = false, offline: Bool = false) {
        self.local = local
        self.temporary = temporary
        self.offline = offline
    }
}

public final class DefaultPackageManager: PackageManager {
    private let cwd: String
    private let agentDir: String
    private let settingsManager: SettingsManager
    private let projectTrusted: Bool
    private let offline: Bool
    private let builtinExtensions: [String]
    private let commandOutput: PackageCommandOutput
    private let commandEnvironment: [String: String]?
    private static let gitCredentialsHint = "git cannot ask for a password or passphrase while pi runs. Set up a git credential helper or an ssh agent, or install the package once from the shell with `pi install <source>`."
    private static let gitPromptFailure = try! NSRegularExpression(pattern: "terminal prompts disabled|could not read (Username|Password)|Permission denied \\(publickey|Host key verification failed|passphrase", options: .caseInsensitive)
    private static let npmRoots = LockedState<[NpmRootCommand: NpmRootLookup]>([:])
    private let testNpmRoots = LockedState<[NpmRootCommand: NpmRootLookup]>([:])
    private struct State: Sendable {
        var progressCallback: ProgressCallback?
    }
    private let state = LockedState(State())
    private let commandRunnerOverride = LockedState<(@Sendable (String, [String], String) async throws -> ExecResult)?>(nil)

    private var progressCallback: ProgressCallback? {
        get { state.withLock { $0.progressCallback } }
        set { state.withLock { $0.progressCallback = newValue } }
    }

    public init(cwd: String, agentDir: String, settingsManager: SettingsManager, projectTrusted: Bool = true, offline: Bool = false,
                builtinExtensions: [String] = [], commandOutput: PackageCommandOutput = .inherit,
                commandEnvironment: [String: String]? = nil) {
        self.cwd = cwd
        self.agentDir = agentDir
        self.settingsManager = settingsManager
        self.projectTrusted = projectTrusted
        self.offline = offline
        self.builtinExtensions = builtinExtensions
        self.commandOutput = commandOutput
        self.commandEnvironment = commandEnvironment
    }

    public func setProgressCallback(_ callback: ProgressCallback?) {
        self.progressCallback = callback
    }

    func setCommandRunnerForTests(_ runner: (@Sendable (String, [String], String) async throws -> ExecResult)?) {
        testNpmRoots.withLock { $0.removeAll() }
        commandRunnerOverride.withLock { state in
            state = runner
        }
    }

    public func getInstalledPath(_ source: String, scope: String) -> String? {
        let parsed = parseSource(source)
        switch parsed {
        case .npm(let npm):
            let path = getNpmInstallPath(npm, scope: scope)
            return FileManager.default.fileExists(atPath: path) ? path : nil
        case .git(let git):
            let path = getGitInstallPath(git, scope: scope)
            return FileManager.default.fileExists(atPath: path) ? path : nil
        case .local(let local):
            let baseDir = getBaseDirForScope(scope)
            let path = resolvePathFromBase(local.path, baseDir: baseDir)
            return FileManager.default.fileExists(atPath: path) ? path : nil
        }
    }

    public func resolve(onMissing: (@Sendable (String) async -> MissingSourceAction)? = nil) async throws -> ResolvedPaths {
        let accumulator = ResourceAccumulator()
        let globalSettings = settingsManager.getGlobalSettings()
        let projectSettings = projectTrusted ? settingsManager.getProjectSettings() : Settings()

        var allPackages: [(PackageSource, String)] = []
        for pkg in projectSettings.packages ?? [] {
            allPackages.append((pkg, "project"))
        }
        for pkg in globalSettings.packages ?? [] {
            allPackages.append((pkg, "user"))
        }

        let packageSources = dedupePackages(allPackages)
        let installFailures = try await resolvePackageSources(packageSources, accumulator: accumulator, onMissing: onMissing, offline: offline)

        let globalBaseDir = agentDir
        let projectBaseDir = URL(fileURLWithPath: cwd).appendingPathComponent(CONFIG_DIR_NAME).path

        for resourceType in ResourceType.allCases {
            let globalEntries = globalSettings.paths(for: resourceType)
            let projectEntries = projectSettings.paths(for: resourceType)

            resolveLocalEntries(
                entries: globalEntries,
                resourceType: resourceType,
                accumulator: accumulator,
                metadata: PathMetadata(source: "local", scope: "user", origin: "top-level"),
                baseDir: globalBaseDir
            )
            resolveLocalEntries(
                entries: projectEntries,
                resourceType: resourceType,
                accumulator: accumulator,
                metadata: PathMetadata(source: "local", scope: "project", origin: "top-level"),
                baseDir: projectBaseDir
            )
        }

        addAutoDiscoveredResources(
            accumulator: accumulator,
            globalSettings: globalSettings,
            projectSettings: projectSettings,
            globalBaseDir: globalBaseDir,
            projectBaseDir: projectBaseDir
        )

        var resolved = accumulator.toResolvedPaths()
        resolved.installFailures = installFailures
        for name in builtinExtensions {
            let path = BUILTIN_PATH_PREFIX + name
            resolved.extensions.append(resolveBuiltinExtension(path: path,
                globalEntries: globalSettings.extensions ?? [], projectEntries: projectSettings.extensions ?? [],
                globalBaseDir: globalBaseDir, projectBaseDir: projectBaseDir))
        }
        return resolved
    }

    public func resolveExtensionSources(
        _ sources: [String],
        options: PackageResolveOptions = PackageResolveOptions()
    ) async throws -> ResolvedPaths {
        let accumulator = ResourceAccumulator()
        let scope = options.temporary ? "temporary" : (options.local ? "project" : "user")
        let packageSources = sources.filter { !$0.hasPrefix(BUILTIN_PATH_PREFIX) }.map { (PackageSource.simple($0), scope) }
        let installFailures = try await resolvePackageSources(packageSources, accumulator: accumulator, onMissing: nil, offline: offline || options.offline, localBaseDir: cwd)
        var resolved = accumulator.toResolvedPaths()
        resolved.installFailures = installFailures
        for path in sources where path.hasPrefix(BUILTIN_PATH_PREFIX) {
            resolved.extensions.append(ResolvedResource(path: path, enabled: true,
                metadata: PathMetadata(source: "builtin", scope: scope, origin: "top-level")))
        }
        return resolved
    }

    public func install(_ source: String, options: PackageResolveOptions = PackageResolveOptions()) async throws {
        let parsed = parseSource(source)
        let scope = options.local ? "project" : "user"
        try await withProgress(action: "install", source: source, message: "Installing \(source)...") {
            switch parsed {
            case .npm(let npm):
                guard !self.offline && !options.offline else {
                    throw PackageManagerError.unsupported(Self.offlineInstallMessage)
                }
                try await installNpm(npm, scope: scope, temporary: false)
            case .git(let git):
                guard !self.offline && !options.offline else {
                    throw PackageManagerError.unsupported(Self.offlineInstallMessage)
                }
                try await installGit(git, scope: scope)
            case .local(let local):
                let resolved = resolvePath(local.path)
                var isDir: ObjCBool = false
                if !FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir) {
                    throw PackageManagerError.unsupported("Path does not exist: \(resolved)")
                }
            }
        }
    }

    public func remove(_ source: String, options: PackageResolveOptions = PackageResolveOptions()) async throws {
        let parsed = parseSource(source)
        let scope = options.local ? "project" : "user"
        try await withProgress(action: "remove", source: source, message: "Removing \(source)...") {
            switch parsed {
            case .npm(let npm):
                try await uninstallNpm(npm, scope: scope)
            case .git(let git):
                try await removeGit(git, scope: scope)
            case .local:
                return
            }
        }
    }

    public func update(_ source: String?) async throws {
        guard !offline else { throw PackageManagerError.unsupported(Self.offlineUpdateMessage) }
        _ = try await updateWithResult(source)
    }

    /// Return the outcome that a CLI host can display after progress events.
    public func updateWithResult(_ source: String?) async throws -> PackageUpdateSummary {
        guard !offline else { return PackageUpdateSummary(checked: 0, updated: [], skippedOffline: true, attempted: 0, warningCount: 0, source: source) }
        let globalSettings = settingsManager.getGlobalSettings()
        let projectSettings = projectTrusted ? settingsManager.getProjectSettings() : Settings()

        let identity = source.flatMap { $0.isEmpty ? nil : getPackageIdentity($0) }
        let userSources = (globalSettings.packages ?? []).map { ($0, "user") }
        let projectSources = (projectSettings.packages ?? []).map { ($0, "project") }
        var matched = false
        var checked = 0
        var updated: [String] = []
        var npmResults: [(source: String, message: String)] = []
        var gitResults: [(source: String, message: String)] = []
        var attempted = 0
        var warningCount = 0

        for (pkg, scope) in userSources + projectSources {
            let sourceStr = pkg.source
            if let identity, getPackageIdentity(sourceStr, scope: scope) != identity { continue }
            matched = true
            if findAutoloadDeltaBase(pkg, scope: scope, sources: userSources) != nil { continue }

            let result = try await updateSource(source: sourceStr, scope: scope)
            checked += result.checked ? 1 : 0
            attempted += result.attempted ? 1 : 0
            warningCount += result.warned ? 1 : 0
            if let message = result.updated {
                if case .npm = parseSource(sourceStr) { npmResults.append((sourceStr, message)) }
                else { gitResults.append((sourceStr, message)) }
            }
        }
        if let source, !source.isEmpty, !matched {
            let input = source.trimmingCharacters(in: .whitespacesAndNewlines)
            let suggestion = (userSources + projectSources).first { entry in
                switch parseSource(entry.0.source) {
                case .npm(let npm): return input == npm.name || input == npm.spec
                case .git(let git):
                    let name = "\(git.host)/\(git.path)"
                    return input == name || git.ref.map { input == "\(name)@\($0)" } == true
                case .local: return false
                }
            }
            let hint = suggestion.map { ". Did you mean \($0.0.source)?" } ?? ""
            throw PackageManagerError.missing("No matching package found for \(source)\(hint)")
        }
        // v1.5.2 C-TB: 342514bdf, package-manager.ts:1259-1282.
        for entry in npmResults + gitResults {
            updated.append(entry.message)
            progressCallback?(ProgressEvent(type: "result", action: "update", source: entry.source, message: entry.message))
        }
        return PackageUpdateSummary(checked: checked, updated: updated, skippedOffline: false, attempted: attempted, warningCount: warningCount, source: source)
    }

    /// Check installed packages without changing their files or settings.
    public func checkForAvailableUpdates() async -> [PackageUpdate] {
        guard !offline else { return [] }
        let project = projectTrusted ? settingsManager.getProjectSettings().packages ?? [] : []
        let user = settingsManager.getGlobalSettings().packages ?? []
        let packages = dedupePackages(project.map { ($0, "project") } + user.map { ($0, "user") })
        let candidates = packages.filter { pkg, scope in
            scope != "temporary" && findAutoloadDeltaBase(pkg, scope: scope, sources: packages) == nil
        }

        return await withTaskGroup(of: (Int, PackageUpdate?).self) { group in
            var updates = [PackageUpdate?](repeating: nil, count: candidates.count)
            for (index, candidate) in candidates.enumerated() {
                if index >= 4, let (finished, update) = await group.next() {
                    updates[finished] = update
                }
                group.addTask {
                    (index, await self.availableUpdate(source: candidate.0.source, scope: candidate.1))
                }
            }
            for await (index, update) in group { updates[index] = update }
            return updates.compactMap { $0 }
        }
    }

    private func availableUpdate(source: String, scope: String) async -> PackageUpdate? {
        switch parseSource(source) {
        case .npm(let npm):
            guard !npm.pinned else { return nil }
            let path = await installedNpmPath(npm, scope: scope)
            guard await npmHasAvailableUpdate(npm, installedPath: path) else { return nil }
            return PackageUpdate(source: source, displayName: npm.name, type: .npm, scope: scope)
        case .git(let git):
            let path = getGitInstallPath(git, scope: scope)
            guard !git.pinned, FileManager.default.fileExists(atPath: path),
                  await gitHasAvailableUpdate(at: path) else { return nil }
            return PackageUpdate(source: source, displayName: "\(git.host)/\(git.path)", type: .git, scope: scope)
        case .local:
            return nil
        }
    }

    private func gitHasAvailableUpdate(at path: String) async -> Bool {
        func query(_ args: [String]) async throws -> String {
            let result = try await runCommand("git", args, cwd: path, query: true)
            guard result.code == 0 else { throw PackageManagerError.commandFailed("git query failed") }
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func remoteHead(_ ref: String) async throws -> String? {
            let output = try await query(["ls-remote", "origin", ref])
            for line in output.split(whereSeparator: \.isNewline) {
                let parts = line.split(whereSeparator: \.isWhitespace)
                if parts.count == 2, parts[1] == Substring(ref), parts[0].count == 40,
                   parts[0].allSatisfy(\.isHexDigit) { return String(parts[0]) }
            }
            return nil
        }

        do {
            let local = try await query(["rev-parse", "HEAD"])
            guard !local.isEmpty else { return false }
            if let upstream = try? await query(["rev-parse", "--abbrev-ref", "@{upstream}"]),
               upstream.hasPrefix("origin/"), upstream.count > "origin/".count,
               let remote = try await remoteHead("refs/heads/" + upstream.dropFirst("origin/".count)) {
                return remote != local
            }
            guard let remote = try await remoteHead("HEAD") else { return false }
            return remote != local
        } catch {
            return false
        }
    }

    private func updateSource(source: String, scope: String) async throws -> (checked: Bool, updated: String?, attempted: Bool, warned: Bool) {
        let parsed = parseSource(source)
        switch parsed {
        case .npm(let npm):
            if npm.pinned { return (false, nil, false, false) }
            let installedPath = await installedNpmPath(npm, scope: scope)
            let installedBefore = getInstalledNpmVersion(installedPath: installedPath)
            var announcedVersion: String?
            if let installed = installedBefore {
                // A failed lookup preserves the existing explicit-update behavior.
                announcedVersion = try? await getLatestNpmVersion(packageSpec: npm.spec, range: npm.range)
                if let announcedVersion,
                   npmVersionNeedsUpdate(npm, installed: installed, target: announcedVersion) == false {
                    return (true, nil, false, false)
                }
            }
            try await withProgress(action: "update", source: source, message: "Updating \(source)...") {
                var latestSource = npm
                latestSource.spec = npm.updateSpec
                try await installNpm(latestSource, scope: scope, temporary: false)
            }
            let installedAfter = getInstalledNpmVersion(installedPath: await installedNpmPath(npm, scope: scope))
            if installedBefore == installedAfter {
                if let before = installedBefore, let target = announcedVersion {
                    progressCallback?(ProgressEvent(type: "progress", action: "update", source: source,
                        message: "\(source) is still \(before) (registry reports \(target)); npm registry metadata may be stale, try again in a few minutes"))
                }
                return (true, nil, true, installedBefore != nil && announcedVersion != nil)
            }
            let message = "\(source)\(scope == "project" ? " (project)" : "") \(installedBefore ?? "(none)") -> \(installedAfter ?? "(none)")"
            return (true, message, true, false)
        case .git(let git):
            let path = getGitInstallPath(git, scope: scope)
            let before = try? await runCommand("git", ["rev-parse", "HEAD"], cwd: path).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let gitWarning = LockedState(false)
            try await withProgress(action: "update", source: source, message: "Updating \(source)...") {
                let warned = try await updateGit(git, scope: scope)
                gitWarning.withLock { $0 = warned }
            }
            let after = try? await runCommand("git", ["rev-parse", "HEAD"], cwd: path).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard before != after else { return (true, nil, true, gitWarning.withLock { $0 }) }
            let message = "\(source)\(scope == "project" ? " (project)" : "") \(before.map { String($0.prefix(7)) } ?? "(none)") -> \(after.map { String($0.prefix(7)) } ?? "(none)")"
            return (true, message, true, gitWarning.withLock { $0 })
        case .local:
            return (false, nil, false, false)
        }
    }

    private func withProgress(action: String, source: String, message: String, operation: () async throws -> Void) async throws {
        progressCallback?(ProgressEvent(type: "start", action: action, source: source, message: message))
        do {
            try await operation()
            progressCallback?(ProgressEvent(type: "complete", action: action, source: source))
        } catch {
            progressCallback?(ProgressEvent(type: "error", action: action, source: source, message: error.localizedDescription))
            throw error
        }
    }

    private func resolvePackageSources(
        _ sources: [(PackageSource, String)],
        accumulator: ResourceAccumulator,
        onMissing: (@Sendable (String) async -> MissingSourceAction)?,
        offline: Bool,
        localBaseDir: String? = nil
    ) async throws -> [PackageInstallFailure] {
        var installFailures: [PackageInstallFailure] = []
        var deltaBaseSources: Set<String> = []
        for (pkg, configuredScope) in sources {
            let base = findAutoloadDeltaBase(pkg, scope: configuredScope, sources: sources)
            if let base { deltaBaseSources.insert(base.source) }
            let sourceStr = base?.source ?? pkg.source
            let scope = base?.scope ?? configuredScope
            let filter = pkg.filter
            let parsed = parseSource(sourceStr)
            var metadata = PathMetadata(source: pkg.source, scope: configuredScope, origin: "package")

            if case .local(let local) = parsed {
                let baseDir = localBaseDir ?? getBaseDirForScope(scope)
                var path = resolvePathFromBase(local.path, baseDir: baseDir)
                // Older user settings can contain a bare name relative to the working directory.
                if projectTrusted, localBaseDir == nil, configuredScope == "user", case .simple = pkg,
                   !deltaBaseSources.contains(sourceStr), !isLocalPathLike(local.path), !local.path.contains("/"),
                   !FileManager.default.fileExists(atPath: path) {
                    path = resolvePath(local.path)
                }
                resolveLocalExtensionSource(path, accumulator: accumulator, filter: filter, metadata: &metadata)
                continue
            }

            let installMissing: () async throws -> Bool = {
                if offline {
                    return false
                }
                if let onMissing {
                    let action = await onMissing(sourceStr)
                    switch action {
                    case .skip:
                        return false
                    case .error:
                        throw PackageManagerError.missing("Missing source: \(sourceStr)")
                    case .install:
                        break
                    }
                }
                do {
                    try await self.withProgress(action: "install", source: sourceStr, message: "Installing \(sourceStr)...") {
                        try await self.installParsedSource(parsed, scope: scope)
                    }
                    return true
                } catch {
                    installFailures.append(PackageInstallFailure(source: sourceStr, scope: scope, message: error.localizedDescription))
                    return false
                }
            }

            switch parsed {
            case .npm(let npm):
                var installedPath = await installedNpmPath(npm, scope: scope)
                let needsInstall = !installedNpmMatchesConfiguredVersion(npm, installedPath: installedPath)
                if !needsInstall && scope == "temporary" && !npm.pinned && !offline,
                   await npmHasAvailableUpdate(npm, installedPath: installedPath) {
                    var latestSource = npm
                    latestSource.spec = npm.updateSpec
                    // A failed refresh keeps the cached temporary extension.
                    try? await installNpm(latestSource, scope: scope, temporary: true)
                }
                if needsInstall {
                    let installed = try await installMissing()
                    if !installed { continue }
                    installedPath = await installedNpmPath(npm, scope: scope)
                }
                metadata.baseDir = installedPath
                _ = collectPackageResources(packageRoot: installedPath, accumulator: accumulator, filter: filter, metadata: metadata)
            case .git(let git):
                let installedPath = getGitInstallPath(git, scope: scope)
                if !FileManager.default.fileExists(atPath: installedPath) {
                    let installed = try await installMissing()
                    if !installed { continue }
                } else if scope == "temporary" && !offline {
                    await refreshTemporaryGitSource(git, source: sourceStr)
                }
                metadata.baseDir = installedPath
                _ = collectPackageResources(packageRoot: installedPath, accumulator: accumulator, filter: filter, metadata: metadata)
            case .local:
                break
            }
        }
        return installFailures
    }

    private func resolveLocalExtensionSource(
        _ resolved: String,
        accumulator: ResourceAccumulator,
        filter: PackageFilter?,
        metadata: inout PathMetadata
    ) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir) else { return }

        if !isDir.boolValue {
            metadata.baseDir = (resolved as NSString).deletingLastPathComponent
            accumulator.add(resourceType: .extensions, path: resolved, metadata: metadata, enabled: true)
            return
        }

        metadata.baseDir = resolved
        let hadResources = collectPackageResources(packageRoot: resolved, accumulator: accumulator, filter: filter, metadata: metadata)
        if !hadResources {
            accumulator.add(resourceType: .extensions, path: resolved, metadata: metadata, enabled: true)
        }
    }

    private func installParsedSource(_ parsed: ParsedSource, scope: String) async throws {
        switch parsed {
        case .npm(let npm):
            try await installNpm(npm, scope: scope, temporary: scope == "temporary")
        case .git(let git):
            try await installGit(git, scope: scope)
        case .local:
            return
        }
    }

    private static let offlineInstallMessage = "Offline mode is enabled; package install is unavailable"
    private static let offlineUpdateMessage = "Offline mode is enabled; package update is unavailable"

    private func installedNpmMatchesConfiguredVersion(_ source: NpmSource, installedPath: String) -> Bool {
        guard let installed = getInstalledNpmVersion(installedPath: installedPath) else { return false }
        guard let range = source.range else { return true }
        guard let version = NpmVersion(installed) else { return false }
        return range.matches(version)
    }

    private func npmHasAvailableUpdate(_ source: NpmSource, installedPath: String) async -> Bool {
        guard !offline, let installed = getInstalledNpmVersion(installedPath: installedPath),
              let latest = try? await getLatestNpmVersion(packageSpec: source.spec, range: source.range) else { return false }
        return npmVersionNeedsUpdate(source, installed: installed, target: latest) == true
    }

    private func npmVersionNeedsUpdate(_ source: NpmSource, installed: String, target: String) -> Bool? {
        if let range = source.range, NpmVersion(installed).map(range.matches) != true { return true }
        return packageVersionIsNewer(target, than: installed)
    }

    private func getInstalledNpmVersion(installedPath: String) -> String? {
        let packageJsonPath = URL(fileURLWithPath: installedPath).appendingPathComponent("package.json").path
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: packageJsonPath)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json["version"] as? String
    }

    private func getLatestNpmVersion(packageSpec: String, range: NpmVersionRange?) async throws -> String? {
        let (command, prefix) = resolvedNpmCommand()
        let result = try await runCommand(command, prefix + ["view", packageSpec, "version", "--json"], cwd: cwd, query: true)
        guard result.code == 0 else { return nil }
        let output = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let response = try? JSONSerialization.jsonObject(with: Data(output.utf8), options: [.fragmentsAllowed])
        let versions = (response as? [Any])?.compactMap { $0 as? String } ?? [response as? String ?? output]
        return versions.compactMap { value -> (text: String, version: NpmVersion)? in
            guard let version = NpmVersion(value), range?.matches(version) != false else { return nil }
            return (value, version)
        }.max { $0.version < $1.version }?.text
    }

    private func parseNpmSpec(_ spec: String) -> (name: String, version: String?) {
        if let atIndex = spec.lastIndex(of: "@"), atIndex != spec.startIndex {
            let name = String(spec[..<atIndex])
            let version = String(spec[spec.index(after: atIndex)...])
            if !name.isEmpty && !version.isEmpty {
                return (name, version)
            }
        }
        return (spec, nil)
    }

    /// v0.62.0: resolve the configured npm command (`["mise", "exec", "node@20", "--", "npm"]`,
    /// `["pnpm"]`, etc.) and split into `(executable, prefixArgs)`. Falls back to `("npm", [])`
    /// when settings.npmCommand is unset.
    private func resolvedNpmCommand() -> (executable: String, prefixArgs: [String]) {
        let command = projectTrusted ? settingsManager.getNpmCommand() : settingsManager.getGlobalSettings().npmCommand
        guard let cmd = command, let head = cmd.first else {
            return ("npm", [])
        }
        return (head, Array(cmd.dropFirst()))
    }

    func gitDependencyInstallArgs() throws -> [String] {
        let (executable, prefix) = resolvedNpmCommand()
        func name(_ value: String) -> String {
            let basename = URL(fileURLWithPath: value).lastPathComponent.lowercased()
            if basename.hasSuffix(".cmd") { return String(basename.dropLast(4)) }
            if basename.hasSuffix(".exe") { return String(basename.dropLast(4)) }
            return basename
        }
        let direct = name(executable)
        let supported = Set(["npm", "pnpm", "bun"])
        let manager: String
        if let separator = prefix.lastIndex(of: "--"), prefix.indices.contains(separator + 1) {
            manager = name(prefix[separator + 1])
        } else if supported.contains(direct) {
            manager = direct
        } else {
            let matches = Array(Set(prefix.map(name).filter(supported.contains))).sorted()
            if matches.count > 1 {
                throw PackageManagerError.unsupported("Ambiguous npmCommand package managers: \(matches.joined(separator: ", "))")
            }
            manager = matches.first ?? direct
        }
        switch manager {
        case "bun": return ["install", "--omit=dev", "--omit=peer"]
        case "pnpm": return ["install", "--prod", "--config.auto-install-peers=false", "--config.strict-peer-dependencies=false", "--config.strict-dep-builds=false"]
        case "npm": return ["install", "--omit=dev", "--legacy-peer-deps", "--no-audit", "--no-fund"]
        default: return ["install"]
        }
    }

    private func installNpm(_ source: NpmSource, scope: String, temporary: Bool) async throws {
        #if canImport(UIKit)
        throw PackageManagerError.unsupported("npm install not available")
        #else
        let (npmExe, npmPrefix) = resolvedNpmCommand()
        let npmFlags = URL(fileURLWithPath: npmPrefix.last ?? npmExe).lastPathComponent == "npm"
            ? ["--no-audit", "--no-fund"] : []
        if scope == "user", !temporary, await usesLegacyNpmInstall(source) {
            _ = try await runCommand(npmExe, npmPrefix + ["install", "-g", source.spec] + npmFlags, cwd: cwd)
            return
        }
        let installRoot = getNpmInstallRoot(scope: scope, temporary: temporary)
        try ensureNpmProject(installRoot)
        let realRoot = URL(fileURLWithPath: installRoot).resolvingSymlinksInPath().path
        _ = try await runCommand(npmExe, npmPrefix + ["install", source.spec, "--prefix", realRoot] + npmFlags, cwd: cwd)
        #endif
    }

    private func uninstallNpm(_ source: NpmSource, scope: String) async throws {
        #if canImport(UIKit)
        throw PackageManagerError.unsupported("npm uninstall not available")
        #else
        let (npmExe, npmPrefix) = resolvedNpmCommand()
        let npmFlags = URL(fileURLWithPath: npmPrefix.last ?? npmExe).lastPathComponent == "npm"
            ? ["--no-audit", "--no-fund"] : []
        if scope == "user", await usesLegacyNpmInstall(source) {
            _ = try await runCommand(npmExe, npmPrefix + ["uninstall", "-g", source.name] + npmFlags, cwd: cwd)
            return
        }
        let installRoot = getNpmInstallRoot(scope: scope, temporary: false)
        guard FileManager.default.fileExists(atPath: installRoot) else { return }
        let realRoot = URL(fileURLWithPath: installRoot).resolvingSymlinksInPath().path
        _ = try await runCommand(npmExe, npmPrefix + ["uninstall", source.name, "--prefix", realRoot] + npmFlags, cwd: cwd)
        #endif
    }

    private func installGit(_ source: GitSource, scope: String) async throws {
        #if canImport(UIKit)
        throw PackageManagerError.unsupported("git install not available")
        #else
        let targetDir = getGitInstallPath(source, scope: scope)
        if FileManager.default.fileExists(atPath: targetDir) {
            return
        }
        if let gitRoot = getGitInstallRoot(scope: scope) {
            try ensureGitIgnore(gitRoot)
        }
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: (targetDir as NSString).deletingLastPathComponent), withIntermediateDirectories: true)
        let cloneUrl: String
        if source.repo.hasPrefix("http") || source.repo.hasPrefix("git@") || source.repo.hasPrefix("ssh://") {
            cloneUrl = source.repo
        } else {
            cloneUrl = "https://\(source.repo)"
        }
        _ = try await runCommand("git", ["clone", cloneUrl, targetDir], cwd: cwd)
        if let ref = source.ref {
            _ = try await runCommand("git", ["checkout", ref], cwd: targetDir)
        }
        let packageJsonPath = URL(fileURLWithPath: targetDir).appendingPathComponent("package.json").path
        if FileManager.default.fileExists(atPath: packageJsonPath) {
            let (npmExe, npmPrefix) = resolvedNpmCommand()
            _ = try await runCommand(npmExe, npmPrefix + gitDependencyInstallArgs(), cwd: targetDir)
        }
        #endif
    }

    private func updateGit(_ source: GitSource, scope: String) async throws -> Bool {
        #if canImport(UIKit)
        throw PackageManagerError.unsupported("git update not available")
        #else
        let targetDir = getGitInstallPath(source, scope: scope)
        if !FileManager.default.fileExists(atPath: targetDir) {
            try await installGit(source, scope: scope)
            return false
        }
        let marker = URL(fileURLWithPath: (targetDir as NSString).deletingLastPathComponent)
            .appendingPathComponent(".\(URL(fileURLWithPath: targetDir).lastPathComponent).pi-update-incomplete")
        let localHead = try? await runCommand("git", ["rev-parse", "HEAD"], cwd: targetDir).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        var targetRef: String
        if let ref = source.ref {
            _ = try await runCommand("git", ["fetch", "origin", ref], cwd: targetDir)
            targetRef = "FETCH_HEAD"
        } else {
            _ = try await runCommand("git", ["fetch", "--prune", "origin"], cwd: targetDir)
            targetRef = "@{upstream}"
            if (try? await runCommand("git", ["rev-parse", targetRef], cwd: targetDir)) == nil {
                _ = try? await runCommand("git", ["remote", "set-head", "origin", "-a"], cwd: targetDir)
                targetRef = "origin/HEAD"
            }
        }
        let targetHead = try? await runCommand("git", ["rev-parse", targetRef], cwd: targetDir).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if let localHead, !localHead.isEmpty, localHead == targetHead {
            guard FileManager.default.fileExists(atPath: marker.path) else { return false }
        } else {
            // A failed reset leaves this marker so a later update can retry the cleanup.
            try Data().write(to: marker)
            _ = try await runCommand("git", ["reset", "--hard", targetRef], cwd: targetDir)
        }
        var cleaned = true
        do {
            _ = try await runCommand("git", ["clean", "-fdx"], cwd: targetDir)
        } catch {
            cleaned = false
            progressCallback?(ProgressEvent(type: "progress", action: "update", source: targetDir,
                message: "Could not remove all untracked files in \(targetDir) (\(error.localizedDescription)). Files may be in use by another pi session; close it and run the update again."))
        }
        let packageJsonPath = URL(fileURLWithPath: targetDir).appendingPathComponent("package.json").path
        if FileManager.default.fileExists(atPath: packageJsonPath) {
            let (npmExe, npmPrefix) = resolvedNpmCommand()
            _ = try await runCommand(npmExe, npmPrefix + gitDependencyInstallArgs(), cwd: targetDir)
        }
        if cleaned { try? FileManager.default.removeItem(at: marker) }
        return !cleaned
        #endif
    }

    private func refreshTemporaryGitSource(_ source: GitSource, source sourceStr: String) async {
        do {
            if let ref = source.ref,
               ref.range(of: "^[0-9a-fA-F]{7,64}$", options: .regularExpression) != nil {
                let path = getGitInstallPath(source, scope: "temporary")
                let head = try await runCommand("git", ["rev-parse", "HEAD"], cwd: path)
                    .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if head.lowercased().hasPrefix(ref.lowercased()) { return }
            }
            try await withProgress(action: "pull", source: sourceStr, message: "Refreshing \(sourceStr)...") {
                _ = try await self.updateGit(source, scope: "temporary")
            }
        } catch {
            // Keep cached temporary checkout if refresh fails.
        }
    }

    private func removeGit(_ source: GitSource, scope: String) async throws {
        let targetDir = getGitInstallPath(source, scope: scope)
        guard FileManager.default.fileExists(atPath: targetDir) else { return }
        try FileManager.default.removeItem(at: URL(fileURLWithPath: targetDir))
        pruneEmptyGitParents(targetDir: targetDir, installRoot: getGitInstallRoot(scope: scope))
    }

    private func pruneEmptyGitParents(targetDir: String, installRoot: String?) {
        guard let installRoot else { return }
        let resolvedRoot = URL(fileURLWithPath: installRoot).standardized.path
        var current = (targetDir as NSString).deletingLastPathComponent
        while current.hasPrefix(resolvedRoot), current != resolvedRoot {
            guard FileManager.default.fileExists(atPath: current) else {
                current = (current as NSString).deletingLastPathComponent
                continue
            }
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: current)) ?? []
            if !entries.isEmpty {
                break
            }
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: current))
            current = (current as NSString).deletingLastPathComponent
        }
    }

    private func ensureNpmProject(_ installRoot: String) throws {
        if !FileManager.default.fileExists(atPath: installRoot) {
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: installRoot), withIntermediateDirectories: true)
        }
        try ensureGitIgnore(installRoot)
        let packageJsonPath = URL(fileURLWithPath: installRoot).appendingPathComponent("package.json").path
        if !FileManager.default.fileExists(atPath: packageJsonPath) {
            let payload: [String: Any] = ["name": "pi-extensions", "private": true]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted])
            try data.write(to: URL(fileURLWithPath: packageJsonPath))
        }
    }

    private func ensureGitIgnore(_ dir: String) throws {
        if !FileManager.default.fileExists(atPath: dir) {
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: dir), withIntermediateDirectories: true)
        }
        let ignorePath = URL(fileURLWithPath: dir).appendingPathComponent(".gitignore").path
        if !FileManager.default.fileExists(atPath: ignorePath) {
            try "*\n!.gitignore\n".write(toFile: ignorePath, atomically: true, encoding: .utf8)
        }
    }

    private func getNpmInstallRoot(scope: String, temporary: Bool) -> String {
        if temporary {
            return getTemporaryDir(prefix: "npm", suffix: nil)
        }
        if scope == "project" {
            return URL(fileURLWithPath: cwd).appendingPathComponent(CONFIG_DIR_NAME).appendingPathComponent("npm").path
        }
        return URL(fileURLWithPath: agentDir).appendingPathComponent("npm").path
    }

    private func managedNpmPath(_ source: NpmSource, scope: String) -> String {
        let root = getNpmInstallRoot(scope: scope, temporary: scope == "temporary")
        return URL(fileURLWithPath: root).appendingPathComponent("node_modules").appendingPathComponent(source.name).path
    }

    private func usesLegacyNpmInstall(_ source: NpmSource) async -> Bool {
        await installedNpmPath(source, scope: "user") != managedNpmPath(source, scope: "user")
    }

    private func npmRootLookup() -> (NpmRootLookup, testCommand: NpmRootCommand?) {
        let (executable, prefix) = resolvedNpmCommand()
        let command = NpmRootCommand(executable: executable, arguments: prefix + ["root", "-g"],
                                     cwd: cwd, environment: queryCommandEnvironment())
        let usesTestRunner = commandRunnerOverride.withLock { $0 != nil }
        let cache = usesTestRunner ? testNpmRoots : Self.npmRoots
        return cache.withLock { roots in
            if let lookup = roots[command] { return (lookup, nil) }
            let lookup = NpmRootLookup()
            roots[command] = lookup
            if usesTestRunner { return (lookup, command) }
            DispatchQueue.global().async { lookup.finish(Self.runCommandSync(command)) }
            return (lookup, nil)
        }
    }

    private func legacyNpmPath(_ source: NpmSource, root: String?) -> String? {
        guard let root else { return nil }
        let path = URL(fileURLWithPath: root).appendingPathComponent(source.name).path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    private func getNpmInstallPath(_ source: NpmSource, scope: String) -> String {
        let managed = managedNpmPath(source, scope: scope)
        guard scope == "user", !FileManager.default.fileExists(atPath: managed) else { return managed }
        #if canImport(UIKit)
        let root = getNpmInstallRoot(scope: scope, temporary: false)
        #else
        let (lookup, testCommand) = npmRootLookup()
        if let testCommand { lookup.finish(Self.runCommandSync(testCommand)) }
        let root = lookup.waitForResult()
        #endif
        return legacyNpmPath(source, root: root) ?? managed
    }

    private func installedNpmPath(_ source: NpmSource, scope: String) async -> String {
        let managed = managedNpmPath(source, scope: scope)
        guard scope == "user", !FileManager.default.fileExists(atPath: managed) else { return managed }
        #if canImport(UIKit)
        return getNpmInstallPath(source, scope: scope)
        #else
        let (lookup, testCommand) = npmRootLookup()
        if let testCommand {
            let result = try? await runCommand(testCommand.executable, testCommand.arguments, cwd: cwd, query: true)
            lookup.finish(result?.code == 0 ? result?.stdout : nil)
        }
        let root = await lookup.result()
        return legacyNpmPath(source, root: root) ?? managed
        #endif
    }

    private func getGitInstallPath(_ source: GitSource, scope: String) -> String {
        if scope == "temporary" {
            return temporaryGitDirectory(host: source.host, path: source.path, ref: source.ref)
        }
        if scope == "project" {
            return URL(fileURLWithPath: cwd)
                .appendingPathComponent(CONFIG_DIR_NAME)
                .appendingPathComponent("git")
                .appendingPathComponent(source.host)
                .appendingPathComponent(source.path).path
        }
        return URL(fileURLWithPath: agentDir)
            .appendingPathComponent("git")
            .appendingPathComponent(source.host)
            .appendingPathComponent(source.path).path
    }

    func temporaryGitDirectory(host: String, path: String, ref: String?) -> String {
        getTemporaryDir(prefix: "git-\(host)", suffix: path, ref: ref)
    }

    private func getGitInstallRoot(scope: String) -> String? {
        if scope == "temporary" { return nil }
        if scope == "project" {
            return URL(fileURLWithPath: cwd).appendingPathComponent(CONFIG_DIR_NAME).appendingPathComponent("git").path
        }
        return URL(fileURLWithPath: agentDir).appendingPathComponent("git").path
    }

    private func getTemporaryDir(prefix: String, suffix: String?, ref: String? = nil) -> String {
        let base = "\(prefix)-\(suffix ?? "")\(ref.map { "@\($0)" } ?? "")"
        let hash = sha256(base).prefix(8)
        let tmp = NSTemporaryDirectory()
        if let suffix, !suffix.isEmpty {
            return URL(fileURLWithPath: tmp).appendingPathComponent("pi-extensions").appendingPathComponent(prefix).appendingPathComponent(String(hash)).appendingPathComponent(suffix).path
        }
        return URL(fileURLWithPath: tmp).appendingPathComponent("pi-extensions").appendingPathComponent(prefix).appendingPathComponent(String(hash)).path
    }

    private func resolvePath(_ input: String) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "~" {
            return canonicalize(getHomeDir())
        }
        if trimmed.hasPrefix("~/") {
            return canonicalize(URL(fileURLWithPath: getHomeDir()).appendingPathComponent(String(trimmed.dropFirst(2))).path)
        }
        if trimmed.hasPrefix("~") {
            return canonicalize(URL(fileURLWithPath: getHomeDir()).appendingPathComponent(String(trimmed.dropFirst())).path)
        }
        if trimmed.hasPrefix("/") {
            return canonicalize(URL(fileURLWithPath: trimmed).path)
        }
        if trimmed.count >= 3 {
            let chars = Array(trimmed)
            if chars[1] == ":", (chars[2] == "/" || chars[2] == "\\") {
                return canonicalize(URL(fileURLWithPath: trimmed).path)
            }
        }
        if trimmed.hasPrefix("\\\\") {
            return canonicalize(URL(fileURLWithPath: trimmed).path)
        }
        return canonicalize(URL(fileURLWithPath: cwd).appendingPathComponent(trimmed).path)
    }

    private func resolvePathFromBase(_ input: String, baseDir: String) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "~" {
            return canonicalize(getHomeDir())
        }
        if trimmed.hasPrefix("~/") {
            return canonicalize(URL(fileURLWithPath: getHomeDir()).appendingPathComponent(String(trimmed.dropFirst(2))).path)
        }
        if trimmed.hasPrefix("~") {
            return canonicalize(URL(fileURLWithPath: getHomeDir()).appendingPathComponent(String(trimmed.dropFirst())).path)
        }
        if trimmed.hasPrefix("/") {
            return canonicalize(URL(fileURLWithPath: trimmed).path)
        }
        if trimmed.count >= 3 {
            let chars = Array(trimmed)
            if chars[1] == ":", (chars[2] == "/" || chars[2] == "\\") {
                return canonicalize(URL(fileURLWithPath: trimmed).path)
            }
        }
        if trimmed.hasPrefix("\\\\") {
            return canonicalize(URL(fileURLWithPath: trimmed).path)
        }
        return canonicalize(URL(fileURLWithPath: baseDir).appendingPathComponent(trimmed).path)
    }

    private func canonicalize(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardized.path
    }

    private func collectPackageResources(
        packageRoot: String,
        accumulator: ResourceAccumulator,
        filter: PackageFilter?,
        metadata: PathMetadata
    ) -> Bool {
        var metadata = metadata
        let manifest = readPiManifest(packageRoot: packageRoot)
        metadata.changelogPath = resolvePackageChangelogPath(packageRoot: packageRoot, manifest: manifest)
        metadata.packageRoot = packageRoot
        if let filter {
            for resourceType in ResourceType.allCases {
                let patterns = filter.patterns(for: resourceType)
                if filter.autoload == false {
                    guard let patterns, !patterns.isEmpty else { continue }
                    let files = collectManifestFiles(packageRoot: packageRoot, resourceType: resourceType).allFiles
                    let overrides = applyAutoloadDisabledPatterns(allPaths: files, patterns: patterns, baseDir: packageRoot)
                    for (path, enabled) in overrides {
                        accumulator.add(resourceType: resourceType, path: path, metadata: metadata, enabled: enabled)
                    }
                } else if let patterns {
                    applyPackageFilter(packageRoot: packageRoot, userPatterns: patterns, resourceType: resourceType, accumulator: accumulator, metadata: metadata)
                } else {
                    collectDefaultResources(packageRoot: packageRoot, resourceType: resourceType, accumulator: accumulator, metadata: metadata)
                }
            }
            return true
        }

        if let manifest, manifest.hasResourceFields {
            for resourceType in ResourceType.allCases {
                let entries = manifest.entries(for: resourceType)
                addManifestEntries(entries: entries, root: packageRoot, resourceType: resourceType, accumulator: accumulator, metadata: metadata)
            }
            return true
        }

        var hasAnyDir = false
        for resourceType in ResourceType.allCases {
            let dir = URL(fileURLWithPath: packageRoot).appendingPathComponent(resourceType.rawValue).path
            if FileManager.default.fileExists(atPath: dir) {
                let files = collectResourceFiles(dir: dir, resourceType: resourceType)
                for file in files {
                    accumulator.add(resourceType: resourceType, path: file, metadata: metadata, enabled: true)
                }
                hasAnyDir = true
            }
        }
        return hasAnyDir
    }

    private func collectDefaultResources(
        packageRoot: String,
        resourceType: ResourceType,
        accumulator: ResourceAccumulator,
        metadata: PathMetadata
    ) {
        if let manifest = readPiManifest(packageRoot: packageRoot), let entries = manifest.entries(for: resourceType) {
            addManifestEntries(entries: entries, root: packageRoot, resourceType: resourceType, accumulator: accumulator, metadata: metadata)
            return
        }
        let dir = URL(fileURLWithPath: packageRoot).appendingPathComponent(resourceType.rawValue).path
        guard FileManager.default.fileExists(atPath: dir) else { return }
        let files = collectResourceFiles(dir: dir, resourceType: resourceType)
        for file in files {
            accumulator.add(resourceType: resourceType, path: file, metadata: metadata, enabled: true)
        }
    }

    private func applyPackageFilter(
        packageRoot: String,
        userPatterns: [String],
        resourceType: ResourceType,
        accumulator: ResourceAccumulator,
        metadata: PathMetadata
    ) {
        let manifestFiles = collectManifestFiles(packageRoot: packageRoot, resourceType: resourceType)
        if userPatterns.isEmpty {
            for file in manifestFiles.allFiles {
                accumulator.add(resourceType: resourceType, path: file, metadata: metadata, enabled: false)
            }
            return
        }

        let enabled = applyPatterns(allPaths: manifestFiles.allFiles, patterns: userPatterns, baseDir: packageRoot)
        for file in manifestFiles.allFiles {
            accumulator.add(resourceType: resourceType, path: file, metadata: metadata, enabled: enabled.contains(file))
        }
    }

    private func collectManifestFiles(packageRoot: String, resourceType: ResourceType) -> (allFiles: [String], enabledByManifest: Set<String>) {
        if let manifest = readPiManifest(packageRoot: packageRoot), let entries = manifest.entries(for: resourceType), !entries.isEmpty {
            let allFiles = collectFilesFromManifestEntries(entries: entries, root: packageRoot, resourceType: resourceType)
            let manifestPatterns = entries.filter { isOverridePattern($0) }
            let enabled = manifestPatterns.isEmpty ? Set(allFiles) : applyPatterns(allPaths: allFiles, patterns: manifestPatterns, baseDir: packageRoot)
            return (allFiles.filter { enabled.contains($0) }, enabled)
        }

        let conventionDir = URL(fileURLWithPath: packageRoot).appendingPathComponent(resourceType.rawValue).path
        guard FileManager.default.fileExists(atPath: conventionDir) else {
            return ([], Set())
        }
        let allFiles = collectResourceFiles(dir: conventionDir, resourceType: resourceType)
        return (allFiles, Set(allFiles))
    }

    private func readPiManifest(packageRoot: String) -> PiManifest? {
        let packageJsonPath = URL(fileURLWithPath: packageRoot).appendingPathComponent("package.json").path
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: packageJsonPath)),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pi = json["pi"] as? [String: Any] else {
            return nil
        }
        return PiManifest(raw: pi)
    }

    private func resolvePackageChangelogPath(packageRoot: String, manifest: PiManifest?) -> String? {
        let relative = manifest?.changelogPath ?? "CHANGELOG.md"
        guard !relative.isEmpty else { return nil }
        let root = URL(fileURLWithPath: packageRoot).resolvingSymlinksInPath().standardized.path
        let candidate = URL(fileURLWithPath: packageRoot).appendingPathComponent(relative).standardized
        let real = candidate.resolvingSymlinksInPath().standardized.path
        guard real.hasPrefix(root.hasSuffix("/") ? root : root + "/"),
              (try? candidate.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        return candidate.path
    }

    private func addManifestEntries(
        entries: [String]?,
        root: String,
        resourceType: ResourceType,
        accumulator: ResourceAccumulator,
        metadata: PathMetadata
    ) {
        guard let entries else { return }
        let allFiles = collectFilesFromManifestEntries(entries: entries, root: root, resourceType: resourceType)
        let patterns = entries.filter { isOverridePattern($0) }
        let enabledPaths = applyPatterns(allPaths: allFiles, patterns: patterns, baseDir: root)
        for file in allFiles where enabledPaths.contains(file) {
            accumulator.add(resourceType: resourceType, path: file, metadata: metadata, enabled: true)
        }
    }

    private func collectFilesFromManifestEntries(entries: [String], root: String, resourceType: ResourceType) -> [String] {
        let plain = entries.filter { !isOverridePattern($0) }
        let resolved = plain.flatMap { entry -> [String] in
            if entry.contains("*") || entry.contains("?") {
                return expandPackageGlob(entry, root: root)
            }
            return [URL(fileURLWithPath: root).appendingPathComponent(entry).standardized.path]
        }
        return collectFilesFromPaths(paths: resolved, resourceType: resourceType)
    }

    private func resolveLocalEntries(
        entries: [String],
        resourceType: ResourceType,
        accumulator: ResourceAccumulator,
        metadata: PathMetadata,
        baseDir: String
    ) {
        guard !entries.isEmpty else { return }
        let split = splitPatterns(entries)
        let resolvedPlain = split.plain.map { resolvePathFromBase($0, baseDir: baseDir) }
        let allFiles = collectFilesFromPaths(paths: resolvedPlain, resourceType: resourceType)
        let enabledPaths = applyPatterns(allPaths: allFiles, patterns: split.patterns, baseDir: baseDir)
        for file in allFiles {
            accumulator.add(resourceType: resourceType, path: file, metadata: metadata, enabled: enabledPaths.contains(file))
        }
    }

    private func addAutoDiscoveredResources(
        accumulator: ResourceAccumulator,
        globalSettings: Settings,
        projectSettings: Settings,
        globalBaseDir: String,
        projectBaseDir: String
    ) {
        // Resolve symlinks to handle /var vs /private/var on macOS
        let standardGlobalBaseDir = resolveRealPath(globalBaseDir)
        let standardProjectBaseDir = resolveRealPath(projectBaseDir)

        let userMetadata = PathMetadata(source: "auto", scope: "user", origin: "top-level", baseDir: globalBaseDir)
        let projectMetadata = PathMetadata(source: "auto", scope: "project", origin: "top-level", baseDir: projectBaseDir)

        let userOverrides = SettingsPaths(
            extensions: globalSettings.extensions ?? [],
            skills: globalSettings.skillPaths ?? [],
            prompts: globalSettings.prompts ?? [],
            themes: globalSettings.themes ?? []
        )
        let projectOverrides = SettingsPaths(
            extensions: projectSettings.extensions ?? [],
            skills: projectSettings.skillPaths ?? [],
            prompts: projectSettings.prompts ?? [],
            themes: projectSettings.themes ?? []
        )

        let userDirs = SettingsPaths(
            extensions: [URL(fileURLWithPath: standardGlobalBaseDir).appendingPathComponent("extensions").path],
            skills: [URL(fileURLWithPath: standardGlobalBaseDir).appendingPathComponent("skills").path],
            prompts: [URL(fileURLWithPath: standardGlobalBaseDir).appendingPathComponent("prompts").path],
            themes: [URL(fileURLWithPath: standardGlobalBaseDir).appendingPathComponent("themes").path]
        )
        let projectDirs = SettingsPaths(
            extensions: [URL(fileURLWithPath: standardProjectBaseDir).appendingPathComponent("extensions").path],
            skills: [URL(fileURLWithPath: standardProjectBaseDir).appendingPathComponent("skills").path],
            prompts: [URL(fileURLWithPath: standardProjectBaseDir).appendingPathComponent("prompts").path],
            themes: [URL(fileURLWithPath: standardProjectBaseDir).appendingPathComponent("themes").path]
        )
        // Match upstream: prefer `$HOME` env var over `homedir()` so tests can isolate
        // `~/.agents/skills` against the test's own temp HOME. (pi-mono: `getHomeDir()`.)
        let homeDir = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        let userAgentsSkillsDir = URL(fileURLWithPath: homeDir).appendingPathComponent(".agents").appendingPathComponent("skills").path
        let projectAgentsSkillDirs = collectAncestorAgentsSkillDirs(startDir: cwd)

        func addResources(
            resourceType: ResourceType,
            paths: [String],
            metadata: PathMetadata,
            overrides: [String],
            baseDir: String
        ) {
            for path in paths {
                let enabled = isEnabledByOverrides(filePath: path, patterns: overrides, baseDir: baseDir)
                accumulator.add(resourceType: resourceType, path: path, metadata: metadata, enabled: enabled)
            }
        }

        addResources(
            resourceType: .extensions,
            paths: collectAutoExtensionEntries(dir: userDirs.extensions.first ?? ""),
            metadata: userMetadata,
            overrides: userOverrides.extensions,
            baseDir: standardGlobalBaseDir
        )
        addResources(
            resourceType: .skills,
            paths: collectAutoSkillEntries(dir: userDirs.skills.first ?? "") + collectAutoSkillEntries(dir: userAgentsSkillsDir, mode: .agents),
            metadata: userMetadata,
            overrides: userOverrides.skills,
            baseDir: standardGlobalBaseDir
        )
        addResources(
            resourceType: .prompts,
            paths: collectAutoPromptEntries(dir: userDirs.prompts.first ?? ""),
            metadata: userMetadata,
            overrides: userOverrides.prompts,
            baseDir: standardGlobalBaseDir
        )
        addResources(
            resourceType: .themes,
            paths: collectAutoThemeEntries(dir: userDirs.themes.first ?? ""),
            metadata: userMetadata,
            overrides: userOverrides.themes,
            baseDir: standardGlobalBaseDir
        )

        if projectTrusted {
            addResources(
                resourceType: .extensions,
                paths: collectAutoExtensionEntries(dir: projectDirs.extensions.first ?? ""),
                metadata: projectMetadata,
                overrides: projectOverrides.extensions,
                baseDir: standardProjectBaseDir
            )
            addResources(
                resourceType: .skills,
                paths: collectAutoSkillEntries(dir: projectDirs.skills.first ?? "") + projectAgentsSkillDirs.flatMap { collectAutoSkillEntries(dir: $0, mode: .agents) },
                metadata: projectMetadata,
                overrides: projectOverrides.skills,
                baseDir: standardProjectBaseDir
            )
            addResources(
                resourceType: .prompts,
                paths: collectAutoPromptEntries(dir: projectDirs.prompts.first ?? ""),
                metadata: projectMetadata,
                overrides: projectOverrides.prompts,
                baseDir: standardProjectBaseDir
            )
            addResources(
                resourceType: .themes,
                paths: collectAutoThemeEntries(dir: projectDirs.themes.first ?? ""),
                metadata: projectMetadata,
                overrides: projectOverrides.themes,
                baseDir: standardProjectBaseDir
            )
        }
    }

    private func collectFilesFromPaths(paths: [String], resourceType: ResourceType) -> [String] {
        var files: [String] = []
        for path in paths {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                files.append(contentsOf: collectResourceFiles(dir: path, resourceType: resourceType))
            } else {
                files.append(path)
            }
        }
        return files
    }

    func parseSource(_ source: String) -> ParsedSource {
        if source.hasPrefix("npm:") {
            let spec = String(source.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            let parsed = parseNpmSpec(spec)
            let pinned = parsed.version.flatMap(NpmVersion.init) != nil
            let range = parsed.version.flatMap(NpmVersionRange.init)
            return .npm(NpmSource(spec: spec, name: parsed.name, range: range, pinned: pinned))
        }

        if isLocalPathLike(source) {
            return .local(LocalSource(path: source))
        }

        if source.hasPrefix("git:") || looksLikeGitUrl(source) {
            if let git = parseGitUrl(source) {
                return .git(git)
            }
        }

        return .local(LocalSource(path: source))
    }

    private func isLocalPathLike(_ input: String) -> Bool {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "~" || trimmed.hasPrefix("~/") || trimmed.hasPrefix("~") {
            return true
        }
        if trimmed.hasPrefix(".") || trimmed.hasPrefix("/") {
            return true
        }
        // Windows-style absolute paths (best-effort)
        if trimmed.count >= 3 {
            let chars = Array(trimmed)
            if chars[1] == ":", (chars[2] == "/" || chars[2] == "\\") {
                return true
            }
        }
        if trimmed.hasPrefix("\\\\") {
            return true
        }
        return false
    }

    private func looksLikeGitUrl(_ input: String) -> Bool {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("https://") ||
            trimmed.hasPrefix("http://") ||
            trimmed.hasPrefix("ssh://") ||
            trimmed.hasPrefix("git://")
    }

    func parseGitUrl(_ source: String) -> GitSource? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasGitPrefix = trimmed.hasPrefix("git:")
        let raw = hasGitPrefix ? String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
        if !hasGitPrefix {
            guard raw.hasPrefix("https://") || raw.hasPrefix("http://") || raw.hasPrefix("ssh://") || raw.hasPrefix("git://") else {
                return nil
            }
        }

        let split = splitGitRef(raw)
        let repoWithoutRef = split.repo
        let ref = split.ref

        if repoWithoutRef.hasPrefix("git@"), let colonIndex = repoWithoutRef.firstIndex(of: ":") {
            let host = String(repoWithoutRef[repoWithoutRef.index(repoWithoutRef.startIndex, offsetBy: 4)..<colonIndex])
            let path = String(repoWithoutRef[repoWithoutRef.index(after: colonIndex)...])
            let normalizedPath = path.replacingOccurrences(of: ".git", with: "")
            return GitSource(repo: repoWithoutRef, host: host, path: normalizedPath, ref: ref, pinned: ref != nil)
        }

        if repoWithoutRef.contains("://"), let url = URL(string: repoWithoutRef), let host = url.host {
            let rawPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let normalizedPath = rawPath.replacingOccurrences(of: ".git", with: "")
            guard !normalizedPath.isEmpty else { return nil }
            var repo = repoWithoutRef
            if repo.hasSuffix("/") { repo.removeLast() }
            return GitSource(repo: repo, host: host, path: normalizedPath, ref: ref, pinned: ref != nil)
        }

        let parts = repoWithoutRef.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2 else { return nil }
        let host = String(parts[0])
        guard host.contains(".") || host == "localhost" else { return nil }
        let normalizedPath = String(parts[1]).replacingOccurrences(of: ".git", with: "")
        let repo = "https://\(repoWithoutRef)"
        return GitSource(repo: repo, host: host, path: normalizedPath, ref: ref, pinned: ref != nil)
    }

    private func splitGitRef(_ url: String) -> (repo: String, ref: String?) {
        if url.hasPrefix("git@"), let colonIndex = url.firstIndex(of: ":") {
            let hostPart = String(url[..<colonIndex])
            let pathPart = String(url[url.index(after: colonIndex)...])
            if let atIndex = pathPart.firstIndex(of: "@") {
                let repoPath = String(pathPart[..<atIndex])
                let ref = String(pathPart[pathPart.index(after: atIndex)...])
                if !repoPath.isEmpty && !ref.isEmpty {
                    return (repo: "\(hostPart):\(repoPath)", ref: ref)
                }
            }
            return (repo: url, ref: nil)
        }

        if url.contains("://"), let components = URLComponents(string: url) {
            let path = components.percentEncodedPath
            if let atIndex = path.firstIndex(of: "@") {
                var updated = components
                let repoPath = String(path[..<atIndex])
                let ref = String(path[path.index(after: atIndex)...])
                if !repoPath.isEmpty && !ref.isEmpty {
                    updated.percentEncodedPath = repoPath
                    let repo = updated.url?.absoluteString ?? url
                    return (repo: repo, ref: ref)
                }
            }
            return (repo: url, ref: nil)
        }

        if let slashIndex = url.firstIndex(of: "/") {
            let host = String(url[..<slashIndex])
            let pathPart = String(url[url.index(after: slashIndex)...])
            if let atIndex = pathPart.firstIndex(of: "@") {
                let repoPath = String(pathPart[..<atIndex])
                let ref = String(pathPart[pathPart.index(after: atIndex)...])
                if !repoPath.isEmpty && !ref.isEmpty {
                    return (repo: "\(host)/\(repoPath)", ref: ref)
                }
            }
        }

        return (repo: url, ref: nil)
    }

    func getPackageIdentity(_ source: String, scope: String? = nil) -> String {
        if let scope { return getSourceMatchKeyForSettings(source, scope: scope) }
        return getSourceMatchKeyForInput(source)
    }

    public func addSourceToSettings(_ source: String, local: Bool) -> Bool {
        let scope = local ? "project" : "user"
        let currentSettings = local ? settingsManager.getProjectSettings() : settingsManager.getGlobalSettings()
        let currentPackages = currentSettings.packages ?? []

        let normalizedSource = normalizePackageSourceForSettings(source, scope: scope)
        let exists = currentPackages.contains { packageSourcesMatch($0, source, scope: scope) }
        if exists {
            return false
        }

        let nextPackages = currentPackages + [.simple(normalizedSource)]
        if local {
            settingsManager.setProjectPackages(nextPackages)
        } else {
            settingsManager.setPackages(nextPackages)
        }
        return true
    }

    public func removeSourceFromSettings(_ source: String, local: Bool) -> Bool {
        let scope = local ? "project" : "user"
        let currentSettings = local ? settingsManager.getProjectSettings() : settingsManager.getGlobalSettings()
        let currentPackages = currentSettings.packages ?? []
        let nextPackages = currentPackages.filter { !packageSourcesMatch($0, source, scope: scope) }
        let changed = nextPackages.count != currentPackages.count
        if !changed {
            return false
        }

        if local {
            settingsManager.setProjectPackages(nextPackages)
        } else {
            settingsManager.setPackages(nextPackages)
        }
        return true
    }

    private func getSourceMatchKeyForInput(_ source: String) -> String {
        let parsed = parseSource(source)
        switch parsed {
        case .npm(let npm):
            return "npm:\(npm.name)"
        case .git(let git):
            return "git:\(git.host)/\(git.path)"
        case .local(let local):
            return "local:\(resolvePath(local.path))"
        }
    }

    private func getSourceMatchKeyForSettings(_ source: String, scope: String) -> String {
        let parsed = parseSource(source)
        switch parsed {
        case .npm(let npm):
            return "npm:\(npm.name)"
        case .git(let git):
            return "git:\(git.host)/\(git.path)"
        case .local(let local):
            let baseDir = getBaseDirForScope(scope)
            return "local:\(resolvePathFromBase(local.path, baseDir: baseDir))"
        }
    }

    private func packageSourcesMatch(_ existing: PackageSource, _ inputSource: String, scope: String) -> Bool {
        let left = getSourceMatchKeyForSettings(packageSourceString(existing), scope: scope)
        let right = getSourceMatchKeyForInput(inputSource)
        return left == right
    }

    private func normalizePackageSourceForSettings(_ source: String, scope: String) -> String {
        let parsed = parseSource(source)
        switch parsed {
        case .local(let local):
            let baseDir = getBaseDirForScope(scope)
            let resolved = resolvePath(local.path)
            let relative = relativePath(from: baseDir, to: resolved)
            if relative.isEmpty {
                return "."
            }
            if relative == "." || relative.hasPrefix("./") || relative.hasPrefix("../") {
                return relative
            }
            return "./\(relative)"
        case .npm, .git:
            return source
        }
    }

    private func getBaseDirForScope(_ scope: String) -> String {
        if scope == "project" {
            return URL(fileURLWithPath: cwd).appendingPathComponent(CONFIG_DIR_NAME).path
        }
        return agentDir
    }

    private func relativePath(from baseDir: String, to targetPath: String) -> String {
        let baseURL = URL(fileURLWithPath: baseDir).standardized
        let targetURL = URL(fileURLWithPath: targetPath).standardized
        let baseComponents = baseURL.pathComponents
        let targetComponents = targetURL.pathComponents

        var index = 0
        while index < min(baseComponents.count, targetComponents.count),
              baseComponents[index] == targetComponents[index] {
            index += 1
        }

        let upMoves = Array(repeating: "..", count: baseComponents.count - index)
        let downMoves = Array(targetComponents[index...])
        return (upMoves + downMoves).joined(separator: "/")
    }

    private func packageSourceString(_ pkg: PackageSource) -> String {
        switch pkg {
        case .simple(let value):
            return value
        case .filtered(let value):
            return value.source
        }
    }

    private func dedupePackages(_ packages: [(PackageSource, String)]) -> [(PackageSource, String)] {
        var result: [(PackageSource, String)] = []
        var indices: [String: Int] = [:]
        for (pkg, scope) in packages {
            let identity = getPackageIdentity(pkg.source, scope: scope)
            if let index = indices[identity] {
                let existing = result[index]
                if existing.1 == "project", scope == "user", existing.0.filter?.autoload == false {
                    result.append((pkg, scope))
                } else if scope == "project" {
                    result[index] = (pkg, scope)
                }
            } else {
                indices[identity] = result.count
                result.append((pkg, scope))
            }
        }
        return result
    }

    private func findAutoloadDeltaBase(
        _ pkg: PackageSource, scope: String, sources: [(PackageSource, String)]
    ) -> (source: String, scope: String)? {
        guard scope == "project", pkg.filter?.autoload == false else { return nil }
        let identity = getPackageIdentity(pkg.source, scope: scope)
        guard let (base, scope) = sources.first(where: {
            $0.1 == "user" && getPackageIdentity($0.0.source, scope: $0.1) == identity
        }) else { return nil }
        return (base.source, scope)
    }

    // MARK: - Helpers

    private func queryCommandEnvironment() -> [String: String] {
        var environment = commandEnvironment ?? ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        if environment["GIT_SSH_COMMAND"] == nil { environment["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes" }
        return environment
    }

    private func runCommand(_ command: String, _ args: [String], cwd: String, query: Bool = false) async throws -> ExecResult {
        if let override = commandRunnerOverride.withLock({ $0 }) {
            return try await override(command, args, cwd)
        }
        #if canImport(UIKit)
        throw PackageManagerError.unsupported("Command execution not available")
        #else
        let result: ExecResult
        if query || commandOutput == .capture {
            result = try await execCommand(command, args, cwd, ExecOptions(
                timeout: query ? 10 : nil, environment: queryCommandEnvironment(), combinedOutputTailCharacters: 8_000,
                postExitPipeIdleGrace: 0.1, ignoreStdin: true))
        } else {
            result = try await execCommand(command, args, cwd,
                commandEnvironment.map { ExecOptions(environment: $0) })
        }
        if result.code != 0 {
            var message = "\(command) \(args.joined(separator: " ")) failed with code \(result.code)"
            if commandOutput == .capture {
                let tail = (result.combinedOutput ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty { message += ":\n\(tail)" }
                if command == "git", Self.gitPromptFailure.firstMatch(in: tail, range: NSRange(tail.startIndex..., in: tail)) != nil {
                    message += "\n\(Self.gitCredentialsHint)"
                }
            }
            throw PackageManagerError.commandFailed(message)
        }
        return result
        #endif
    }

    private static func runCommandSync(_ command: NpmRootCommand) -> String? {
        #if canImport(UIKit)
        _ = command
        return nil
        #else
        let process = Process()
        if command.executable.contains("/") {
            process.executableURL = URL(fileURLWithPath: command.executable)
            process.arguments = command.arguments
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [command.executable] + command.arguments
        }
        let files = FileManager.default
        let outputURL = files.temporaryDirectory.appendingPathComponent("pi-npm-root-\(UUID().uuidString)")
        // A file lets the process write stdout while the caller waits for exit.
        guard files.createFile(atPath: outputURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return nil }
        defer { try? files.removeItem(at: outputURL) }
        guard let output = try? FileHandle(forWritingTo: outputURL) else { return nil }
        defer { try? output.close() }

        process.currentDirectoryURL = URL(fileURLWithPath: command.cwd)
        process.environment = command.environment
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
            if exited.wait(timeout: .now() + 10) == .timedOut {
                if process.isRunning {
                    #if canImport(Darwin) || canImport(Glibc)
                    killProcessTree(process.processIdentifier)
                    #else
                    process.terminate()
                    #endif
                }
                return nil
            }
            guard process.terminationStatus == 0 else { return nil }
            let data = try Data(contentsOf: outputURL)
            return String(decoding: data, as: UTF8.self)
        } catch {
            return nil
        }
        #endif
    }

    private func sha256(_ input: String) -> String {
        let data = Data(input.utf8)
        #if canImport(CryptoKit)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
        #else
        return String(data.hashValue)
        #endif
    }
}

private enum PackageManagerError: LocalizedError {
    case unsupported(String)
    case missing(String)
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let message):
            return message
        case .missing(let message):
            return message
        case .commandFailed(let message):
            return message
        }
    }
}

private enum ResourceType: String, CaseIterable {
    case extensions
    case skills
    case prompts
    case themes
}

private struct SettingsPaths {
    var extensions: [String]
    var skills: [String]
    var prompts: [String]
    var themes: [String]
}

private final class ResourceAccumulator {
    struct Entry {
        var metadata: PathMetadata
        var enabled: Bool
    }

    private var order: [ResourceType: [String]] = [:]
    var extensions: [String: Entry] = [:]
    var skills: [String: Entry] = [:]
    var prompts: [String: Entry] = [:]
    var themes: [String: Entry] = [:]

    func add(resourceType: ResourceType, path: String, metadata: PathMetadata, enabled: Bool) {
        guard !path.isEmpty else { return }
        switch resourceType {
        case .extensions:
            if extensions[path] == nil {
                extensions[path] = Entry(metadata: metadata, enabled: enabled)
                order[resourceType, default: []].append(path)
            }
        case .skills:
            if skills[path] == nil {
                skills[path] = Entry(metadata: metadata, enabled: enabled)
                order[resourceType, default: []].append(path)
            }
        case .prompts:
            if prompts[path] == nil {
                prompts[path] = Entry(metadata: metadata, enabled: enabled)
                order[resourceType, default: []].append(path)
            }
        case .themes:
            if themes[path] == nil {
                themes[path] = Entry(metadata: metadata, enabled: enabled)
                order[resourceType, default: []].append(path)
            }
        }
    }

    func toResolvedPaths() -> ResolvedPaths {
        func build(_ map: [String: Entry], type: ResourceType) -> [ResolvedResource] {
            (order[type] ?? []).compactMap { path in
                map[path].map { ResolvedResource(path: path, enabled: $0.enabled, metadata: $0.metadata) }
            }
        }
        return ResolvedPaths(
            extensions: build(extensions, type: .extensions),
            skills: build(skills, type: .skills),
            prompts: build(prompts, type: .prompts),
            themes: build(themes, type: .themes)
        )
    }
}

private struct PiManifest {
    var extensions: [String]?
    var skills: [String]?
    var prompts: [String]?
    var themes: [String]?
    var changelogPath: String?
    var hasResourceFields: Bool {
        extensions != nil || skills != nil || prompts != nil || themes != nil
    }

    init(raw: [String: Any]) {
        extensions = raw["extensions"] as? [String]
        skills = raw["skills"] as? [String]
        prompts = raw["prompts"] as? [String]
        themes = raw["themes"] as? [String]
        changelogPath = raw["changelogPath"] as? String
    }

    func entries(for resourceType: ResourceType) -> [String]? {
        switch resourceType {
        case .extensions:
            return extensions
        case .skills:
            return skills
        case .prompts:
            return prompts
        case .themes:
            return themes
        }
    }
}

struct NpmSource {
    var spec: String
    var name: String
    var range: NpmVersionRange?
    var pinned: Bool

    var updateSpec: String { spec == name ? "\(name)@latest" : spec }
}

private final class NpmRootLookup: Sendable {
    private let finished = DispatchGroup()
    private let root = LockedState<String?>(nil)

    init() {
        finished.enter()
    }

    func finish(_ output: String?) {
        let path = output?.trimmingCharacters(in: .whitespacesAndNewlines)
        root.withLock { $0 = path?.hasPrefix("/") == true ? path : nil }
        finished.leave()
    }

    func waitForResult() -> String? {
        finished.wait()
        return root.withLock { $0 }
    }

    func result() async -> String? {
        await withCheckedContinuation { continuation in
            finished.notify(queue: .global()) {
                continuation.resume(returning: self.root.withLock { $0 })
            }
        }
    }
}

private struct NpmRootCommand: Hashable, Sendable {
    let executable: String
    let arguments: [String]
    let cwd: String
    let environment: [String: String]
}

struct GitSource {
    var repo: String
    var host: String
    var path: String
    var ref: String?
    var pinned: Bool
}

struct LocalSource {
    var path: String
}

enum ParsedSource {
    case npm(NpmSource)
    case git(GitSource)
    case local(LocalSource)
}

private final class IgnoreMatcher {
    private struct Rule {
        let pattern: String
        let negated: Bool
    }

    private var rules: [Rule] = []

    func add(patterns: [String]) {
        for pattern in patterns {
            if pattern.hasPrefix("!") {
                rules.append(Rule(pattern: String(pattern.dropFirst()), negated: true))
            } else {
                rules.append(Rule(pattern: pattern, negated: false))
            }
        }
    }

    func ignores(_ path: String) -> Bool {
        var ignored = false
        for rule in rules {
            if matchesGlob(path, rule.pattern) {
                ignored = !rule.negated
            }
        }
        return ignored
    }
}

private let ignoreFileNames = [".gitignore", ".ignore", ".fdignore"]

private func toPosixPath(_ path: String) -> String {
    path.replacingOccurrences(of: "\\", with: "/")
}

/// Resolves symlinks in a path to get the canonical path.
/// Handles /var -> /private/var on macOS.
private func resolveRealPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

private func prefixIgnorePattern(_ line: String, prefix: String) -> String? {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if trimmed.hasPrefix("#") && !trimmed.hasPrefix("\\#") {
        return nil
    }

    var pattern = line
    var negated = false

    if pattern.hasPrefix("!") {
        negated = true
        pattern = String(pattern.dropFirst())
    } else if pattern.hasPrefix("\\!") {
        pattern = String(pattern.dropFirst())
    }

    if pattern.hasPrefix("/") {
        pattern = String(pattern.dropFirst())
    }

    let prefixed = prefix.isEmpty ? pattern : prefix + pattern
    return negated ? "!\(prefixed)" : prefixed
}

private func addIgnoreRules(_ ig: IgnoreMatcher, dir: String, rootDir: String) {
    let relativeDir = URL(fileURLWithPath: dir).path.replacingOccurrences(of: rootDir, with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let prefix = relativeDir.isEmpty ? "" : "\(toPosixPath(relativeDir))/"

    for name in ignoreFileNames {
        let ignorePath = URL(fileURLWithPath: dir).appendingPathComponent(name).path
        guard let content = try? String(contentsOfFile: ignorePath, encoding: .utf8) else { continue }
        let patterns = content
            .split(separator: "\n", omittingEmptySubsequences: false)
            .compactMap { prefixIgnorePattern(String($0), prefix: prefix) }
        if !patterns.isEmpty {
            ig.add(patterns: patterns)
        }
    }
}

private func isPattern(_ value: String) -> Bool {
    value.hasPrefix("!") || value.hasPrefix("+") || value.hasPrefix("-") || value.contains("*") || value.contains("?")
}

private func splitPatterns(_ entries: [String]) -> (plain: [String], patterns: [String]) {
    var plain: [String] = []
    var patterns: [String] = []
    for entry in entries {
        if isPattern(entry) {
            patterns.append(entry)
        } else {
            plain.append(entry)
        }
    }
    return (plain, patterns)
}

private func collectFiles(
    dir: String,
    filePattern: (String) -> Bool,
    skipNodeModules: Bool = true,
    ignoreMatcher: IgnoreMatcher? = nil,
    rootDir: String? = nil
) -> [String] {
    guard FileManager.default.fileExists(atPath: dir) else { return [] }
    let root = rootDir ?? dir
    let ig = ignoreMatcher ?? IgnoreMatcher()
    addIgnoreRules(ig, dir: dir, rootDir: root)

    var files: [String] = []
    guard let entries = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []) else {
        return files
    }

    for entry in entries {
        let name = entry.lastPathComponent
        if name.hasPrefix(".") { continue }
        if skipNodeModules && name == "node_modules" { continue }

        let fullPath = entry.path
        var isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        var isFile = (try? entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
        if (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false {
            var dirFlag: ObjCBool = false
            if FileManager.default.fileExists(atPath: fullPath, isDirectory: &dirFlag) {
                isDir = dirFlag.boolValue
                isFile = !dirFlag.boolValue
            } else {
                continue
            }
        }

        let relative = toPosixPath(URL(fileURLWithPath: fullPath).path.replacingOccurrences(of: root + "/", with: ""))
        let ignorePath = isDir ? relative + "/" : relative
        if ig.ignores(ignorePath) { continue }

        if isDir {
            files.append(contentsOf: collectFiles(dir: fullPath, filePattern: filePattern, skipNodeModules: skipNodeModules, ignoreMatcher: ig, rootDir: root))
        } else if isFile, filePattern(name) {
            files.append(fullPath)
        }
    }

    return files
}

private enum SkillDiscoveryMode { case pi, agents }

private func collectSkillEntries(
    dir: String,
    includeRootFiles: Bool = true,
    mode: SkillDiscoveryMode = .pi,
    ignoreMatcher: IgnoreMatcher? = nil,
    rootDir: String? = nil
) -> [String] {
    guard FileManager.default.fileExists(atPath: dir) else { return [] }
    let root = rootDir ?? dir
    let ig = ignoreMatcher ?? IgnoreMatcher()
    addIgnoreRules(ig, dir: dir, rootDir: root)

    var entries: [String] = []
    guard let dirEntries = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []) else {
        return entries
    }

    // A declared skill owns its directory; do not discover its support files as skills.
    if let declared = dirEntries.first(where: { $0.lastPathComponent == "SKILL.md" }) {
        let values = try? declared.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        var isFile = values?.isRegularFile == true
        if values?.isSymbolicLink == true {
            var isDirectory: ObjCBool = false
            isFile = FileManager.default.fileExists(atPath: declared.path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
        let relative = toPosixPath(declared.path.replacingOccurrences(of: root + "/", with: ""))
        if isFile && !ig.ignores(relative) { return [declared.path] }
    }

    for entry in dirEntries {
        let name = entry.lastPathComponent
        if name.hasPrefix(".") { continue }
        if name == "node_modules" { continue }

        let fullPath = entry.path
        var isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        var isFile = (try? entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
        if (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false {
            var dirFlag: ObjCBool = false
            if FileManager.default.fileExists(atPath: fullPath, isDirectory: &dirFlag) {
                isDir = dirFlag.boolValue
                isFile = !dirFlag.boolValue
            } else {
                continue
            }
        }

        let relative = toPosixPath(URL(fileURLWithPath: fullPath).path.replacingOccurrences(of: root + "/", with: ""))
        let ignorePath = isDir ? relative + "/" : relative
        if ig.ignores(ignorePath) { continue }

        if isDir {
            entries.append(contentsOf: collectSkillEntries(dir: fullPath, includeRootFiles: false, mode: mode, ignoreMatcher: ig, rootDir: root))
        } else if isFile {
            let isMarkdownSkill = name.hasSuffix(".md") &&
                ((mode == .pi && includeRootFiles) || (mode == .agents && !includeRootFiles))
            let isSkillMd = !includeRootFiles && name == "SKILL.md"
            if isMarkdownSkill || isSkillMd {
                entries.append(fullPath)
            }
        }
    }

    return entries
}

private func collectAutoSkillEntries(dir: String, mode: SkillDiscoveryMode = .pi) -> [String] {
    collectSkillEntries(dir: dir, mode: mode)
}

private func parentDirectoryPath(of path: String) -> String? {
    let url = URL(fileURLWithPath: path).standardizedFileURL
    guard url.pathComponents.count > 1 else { return nil }
    return url.deletingLastPathComponent().path
}

private func findGitRepoRoot(startDir: String) -> String? {
    var dir = URL(fileURLWithPath: startDir).resolvingSymlinksInPath().path
    while true {
        if FileManager.default.fileExists(atPath: URL(fileURLWithPath: dir).appendingPathComponent(".git").path) {
            return dir
        }
        guard let parent = parentDirectoryPath(of: dir) else {
            return nil
        }
        dir = parent
    }
}

private func collectAncestorAgentsSkillDirs(startDir: String) -> [String] {
    var result: [String] = []
    var dir = URL(fileURLWithPath: startDir).resolvingSymlinksInPath().path
    let gitRoot = findGitRepoRoot(startDir: dir)
    while true {
        result.append(URL(fileURLWithPath: dir).appendingPathComponent(".agents").appendingPathComponent("skills").path)
        if let gitRoot, dir == gitRoot {
            break
        }
        guard let parent = parentDirectoryPath(of: dir) else {
            break
        }
        dir = parent
    }
    return result
}

private func collectAutoPromptEntries(dir: String) -> [String] {
    guard FileManager.default.fileExists(atPath: dir) else { return [] }
    let ig = IgnoreMatcher()
    addIgnoreRules(ig, dir: dir, rootDir: dir)

    var entries: [String] = []
    guard let dirEntries = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: []) else {
        return entries
    }

    for entry in dirEntries {
        let name = entry.lastPathComponent
        if name.hasPrefix(".") || name == "node_modules" { continue }
        let fullPath = entry.path
        var isFile = (try? entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
        if (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false {
            var dirFlag: ObjCBool = false
            if FileManager.default.fileExists(atPath: fullPath, isDirectory: &dirFlag) {
                isFile = !dirFlag.boolValue
            } else {
                continue
            }
        }
        let relative = toPosixPath(URL(fileURLWithPath: fullPath).path.replacingOccurrences(of: dir + "/", with: ""))
        if ig.ignores(relative) { continue }
        if isFile && name.hasSuffix(".md") {
            entries.append(fullPath)
        }
    }

    return entries
}

private func collectAutoThemeEntries(dir: String) -> [String] {
    guard FileManager.default.fileExists(atPath: dir) else { return [] }
    let ig = IgnoreMatcher()
    addIgnoreRules(ig, dir: dir, rootDir: dir)

    var entries: [String] = []
    guard let dirEntries = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: []) else {
        return entries
    }

    for entry in dirEntries {
        let name = entry.lastPathComponent
        if name.hasPrefix(".") || name == "node_modules" { continue }
        let fullPath = entry.path
        var isFile = (try? entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
        if (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false {
            var dirFlag: ObjCBool = false
            if FileManager.default.fileExists(atPath: fullPath, isDirectory: &dirFlag) {
                isFile = !dirFlag.boolValue
            } else {
                continue
            }
        }
        let relative = toPosixPath(URL(fileURLWithPath: fullPath).path.replacingOccurrences(of: dir + "/", with: ""))
        if ig.ignores(relative) { continue }
        if isFile && name.hasSuffix(".json") {
            entries.append(fullPath)
        }
    }

    return entries
}

private func resolveExtensionEntries(_ dir: String) -> [String]? {
    let packageJsonPath = URL(fileURLWithPath: dir).appendingPathComponent("package.json").path
    if FileManager.default.fileExists(atPath: packageJsonPath),
       let data = try? Data(contentsOf: URL(fileURLWithPath: packageJsonPath)),
       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let pi = json["pi"] as? [String: Any],
       let extensions = pi["extensions"] as? [String],
       !extensions.isEmpty {
        var entries: [String] = []
        for extPath in extensions {
            let resolved = URL(fileURLWithPath: dir).appendingPathComponent(extPath).path
            if FileManager.default.fileExists(atPath: resolved) {
                entries.append(resolved)
            }
        }
        if !entries.isEmpty {
            return entries
        }
    }

    let indexTs = URL(fileURLWithPath: dir).appendingPathComponent("index.ts").path
    let indexJs = URL(fileURLWithPath: dir).appendingPathComponent("index.js").path
    let packageSwift = URL(fileURLWithPath: dir).appendingPathComponent("Package.swift").path
    let indexSwift = URL(fileURLWithPath: dir).appendingPathComponent("index.swift").path
    if FileManager.default.fileExists(atPath: packageSwift) { return [dir] }
    if FileManager.default.fileExists(atPath: indexSwift) { return [indexSwift] }
    if FileManager.default.fileExists(atPath: indexTs) {
        return [indexTs]
    }
    if FileManager.default.fileExists(atPath: indexJs) {
        return [indexJs]
    }
    return nil
}

private func collectAutoExtensionEntries(dir: String) -> [String] {
    guard FileManager.default.fileExists(atPath: dir) else { return [] }
    let ig = IgnoreMatcher()
    addIgnoreRules(ig, dir: dir, rootDir: dir)

    var entries: [String] = []
    guard let dirEntries = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey], options: []) else {
        return entries
    }

    for entry in dirEntries {
        let name = entry.lastPathComponent
        if name.hasPrefix(".") || name == "node_modules" { continue }
        let fullPath = entry.path
        var isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        var isFile = (try? entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
        if (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false {
            var dirFlag: ObjCBool = false
            if FileManager.default.fileExists(atPath: fullPath, isDirectory: &dirFlag) {
                isDir = dirFlag.boolValue
                isFile = !dirFlag.boolValue
            } else {
                continue
            }
        }

        let relative = toPosixPath(URL(fileURLWithPath: fullPath).path.replacingOccurrences(of: dir + "/", with: ""))
        let ignorePath = isDir ? relative + "/" : relative
        if ig.ignores(ignorePath) { continue }

        if isFile && (name.hasSuffix(".ts") || name.hasSuffix(".js") || name.hasSuffix(".swift")) {
            entries.append(fullPath)
        } else if isDir, let resolved = resolveExtensionEntries(fullPath) {
            entries.append(contentsOf: resolved)
        }
    }

    return entries
}

private func collectResourceFiles(dir: String, resourceType: ResourceType) -> [String] {
    switch resourceType {
    case .skills:
        return collectSkillEntries(dir: dir)
    case .extensions:
        return collectAutoExtensionEntries(dir: dir)
    case .prompts:
        return collectFiles(dir: dir, filePattern: { $0.hasSuffix(".md") })
    case .themes:
        return collectFiles(dir: dir, filePattern: { $0.hasSuffix(".json") })
    }
}

private func resourcePathRelativeToBase(_ path: String, baseDir: String) -> String {
    let prefix = baseDir.hasSuffix("/") ? baseDir : baseDir + "/"
    if path.hasPrefix(prefix) { return toPosixPath(String(path.dropFirst(prefix.count))) }
    // Directory enumeration can return the real path of a symlinked package root.
    let root = resolveRealPath(baseDir)
    let realPrefix = root.hasSuffix("/") ? root : root + "/"
    let realPath = resolveRealPath(path)
    if realPath.hasPrefix(realPrefix) { return toPosixPath(String(realPath.dropFirst(realPrefix.count))) }
    return toPosixPath(path)
}

private func matchesAnyPattern(filePath: String, patterns: [String], baseDir: String) -> Bool {
    let rel = resourcePathRelativeToBase(filePath, baseDir: baseDir)
    let name = URL(fileURLWithPath: filePath).lastPathComponent
    let isSkillFile = name == "SKILL.md"
    let parentDir = isSkillFile ? URL(fileURLWithPath: filePath).deletingLastPathComponent().path : nil
    let parentRel = parentDir.map { resourcePathRelativeToBase($0, baseDir: baseDir) }
    let parentName = isSkillFile ? URL(fileURLWithPath: parentDir!).lastPathComponent : nil

    return patterns.contains { rawPattern in
        let pattern = normalizeResourcePattern(rawPattern)
        return matchesGlob(rel, pattern) || matchesGlob(name, pattern) || matchesGlob(filePath, pattern) || (isSkillFile && (
            matchesGlob(parentRel ?? "", pattern) || matchesGlob(parentName ?? "", pattern) || matchesGlob(parentDir ?? "", pattern)
        ))
    }
}

private func normalizeResourcePattern(_ pattern: String) -> String {
    let homeDir = ProcessInfo.processInfo.environment["HOME"] ?? getHomeDir()
    if pattern == "~" { return toPosixPath(homeDir) }
    if pattern.hasPrefix("~/") {
        return toPosixPath(URL(fileURLWithPath: homeDir).appendingPathComponent(String(pattern.dropFirst(2))).standardized.path)
    }
    return toPosixPath(pattern)
}

private func normalizeExactPattern(_ pattern: String) -> String {
    if pattern.hasPrefix("./") || pattern.hasPrefix(".\\") {
        return normalizeResourcePattern(String(pattern.dropFirst(2)))
    }
    return normalizeResourcePattern(pattern)
}

private func matchesAnyExactPattern(filePath: String, patterns: [String], baseDir: String) -> Bool {
    guard !patterns.isEmpty else { return false }
    let rel = resourcePathRelativeToBase(filePath, baseDir: baseDir)
    let name = URL(fileURLWithPath: filePath).lastPathComponent
    let isSkillFile = name == "SKILL.md"
    let parentDir = isSkillFile ? URL(fileURLWithPath: filePath).deletingLastPathComponent().path : nil
    let parentRel = parentDir.map { resourcePathRelativeToBase($0, baseDir: baseDir) }

    return patterns.contains { pattern in
        let normalized = normalizeExactPattern(pattern)
        if normalized == rel || normalized == filePath { return true }
        if isSkillFile {
            return normalized == parentRel || normalized == parentDir
        }
        return false
    }
}

// Upstream v0.99.1 package-manager.ts: a project +, -, or ! match overrides the user setting.
func resolveBuiltinExtension(path: String, globalEntries: [String], projectEntries: [String],
                             globalBaseDir: String, projectBaseDir: String) -> ResolvedResource {
    let projectEnabled = applyAutoloadDisabledPatterns(
        allPaths: [path], patterns: getOverridePatterns(projectEntries), baseDir: projectBaseDir
    ).first?.enabled
    return ResolvedResource(path: path,
        enabled: projectEnabled ?? isEnabledByOverrides(filePath: path,
            patterns: globalEntries, baseDir: globalBaseDir),
        metadata: PathMetadata(source: "builtin", scope: projectEnabled == nil ? "user" : "project", origin: "top-level"))
}

private func getOverridePatterns(_ entries: [String]) -> [String] {
    entries.filter { $0.hasPrefix("!") || $0.hasPrefix("+") || $0.hasPrefix("-") }
}

private func applyAutoloadDisabledPatterns(
    allPaths: [String], patterns: [String], baseDir: String
) -> [(path: String, enabled: Bool)] {
    var result: [(path: String, enabled: Bool)] = []
    var indices: [String: Int] = [:]
    for pattern in patterns {
        let exact = pattern.hasPrefix("+") || pattern.hasPrefix("-")
        let target = exact || pattern.hasPrefix("!") ? String(pattern.dropFirst()) : pattern
        let enabled = !pattern.hasPrefix("-") && !pattern.hasPrefix("!")
        for path in allPaths {
            let matches = exact
                ? matchesAnyExactPattern(filePath: path, patterns: [target], baseDir: baseDir)
                : matchesAnyPattern(filePath: path, patterns: [target], baseDir: baseDir)
            guard matches else { continue }
            if let index = indices[path] {
                result[index].enabled = enabled
            } else {
                indices[path] = result.count
                result.append((path, enabled))
            }
        }
    }
    return result
}

private func isEnabledByOverrides(filePath: String, patterns: [String], baseDir: String) -> Bool {
    let overrides = getOverridePatterns(patterns)
    let excludes = overrides.filter { $0.hasPrefix("!") }.map { String($0.dropFirst()) }
    let forceIncludes = overrides.filter { $0.hasPrefix("+") }.map { String($0.dropFirst()) }
    let forceExcludes = overrides.filter { $0.hasPrefix("-") }.map { String($0.dropFirst()) }

    var enabled = true
    if !excludes.isEmpty && matchesAnyPattern(filePath: filePath, patterns: excludes, baseDir: baseDir) {
        enabled = false
    }
    if !forceIncludes.isEmpty && matchesAnyExactPattern(filePath: filePath, patterns: forceIncludes, baseDir: baseDir) {
        enabled = true
    }
    if !forceExcludes.isEmpty && matchesAnyExactPattern(filePath: filePath, patterns: forceExcludes, baseDir: baseDir) {
        enabled = false
    }
    return enabled
}

private func applyPatterns(allPaths: [String], patterns: [String], baseDir: String) -> Set<String> {
    var includes: [String] = []
    var excludes: [String] = []
    var forceIncludes: [String] = []
    var forceExcludes: [String] = []

    for pattern in patterns {
        if pattern.hasPrefix("+") {
            forceIncludes.append(String(pattern.dropFirst()))
        } else if pattern.hasPrefix("-") {
            forceExcludes.append(String(pattern.dropFirst()))
        } else if pattern.hasPrefix("!") {
            excludes.append(String(pattern.dropFirst()))
        } else {
            includes.append(pattern)
        }
    }

    var result: [String]
    if includes.isEmpty {
        result = allPaths
    } else {
        result = allPaths.filter { matchesAnyPattern(filePath: $0, patterns: includes, baseDir: baseDir) }
    }

    if !excludes.isEmpty {
        result = result.filter { !matchesAnyPattern(filePath: $0, patterns: excludes, baseDir: baseDir) }
    }

    if !forceIncludes.isEmpty {
        for file in allPaths where !result.contains(file) {
            if matchesAnyExactPattern(filePath: file, patterns: forceIncludes, baseDir: baseDir) {
                result.append(file)
            }
        }
    }

    if !forceExcludes.isEmpty {
        result = result.filter { !matchesAnyExactPattern(filePath: $0, patterns: forceExcludes, baseDir: baseDir) }
    }

    return Set(result)
}

private extension Settings {
    func paths(for resourceType: ResourceType) -> [String] {
        switch resourceType {
        case .extensions:
            return extensions ?? []
        case .skills:
            return skillPaths ?? []
        case .prompts:
            return prompts ?? []
        case .themes:
            return themes ?? []
        }
    }
}

private extension PackageFilter {
    func patterns(for resourceType: ResourceType) -> [String]? {
        switch resourceType {
        case .extensions:
            return extensions
        case .skills:
            return skills
        case .prompts:
            return prompts
        case .themes:
            return themes
        }
    }
}

private func isOverridePattern(_ value: String) -> Bool {
    value.hasPrefix("!") || value.hasPrefix("+") || value.hasPrefix("-")
}

/// Discover visible paths in lexical order without following directory symlinks.
func expandPackageGlob(_ pattern: String, root: String) -> [String] {
    let components = pattern.split(separator: "/").map(String.init).filter { $0 != "." }
    let requiresDirectory = pattern.hasSuffix("/")
    let base = URL(fileURLWithPath: pattern.hasPrefix("/") ? "/" : root)
    let manager = FileManager.default
    var matches: Set<String> = []
    func walk(_ path: URL, _ index: Int) {
        if index == components.count {
            var isDirectory: ObjCBool = false
            if manager.fileExists(atPath: path.path, isDirectory: &isDirectory), !requiresDirectory || isDirectory.boolValue {
                matches.insert(path.standardized.path)
            }
            return
        }
        let values = try? path.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values?.isSymbolicLink != true, values?.isDirectory == true else { return }
        let component = components[index]
        if component == ".." {
            walk(path.deletingLastPathComponent(), index + 1)
            return
        }
        guard !component.hasPrefix(".") else { return }
        if component == "**" { walk(path, index + 1) }
        let children = (try? manager.contentsOfDirectory(at: path, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])) ?? []
        for child in children where !child.lastPathComponent.hasPrefix(".") {
            if component == "**" {
                walk(child, index + 1)
                walk(child, index)
            } else if matchesGlob(child.lastPathComponent, component) {
                walk(child, index + 1)
            }
        }
    }
    walk(base, 0)
    return matches.sorted()
}
