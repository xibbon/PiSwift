import Foundation
import Testing
import TestEnvironmentSupport
@testable import PiSwiftCodingAgent

// MARK: - Helper functions

private func isEnabled(_ r: ResolvedResource, _ pathMatch: String, matchFn: MatchMode = .endsWith) -> Bool {
    switch matchFn {
    case .endsWith:
        return r.path.hasSuffix(pathMatch) && r.enabled
    case .includes:
        return r.path.contains(pathMatch) && r.enabled
    }
}

private func isDisabled(_ r: ResolvedResource, _ pathMatch: String, matchFn: MatchMode = .endsWith) -> Bool {
    switch matchFn {
    case .endsWith:
        return r.path.hasSuffix(pathMatch) && !r.enabled
    case .includes:
        return r.path.contains(pathMatch) && !r.enabled
    }
}

private enum MatchMode {
    case endsWith
    case includes
}

// MARK: - Test fixture

private enum TestCommandError: Error {
    case unavailable
}

private final class PackageManagerTestFixture {
    let tempDir: String
    let agentDir: String
    let settingsManager: SettingsManager
    let packageManager: DefaultPackageManager
    let previousHome: String?

    init() throws {
        let uuid = UUID().uuidString
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("pm-test-\(uuid)")
            .path

        agentDir = URL(fileURLWithPath: tempDir).appendingPathComponent("agent").path

        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: agentDir, withIntermediateDirectories: true)

        // Isolate `$HOME` so the package manager's auto-discovery of `~/.agents/skills`
        // doesn't leak the developer's locally-installed skills into tests. Mirrors upstream
        // `process.env.HOME` isolation in vitest setup. Use a dedicated `home` subdirectory
        // (NOT `tempDir` itself) so tests that create `tempDir/.agents/skills/` for ancestor-
        // walk fixtures don't accidentally double as the fake user home.
        previousHome = ProcessInfo.processInfo.environment["HOME"]
        let fakeHome = URL(fileURLWithPath: tempDir).appendingPathComponent("home").path
        try FileManager.default.createDirectory(atPath: fakeHome, withIntermediateDirectories: true)
        setenv("HOME", fakeHome, 1)

        settingsManager = SettingsManager.inMemory()
        packageManager = DefaultPackageManager(cwd: tempDir, agentDir: agentDir, settingsManager: settingsManager)
        // Use the existing command seam to prevent credential prompts and npm runs.
        packageManager.setCommandRunnerForTests { _, _, _ in
            throw TestCommandError.unavailable
        }
    }

    deinit {
        try? FileManager.default.removeItem(atPath: tempDir)
        if let previousHome {
            setenv("HOME", previousHome, 1)
        } else {
            unsetenv("HOME")
        }
    }

    func createDir(_ relativePath: String) throws -> String {
        let path = URL(fileURLWithPath: tempDir).appendingPathComponent(relativePath).path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func createAgentDir(_ relativePath: String) throws -> String {
        let path = URL(fileURLWithPath: agentDir).appendingPathComponent(relativePath).path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func writeFile(_ relativePath: String, content: String) throws -> String {
        let path = URL(fileURLWithPath: tempDir).appendingPathComponent(relativePath).path
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try content.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    func writeAgentFile(_ relativePath: String, content: String) throws -> String {
        let path = URL(fileURLWithPath: agentDir).appendingPathComponent(relativePath).path
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try content.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }
}

// MARK: - Event collector for progress callback tests

private final class EventCollector: @unchecked Sendable {
    private var _events: [ProgressEvent] = []
    private let lock = NSLock()

    var events: [ProgressEvent] {
        lock.lock()
        defer { lock.unlock() }
        return _events
    }

    func append(_ event: ProgressEvent) {
        lock.lock()
        defer { lock.unlock() }
        _events.append(event)
    }
}

private final class CommandRecorder: @unchecked Sendable {
    private var _calls: [(command: String, args: [String], cwd: String)] = []
    private let lock = NSLock()

    var calls: [(command: String, args: [String], cwd: String)] {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    func append(command: String, args: [String], cwd: String) {
        lock.lock()
        defer { lock.unlock() }
        _calls.append((command, args, cwd))
    }
}

// MARK: - resolve tests

@Test(.processEnvironment, .timeLimit(.minutes(1))) func resolveReturnsEmptyPathsWhenNoSourcesConfigured() async throws {
    let fixture = try PackageManagerTestFixture()
    let result = try await fixture.packageManager.resolve()
    #expect(result.extensions.isEmpty)
    #expect(result.skills.isEmpty)
    #expect(result.prompts.isEmpty)
    #expect(result.themes.isEmpty)
}

@Test(.processEnvironment, .timeLimit(.minutes(1)), arguments: ["/", "/..", "/../..", "/./", "///"])
func resolveTerminatesAtFilesystemRoot(cwd: String) async throws {
    let fixture = try PackageManagerTestFixture()
    let extPath = try fixture.writeAgentFile("extensions/root-test.ts", content: "export default function() {}")
    let expectedPath = URL(fileURLWithPath: extPath).resolvingSymlinksInPath().path
    let manager = DefaultPackageManager(cwd: cwd, agentDir: fixture.agentDir, settingsManager: fixture.settingsManager)

    let result = try await manager.resolve()
    #expect(result.extensions.contains {
        URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == expectedPath && $0.enabled
    })
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func resolveLocalExtensionPathsFromSettings() async throws {
    let fixture = try PackageManagerTestFixture()
    let extPath = try fixture.writeAgentFile("extensions/my-extension.ts", content: "export default function() {}")
    fixture.settingsManager.setExtensionPaths(["extensions/my-extension.ts"])

    let result = try await fixture.packageManager.resolve()
    #expect(result.extensions.contains { $0.path == extPath && $0.enabled })
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func resolveProjectPathsRelativeToPi() async throws {
    let fixture = try PackageManagerTestFixture()
    let extPath = try fixture.writeFile(".pi/extensions/project-ext.ts", content: "export default function() {}")
    fixture.settingsManager.setProjectExtensionPaths(["extensions/project-ext.ts"])

    let result = try await fixture.packageManager.resolve()
    #expect(result.extensions.contains { $0.path == extPath && $0.enabled })
}


// MARK: - resolveExtensionSources tests

@Test(.processEnvironment, .timeLimit(.minutes(1))) func resolveExtensionSourcesResolvesLocalPaths() async throws {
    let fixture = try PackageManagerTestFixture()
    let extPath = try fixture.writeFile("ext.ts", content: "export default function() {}")

    // Pass relative path since resolveExtensionSources resolves relative to cwd
    let result = try await fixture.packageManager.resolveExtensionSources(["ext.ts"])
    #expect(result.extensions.contains { $0.path == extPath && $0.enabled })
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func resolveExtensionSourcesHandlesDirectoriesWithPiManifest() async throws {
    let fixture = try PackageManagerTestFixture()
    _ = try fixture.createDir("my-package")

    let manifestContent = """
    {
        "name": "my-package",
        "pi": {
            "extensions": ["./src/index.ts"],
            "skills": ["./skills"]
        }
    }
    """
    _ = try fixture.writeFile("my-package/package.json", content: manifestContent)
    _ = try fixture.writeFile("my-package/src/index.ts", content: "export default function() {}")
    _ = try fixture.writeFile(
        "my-package/skills/my-skill/SKILL.md",
        content: "---\nname: my-skill\ndescription: Test\n---\nContent"
    )

    let result = try await fixture.packageManager.resolveExtensionSources(["my-package"])
    #expect(result.extensions.contains { $0.path.hasSuffix("src/index.ts") && $0.enabled })
    #expect(result.skills.contains { $0.path.hasSuffix("my-skill/SKILL.md") && $0.enabled })
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func malformedManifestResourceArraysDoNotAbortPackageResolution() async throws {
    let fixture = try PackageManagerTestFixture()
    _ = try fixture.createDir("malformed-package")
    let manifestContent = """
    {
        "name": "malformed-package",
        "pi": {
            "extensions": ["./extensions/main.ts"],
            "skills": [42, "./skills"],
            "prompts": {"path": "./prompts"},
            "themes": "./themes"
        }
    }
    """
    _ = try fixture.writeFile("malformed-package/package.json", content: manifestContent)
    _ = try fixture.writeFile("malformed-package/extensions/main.ts", content: "export default function() {}")

    let result = try await fixture.packageManager.resolveExtensionSources(["malformed-package"])
    #expect(result.extensions.contains { $0.path.hasSuffix("extensions/main.ts") && $0.enabled })
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func resolveExtensionSourcesHandlesAutoDiscoveryLayout() async throws {
    let fixture = try PackageManagerTestFixture()
    _ = try fixture.createDir("auto-pkg")
    _ = try fixture.writeFile("auto-pkg/extensions/main.ts", content: "export default function() {}")
    _ = try fixture.writeFile("auto-pkg/themes/dark.json", content: "{}")

    let result = try await fixture.packageManager.resolveExtensionSources(["auto-pkg"])
    #expect(result.extensions.contains { $0.path.hasSuffix("main.ts") && $0.enabled })
    #expect(result.themes.contains { $0.path.hasSuffix("dark.json") && $0.enabled })
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func autoDiscoveryScansAncestorAgentsSkillsUpToGitRoot() async throws {
    let fixture = try PackageManagerTestFixture()
    let repoRoot = URL(fileURLWithPath: fixture.tempDir).appendingPathComponent("repo").path
    let nestedCwd = URL(fileURLWithPath: repoRoot).appendingPathComponent("packages").appendingPathComponent("feature").path
    try FileManager.default.createDirectory(atPath: nestedCwd, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: URL(fileURLWithPath: repoRoot).appendingPathComponent(".git").path, withIntermediateDirectories: true)

    let aboveRepoSkill = URL(fileURLWithPath: fixture.tempDir)
        .appendingPathComponent(".agents").appendingPathComponent("skills").appendingPathComponent("above-repo").appendingPathComponent("SKILL.md").path
    try FileManager.default.createDirectory(
        atPath: URL(fileURLWithPath: aboveRepoSkill).deletingLastPathComponent().path,
        withIntermediateDirectories: true
    )
    try "---\nname: above-repo\ndescription: above\n---\n".write(toFile: aboveRepoSkill, atomically: true, encoding: .utf8)

    let repoRootSkill = URL(fileURLWithPath: repoRoot)
        .appendingPathComponent(".agents").appendingPathComponent("skills").appendingPathComponent("repo-root").appendingPathComponent("SKILL.md").path
    try FileManager.default.createDirectory(
        atPath: URL(fileURLWithPath: repoRootSkill).deletingLastPathComponent().path,
        withIntermediateDirectories: true
    )
    try "---\nname: repo-root\ndescription: repo\n---\n".write(toFile: repoRootSkill, atomically: true, encoding: .utf8)

    let nestedSkill = URL(fileURLWithPath: repoRoot)
        .appendingPathComponent("packages").appendingPathComponent(".agents").appendingPathComponent("skills").appendingPathComponent("nested").appendingPathComponent("SKILL.md").path
    try FileManager.default.createDirectory(
        atPath: URL(fileURLWithPath: nestedSkill).deletingLastPathComponent().path,
        withIntermediateDirectories: true
    )
    try "---\nname: nested\ndescription: nested\n---\n".write(toFile: nestedSkill, atomically: true, encoding: .utf8)

    let manager = DefaultPackageManager(cwd: nestedCwd, agentDir: fixture.agentDir, settingsManager: fixture.settingsManager)
    let result = try await manager.resolve()

    let repoRootSkillResolved = URL(fileURLWithPath: repoRootSkill).resolvingSymlinksInPath().path
    let nestedSkillResolved = URL(fileURLWithPath: nestedSkill).resolvingSymlinksInPath().path
    let aboveRepoSkillResolved = URL(fileURLWithPath: aboveRepoSkill).resolvingSymlinksInPath().path
    #expect(result.skills.contains { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == repoRootSkillResolved && $0.enabled })
    #expect(result.skills.contains { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == nestedSkillResolved && $0.enabled })
    #expect(!result.skills.contains { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == aboveRepoSkillResolved })
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func autoDiscoveryScansAncestorAgentsSkillsWithoutGitRepo() async throws {
    let fixture = try PackageManagerTestFixture()
    let nonRepoRoot = URL(fileURLWithPath: fixture.tempDir).appendingPathComponent("non-repo").path
    let nestedCwd = URL(fileURLWithPath: nonRepoRoot).appendingPathComponent("a").appendingPathComponent("b").path
    try FileManager.default.createDirectory(atPath: nestedCwd, withIntermediateDirectories: true)

    let rootSkill = URL(fileURLWithPath: nonRepoRoot)
        .appendingPathComponent(".agents").appendingPathComponent("skills").appendingPathComponent("root").appendingPathComponent("SKILL.md").path
    try FileManager.default.createDirectory(
        atPath: URL(fileURLWithPath: rootSkill).deletingLastPathComponent().path,
        withIntermediateDirectories: true
    )
    try "---\nname: root\ndescription: root\n---\n".write(toFile: rootSkill, atomically: true, encoding: .utf8)

    let middleSkill = URL(fileURLWithPath: nonRepoRoot)
        .appendingPathComponent("a").appendingPathComponent(".agents").appendingPathComponent("skills").appendingPathComponent("middle").appendingPathComponent("SKILL.md").path
    try FileManager.default.createDirectory(
        atPath: URL(fileURLWithPath: middleSkill).deletingLastPathComponent().path,
        withIntermediateDirectories: true
    )
    try "---\nname: middle\ndescription: middle\n---\n".write(toFile: middleSkill, atomically: true, encoding: .utf8)

    let manager = DefaultPackageManager(cwd: nestedCwd, agentDir: fixture.agentDir, settingsManager: fixture.settingsManager)
    let result = try await manager.resolve()
    let rootSkillResolved = URL(fileURLWithPath: rootSkill).resolvingSymlinksInPath().path
    let middleSkillResolved = URL(fileURLWithPath: middleSkill).resolvingSymlinksInPath().path
    #expect(result.skills.contains { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == rootSkillResolved && $0.enabled })
    #expect(result.skills.contains { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == middleSkillResolved && $0.enabled })
}

// MARK: - progress callback tests

@Test(.processEnvironment, .timeLimit(.minutes(1))) func progressCallbackEmitsEvents() async throws {
    let fixture = try PackageManagerTestFixture()
    let collector = EventCollector()
    fixture.packageManager.setProgressCallback { event in
        collector.append(event)
    }

    let _ = try fixture.writeFile("ext.ts", content: "export default function() {}")

    // Local paths don't trigger install progress
    _ = try await fixture.packageManager.resolveExtensionSources(["ext.ts"])

    // For local paths, no events are emitted
    #expect(collector.events.isEmpty)
}

// MARK: - source parsing tests

@Test(.processEnvironment, .timeLimit(.minutes(1))) func sourceParsingEmitsProgressEventsOnInstallAttempt() async throws {
    let fixture = try PackageManagerTestFixture()
    let collector = EventCollector()
    fixture.packageManager.setProgressCallback { event in
        collector.append(event)
    }

    // Use public install method which emits progress events
    do {
        try await fixture.packageManager.install("npm:nonexistent-package@1.0.0")
    } catch {
        // Expected to fail - package doesn't exist
    }

    // Should have emitted start event before failure
    #expect(collector.events.contains { $0.type == "start" && $0.action == "install" })
    // Should have emitted error event
    #expect(collector.events.contains { $0.type == "error" })
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func sourceParsingRecognizesGithubURLsWithoutGitPrefix() async throws {
    let fixture = try PackageManagerTestFixture()
    let collector = EventCollector()
    fixture.packageManager.setProgressCallback { event in
        collector.append(event)
    }

    // This should be parsed as a git source, not throw "unsupported"
    do {
        try await fixture.packageManager.install("https://github.com/nonexistent/repo")
    } catch {
        // Expected to fail - repo doesn't exist
    }

    // Should have attempted clone, not thrown unsupported error
    #expect(collector.events.contains { $0.type == "start" && $0.action == "install" })
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func addSourceToSettingsNormalizesLocalUserPackageWithDotPrefix() async throws {
    let fixture = try PackageManagerTestFixture()
    _ = try fixture.createDir("local-package")

    let added = fixture.packageManager.addSourceToSettings("local-package", local: false)
    #expect(added)

    let packages = fixture.settingsManager.getGlobalSettings().packages
    #expect(packages?.count == 1)
    if case .simple(let source)? = packages?.first {
        #expect(source == "../local-package")
    } else {
        Issue.record("Expected a simple package source")
    }
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func addSourceToSettingsNormalizesLocalProjectPackageWithDotPrefix() async throws {
    let fixture = try PackageManagerTestFixture()
    _ = try fixture.createDir("project-local")

    let added = fixture.packageManager.addSourceToSettings("project-local", local: true)
    #expect(added)

    let packages = fixture.settingsManager.getProjectSettings().packages
    #expect(packages?.count == 1)
    if case .simple(let source)? = packages?.first {
        #expect(source == "../project-local")
    } else {
        Issue.record("Expected a simple package source")
    }
}

// MARK: - Git URL parsing tests

@Test(.processEnvironment, .timeLimit(.minutes(1))) func parseSourceSupportsProtocolGitUrls() async throws {
    let fixture = try PackageManagerTestFixture()
    let parsed = fixture.packageManager.parseSource("ssh://git@github.com/user/repo")
    if case .git(let git) = parsed {
        #expect(git.host == "github.com")
        #expect(git.path == "user/repo")
        #expect(git.repo == "ssh://git@github.com/user/repo")
    } else {
        Issue.record("Expected git source")
    }
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func parseSourceSupportsGitPrefixShorthandUrls() async throws {
    let fixture = try PackageManagerTestFixture()
    let parsed = fixture.packageManager.parseSource("git:git@github.com:user/repo")
    if case .git(let git) = parsed {
        #expect(git.host == "github.com")
        #expect(git.path == "user/repo")
        #expect(git.repo == "git@github.com:user/repo")
        #expect(git.ref == nil)
        #expect(git.pinned == false)
    } else {
        Issue.record("Expected git source")
    }
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func parseSourceSupportsGitPrefixShorthandWithRef() async throws {
    let fixture = try PackageManagerTestFixture()
    let parsed = fixture.packageManager.parseSource("git:git@github.com:user/repo@v1.0.0")
    if case .git(let git) = parsed {
        #expect(git.host == "github.com")
        #expect(git.path == "user/repo")
        #expect(git.repo == "git@github.com:user/repo")
        #expect(git.ref == "v1.0.0")
        #expect(git.pinned == true)
    } else {
        Issue.record("Expected git source")
    }
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func parseSourceRejectsShorthandWithoutGitPrefix() async throws {
    let fixture = try PackageManagerTestFixture()
    let parsed = fixture.packageManager.parseSource("git@github.com:user/repo.git")
    if case .local(let local) = parsed {
        #expect(local.path == "git@github.com:user/repo.git")
    } else {
        Issue.record("Expected local source")
    }

    let shorthand = fixture.packageManager.parseSource("github.com/user/repo")
    if case .local(let local) = shorthand {
        #expect(local.path == "github.com/user/repo")
    } else {
        Issue.record("Expected local source")
    }
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func packageIdentityNormalizesGitUrls() async throws {
    let fixture = try PackageManagerTestFixture()
    let sshIdentity = fixture.packageManager.getPackageIdentity("git:git@github.com:user/repo")
    let httpsIdentity = fixture.packageManager.getPackageIdentity("https://github.com/user/repo")
    #expect(sshIdentity == httpsIdentity)
    #expect(sshIdentity == "git:github.com/user/repo")
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func packageIdentityIgnoresRefs() async throws {
    let fixture = try PackageManagerTestFixture()
    let withRef = fixture.packageManager.getPackageIdentity("git:git@github.com:user/repo@v1.0.0")
    let withoutRef = fixture.packageManager.getPackageIdentity("git:git@github.com:user/repo")
    #expect(withRef == withoutRef)
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func parseSourceSupportsEnterpriseHosts() async throws {
    let fixture = try PackageManagerTestFixture()
    let parsed = fixture.packageManager.parseSource("git:github.tools.sap/agent-dev/sap-pie@v1")
    if case .git(let git) = parsed {
        #expect(git.host == "github.tools.sap")
        #expect(git.path == "agent-dev/sap-pie")
        #expect(git.ref == "v1")
        #expect(git.repo == "https://github.tools.sap/agent-dev/sap-pie")
        #expect(git.pinned == true)
    } else {
        Issue.record("Expected git source")
    }
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func sshInstallEmitsStartEvent() async throws {
    let fixture = try PackageManagerTestFixture()
    let collector = EventCollector()
    fixture.packageManager.setProgressCallback { event in
        collector.append(event)
    }

    do {
        try await fixture.packageManager.install("git:git@github.com:nonexistent/repo")
    } catch {
        // Expected to fail
    }

    #expect(collector.events.contains { $0.type == "start" && $0.action == "install" })
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func sshProtocolInstallEmitsStartEvent() async throws {
    let fixture = try PackageManagerTestFixture()
    let collector = EventCollector()
    fixture.packageManager.setProgressCallback { event in
        collector.append(event)
    }

    do {
        try await fixture.packageManager.install("ssh://git@github.com/nonexistent/repo")
    } catch {
        // Expected to fail
    }

    #expect(collector.events.contains { $0.type == "start" && $0.action == "install" })
}

// MARK: - pattern filtering in pi manifest tests

// package-manager.test.ts:1616, with all resource types and a + override.
@Test(.processEnvironment, .timeLimit(.minutes(1)), arguments: ["extensions", "skills", "prompts", "themes"])
func c1cPackageFiltersExpandTilde(_ resourceType: String) async throws {
    let fixture = try PackageManagerTestFixture()
    let homePath = URL(fileURLWithPath: fixture.tempDir).appendingPathComponent("home").path
    let homePointer = try #require(realpath(homePath, nil))
    let canonicalHome = String(cString: homePointer)
    free(homePointer)
    setenv("HOME", canonicalHome, 1)
    let directory = "home/extra/\(resourceType)"
    var paths: [String: String] = [:]
    for name in ["keep", "glob-excluded", "exact-excluded"] {
        let file: String
        switch resourceType {
        case "skills": file = "\(name)/SKILL.md"
        case "extensions": file = "\(name).ts"
        case "themes": file = "\(name).json"
        default: file = "\(name).md"
        }
        let path = try fixture.writeFile("\(directory)/\(file)", content: "---\nname: \(name)\ndescription: \(name)\n---\n")
        let filePointer = try #require(realpath(path, nil))
        paths[name] = String(cString: filePointer)
        free(filePointer)
    }
    let absoluteDirectory = URL(fileURLWithPath: fixture.tempDir).appendingPathComponent(directory).path
    let tildeDirectory = "~/extra/\(resourceType)"
    let exactName = resourceType == "skills" ? "exact-excluded" : URL(fileURLWithPath: paths["exact-excluded"]!).lastPathComponent
    let globName = resourceType == "skills" ? "glob-excluded" : URL(fileURLWithPath: paths["glob-excluded"]!).lastPathComponent

    func setPaths(_ entries: [String]) {
        switch resourceType {
        case "extensions": fixture.settingsManager.setExtensionPaths(entries)
        case "skills": fixture.settingsManager.setSkillPaths(entries)
        case "prompts": fixture.settingsManager.setPromptTemplatePaths(entries)
        default: fixture.settingsManager.setThemePaths(entries)
        }
    }
    func resources(_ result: ResolvedPaths) -> [ResolvedResource] {
        switch resourceType {
        case "extensions": result.extensions
        case "skills": result.skills
        case "prompts": result.prompts
        default: result.themes
        }
    }

    // Plain path loading uses the existing absolute-path seam. HOME is isolated by the fixture.
    let entries = [absoluteDirectory, "!\(tildeDirectory)/glob-*", "-\(tildeDirectory)/\(exactName)"]
    setPaths(entries)
    let excluded = resources(try await fixture.packageManager.resolve())
    #expect(excluded.map(\.path).sorted() == paths.values.sorted())
    #expect(excluded.contains { $0.path == paths["keep"] && $0.enabled })
    #expect(excluded.contains { $0.path == paths["glob-excluded"] && !$0.enabled })
    #expect(excluded.contains { $0.path == paths["exact-excluded"] && !$0.enabled })

    setPaths(entries + ["+\(tildeDirectory)/\(globName)"])
    let restored = resources(try await fixture.packageManager.resolve())
    #expect(restored.contains { $0.path == paths["glob-excluded"] && $0.enabled })
    #expect(restored.contains { $0.path == paths["exact-excluded"] && !$0.enabled })

    setPaths([absoluteDirectory, "\(tildeDirectory)/keep*"])
    let included = resources(try await fixture.packageManager.resolve())
    #expect(included.contains { $0.path == paths["keep"] && $0.enabled })
    #expect(included.contains { $0.path == paths["glob-excluded"] && !$0.enabled })
    #expect(included.contains { $0.path == paths["exact-excluded"] && !$0.enabled })
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func manifestSupportGlobPatternsInExtensions() async throws {
    let fixture = try PackageManagerTestFixture()
    _ = try fixture.createDir("manifest-pkg")
    _ = try fixture.writeFile("manifest-pkg/extensions/local.ts", content: "export default function() {}")
    _ = try fixture.writeFile("manifest-pkg/node_modules/dep/extensions/remote.ts", content: "export default function() {}")
    _ = try fixture.writeFile("manifest-pkg/node_modules/dep/extensions/skip.ts", content: "export default function() {}")
    let manifestContent = """
    {
        "name": "manifest-pkg",
        "pi": {
            "extensions": ["extensions", "node_modules/dep/extensions", "!**/skip.ts"]
        }
    }
    """
    _ = try fixture.writeFile("manifest-pkg/package.json", content: manifestContent)

    let result = try await fixture.packageManager.resolveExtensionSources(["manifest-pkg"])
    #expect(result.extensions.contains { isEnabled($0, "local.ts") })
    #expect(result.extensions.contains { isEnabled($0, "remote.ts") })
    #expect(!result.extensions.contains { $0.path.hasSuffix("skip.ts") })
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func manifestSupportGlobPatternsInSkills() async throws {
    let fixture = try PackageManagerTestFixture()
    _ = try fixture.createDir("skill-manifest-pkg")
    _ = try fixture.writeFile(
        "skill-manifest-pkg/skills/good-skill/SKILL.md",
        content: "---\nname: good-skill\ndescription: Good\n---\nContent"
    )
    _ = try fixture.writeFile(
        "skill-manifest-pkg/skills/bad-skill/SKILL.md",
        content: "---\nname: bad-skill\ndescription: Bad\n---\nContent"
    )
    let manifestContent = """
    {
        "name": "skill-manifest-pkg",
        "pi": {
            "skills": ["skills", "!**/bad-skill"]
        }
    }
    """
    _ = try fixture.writeFile("skill-manifest-pkg/package.json", content: manifestContent)

    let result = try await fixture.packageManager.resolveExtensionSources(["skill-manifest-pkg"])
    #expect(result.skills.contains { isEnabled($0, "good-skill", matchFn: .includes) })
    #expect(!result.skills.contains { $0.path.contains("bad-skill") })
}

// MARK: - multi-file extension discovery tests

@Test(.processEnvironment, .timeLimit(.minutes(1))) func multiFileExtensionDiscoveryOnlyLoadIndexTs() async throws {
    let fixture = try PackageManagerTestFixture()
    _ = try fixture.createDir("multifile-pkg")
    _ = try fixture.writeFile(
        "multifile-pkg/extensions/subagent/index.ts",
        content: """
        import { helper } from "./agents.js";
        export default function(api) { api.registerTool({ name: "test", description: "test", execute: async () => helper() }); }
        """
    )
    // Helper module (should NOT be loaded as standalone extension)
    _ = try fixture.writeFile(
        "multifile-pkg/extensions/subagent/agents.ts",
        content: "export function helper() { return \"helper\"; }"
    )
    // Top-level extension file (should be loaded)
    _ = try fixture.writeFile("multifile-pkg/extensions/standalone.ts", content: "export default function(api) {}")

    let result = try await fixture.packageManager.resolveExtensionSources(["multifile-pkg"])

    // Should find the index.ts and standalone.ts
    #expect(result.extensions.contains { $0.path.hasSuffix("subagent/index.ts") && $0.enabled })
    #expect(result.extensions.contains { $0.path.hasSuffix("standalone.ts") && $0.enabled })

    // Should NOT find agents.ts as a standalone extension
    #expect(!result.extensions.contains { $0.path.hasSuffix("agents.ts") })
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func multiFileExtensionDiscoveryHandlesMixedTopLevelAndSubdirs() async throws {
    let fixture = try PackageManagerTestFixture()
    _ = try fixture.createDir("mixed-pkg")

    // Top-level extension
    _ = try fixture.writeFile("mixed-pkg/extensions/simple.ts", content: "export default function(api) {}")

    // Subdirectory with index.ts + helpers
    _ = try fixture.writeFile(
        "mixed-pkg/extensions/complex/index.ts",
        content: "import { a } from './a.js'; export default function(api) {}"
    )
    _ = try fixture.writeFile("mixed-pkg/extensions/complex/a.ts", content: "export const a = 1;")
    _ = try fixture.writeFile("mixed-pkg/extensions/complex/b.ts", content: "export const b = 2;")

    let result = try await fixture.packageManager.resolveExtensionSources(["mixed-pkg"])

    // Should find simple.ts and complex/index.ts
    #expect(result.extensions.contains { $0.path.hasSuffix("simple.ts") && $0.enabled })
    #expect(result.extensions.contains { $0.path.hasSuffix("complex/index.ts") && $0.enabled })

    // Should NOT find helper modules
    #expect(!result.extensions.contains { $0.path.hasSuffix("complex/a.ts") })
    #expect(!result.extensions.contains { $0.path.hasSuffix("complex/b.ts") })

    // Total should be exactly 2
    #expect(result.extensions.filter { $0.enabled }.count == 2)
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func multiFileExtensionDiscoverySkipsSubdirsWithoutIndexOrManifest() async throws {
    let fixture = try PackageManagerTestFixture()
    _ = try fixture.createDir("no-entry-pkg")

    // Subdirectory with no index.ts and no manifest
    _ = try fixture.writeFile("no-entry-pkg/extensions/broken/helper.ts", content: "export const x = 1;")
    _ = try fixture.writeFile("no-entry-pkg/extensions/broken/another.ts", content: "export const y = 2;")

    // Valid top-level extension
    _ = try fixture.writeFile("no-entry-pkg/extensions/valid.ts", content: "export default function(api) {}")

    let result = try await fixture.packageManager.resolveExtensionSources(["no-entry-pkg"])

    // Should only find the valid top-level extension
    #expect(result.extensions.contains { $0.path.hasSuffix("valid.ts") && $0.enabled })
    #expect(result.extensions.filter { $0.enabled }.count == 1)
}

// MARK: - Package source metadata tests

@Test(.processEnvironment, .timeLimit(.minutes(1))) func resolvedResourcesContainCorrectMetadata() async throws {
    let fixture = try PackageManagerTestFixture()
    let extPath = try fixture.writeAgentFile("extensions/test.ts", content: "export default function() {}")
    fixture.settingsManager.setExtensionPaths(["extensions/test.ts"])

    let result = try await fixture.packageManager.resolve()
    let resource = result.extensions.first { $0.path == extPath }
    #expect(resource != nil)
    #expect(resource?.metadata.scope == "user")
    #expect(resource?.metadata.origin == "top-level")
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func projectResourcesHaveProjectScope() async throws {
    let fixture = try PackageManagerTestFixture()
    let extPath = try fixture.writeFile(".pi/extensions/project.ts", content: "export default function() {}")
    fixture.settingsManager.setProjectExtensionPaths(["extensions/project.ts"])

    let result = try await fixture.packageManager.resolve()
    let resource = result.extensions.first { $0.path == extPath }
    #expect(resource != nil)
    #expect(resource?.metadata.scope == "project")
}

// MARK: - Package resolution with packages tests

@Test(.processEnvironment, .timeLimit(.minutes(1))) func resolvePackagesFromSettingsWithManifest() async throws {
    let fixture = try PackageManagerTestFixture()
    _ = try fixture.createDir("test-package")
    _ = try fixture.writeFile("test-package/extensions/pkg-ext.ts", content: "export default function() {}")
    // Need a manifest for the package to be properly resolved
    let manifestContent = """
    {
        "name": "test-package",
        "pi": {
            "extensions": ["extensions/pkg-ext.ts"]
        }
    }
    """
    _ = try fixture.writeFile("test-package/package.json", content: manifestContent)

    fixture.settingsManager.setPackages([.simple("test-package")])

    let result = try await fixture.packageManager.resolve()
    #expect(result.extensions.contains { $0.path.hasSuffix("pkg-ext.ts") && $0.enabled })
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func offlineResolveSkipsMissingNpmPackageWithoutNetworkCommand() async throws {
    let fixture = try PackageManagerTestFixture()
    fixture.settingsManager.setProjectPackages([.simple("npm:missing-package")])
    let manager = DefaultPackageManager(
        cwd: fixture.tempDir,
        agentDir: fixture.agentDir,
        settingsManager: fixture.settingsManager,
        offline: true
    )
    let recorder = CommandRecorder()
    manager.setCommandRunnerForTests { command, args, cwd in
        recorder.append(command: command, args: args, cwd: cwd)
        return ExecResult(stdout: "", stderr: "", code: 0, killed: false)
    }

    let result = try await manager.resolve()
    #expect(result.extensions.isEmpty)
    #expect(recorder.calls.isEmpty)
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func offlineResolveUsesInstalledUnpinnedNpmPackageWithoutCheckingLatest() async throws {
    let fixture = try PackageManagerTestFixture()
    let packageRoot = try fixture.createDir(".pi/npm/node_modules/test-package")
    let manifestContent = """
    {
        "name": "test-package",
        "version": "1.0.0",
        "pi": {
            "extensions": ["extensions/pkg-ext.ts"]
        }
    }
    """
    try manifestContent.write(
        toFile: URL(fileURLWithPath: packageRoot).appendingPathComponent("package.json").path,
        atomically: true,
        encoding: .utf8
    )
    _ = try fixture.writeFile(".pi/npm/node_modules/test-package/extensions/pkg-ext.ts", content: "export default function() {}")
    fixture.settingsManager.setProjectPackages([.simple("npm:test-package")])
    let manager = DefaultPackageManager(
        cwd: fixture.tempDir,
        agentDir: fixture.agentDir,
        settingsManager: fixture.settingsManager,
        offline: true
    )
    let recorder = CommandRecorder()
    manager.setCommandRunnerForTests { command, args, cwd in
        recorder.append(command: command, args: args, cwd: cwd)
        return ExecResult(stdout: "9.9.9\n", stderr: "", code: 0, killed: false)
    }

    let result = try await manager.resolve()
    #expect(result.extensions.contains { $0.path.hasSuffix("pkg-ext.ts") && $0.enabled })
    #expect(recorder.calls.isEmpty)
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func offlineInstallAndUpdateRejectNetworkPackageOperations() async throws {
    let fixture = try PackageManagerTestFixture()
    let manager = DefaultPackageManager(
        cwd: fixture.tempDir,
        agentDir: fixture.agentDir,
        settingsManager: fixture.settingsManager,
        offline: true
    )
    let recorder = CommandRecorder()
    manager.setCommandRunnerForTests { command, args, cwd in
        recorder.append(command: command, args: args, cwd: cwd)
        return ExecResult(stdout: "", stderr: "", code: 0, killed: false)
    }

    do {
        try await manager.install("npm:test-package")
        Issue.record("Expected offline npm install to throw")
    } catch {
        #expect(error.localizedDescription.contains("Offline mode is enabled"))
    }

    do {
        try await manager.update(nil)
        Issue.record("Expected offline package update to throw")
    } catch {
        #expect(error.localizedDescription.contains("Offline mode is enabled"))
    }

    #expect(recorder.calls.isEmpty)
}

// MARK: - getInstalledPath tests

@Test(.processEnvironment, .timeLimit(.minutes(1))) func getInstalledPathReturnsNilForNonexistent() async throws {
    let fixture = try PackageManagerTestFixture()
    let path = fixture.packageManager.getInstalledPath("npm:nonexistent", scope: "user")
    #expect(path == nil)
}

// MARK: - Configured package filters and update checks

private func samePackagePath(_ lhs: String, _ rhs: String) -> Bool {
    URL(fileURLWithPath: lhs).resolvingSymlinksInPath().path == URL(fileURLWithPath: rhs).resolvingSymlinksInPath().path
}

// Upstream: should resolve autoload-disabled project package entries as deltas over global packages.
@Test(.processEnvironment, .timeLimit(.minutes(1)), arguments: [
    ("npm:pi-tools", "npm:pi-tools", "npm/node_modules/pi-tools"),
    ("npm:pi-tools@1.0.0", "npm:pi-tools", "npm/node_modules/pi-tools"),
    ("git:github.com/example/pi-tools@v1", "https://github.com/example/pi-tools.git", "git/github.com/example/pi-tools"),
    ("./pi-tools", "../agent/pi-tools", "pi-tools"),
])
func projectFilterUsesUserPackage(user: String, project: String, directory: String) async throws {
    let fixture = try PackageManagerTestFixture()
    _ = try fixture.createDir(".pi")
    _ = try fixture.writeAgentFile("\(directory)/package.json", content: #"{"version":"1.0.0"}"#)
    let foo = try fixture.writeAgentFile("\(directory)/extensions/foo.ts", content: "")
    let bar = try fixture.writeAgentFile("\(directory)/extensions/bar.ts", content: "")
    fixture.settingsManager.setPackages([.simple(user)])
    fixture.settingsManager.setProjectPackages([
        .filtered(.init(source: project, autoload: false, extensions: ["-extensions/foo.ts"])),
    ])
    let recorder = CommandRecorder()
    fixture.packageManager.setCommandRunnerForTests { command, args, cwd in
        recorder.append(command: command, args: args, cwd: cwd)
        throw TestCommandError.unavailable
    }

    let result = try await fixture.packageManager.resolve()
    #expect(result.installFailures.isEmpty)
    #expect(recorder.calls.isEmpty)
    #expect(result.extensions.count == 2)
    let overridden = try #require(result.extensions.first { samePackagePath($0.path, foo) })
    #expect(!overridden.enabled)
    #expect(overridden.metadata.scope == "project")
    #expect(overridden.metadata.source == project)
    let inherited = try #require(result.extensions.first { samePackagePath($0.path, bar) })
    #expect(inherited.enabled)
    #expect(inherited.metadata.scope == "user")
    #expect(inherited.metadata.source == user)
}

// Upstream: should resolve autoload-disabled package entries as positive-only without a global package.
@Test(.processEnvironment, .timeLimit(.minutes(1))) func relativeSourcesUseTheirOwnSettingsDirectories() async throws {
    let fixture = try PackageManagerTestFixture()
    let user = try fixture.writeAgentFile("tools/extensions/user.ts", content: "")
    let selected = try fixture.writeFile(".pi/tools/extensions/selected.ts", content: "")
    _ = try fixture.writeFile(".pi/tools/extensions/other.ts", content: "")
    _ = try fixture.writeFile(".pi/tools/skills/foo/SKILL.md", content: "# Foo")
    fixture.settingsManager.setPackages([.simple("./tools")])
    fixture.settingsManager.setProjectPackages([
        .filtered(.init(source: "./tools", autoload: false, extensions: ["+extensions/selected.ts"])),
    ])

    let result = try await fixture.packageManager.resolve()
    #expect(result.extensions.count == 2)
    #expect(result.extensions.contains { samePackagePath($0.path, user) && $0.enabled && $0.metadata.scope == "user" })
    #expect(result.extensions.contains { samePackagePath($0.path, selected) && $0.enabled && $0.metadata.scope == "project" })
    #expect(result.skills.isEmpty)
}

@Test(.processEnvironment, .timeLimit(.minutes(1)), arguments: [nil, true] as [Bool?])
func ordinaryProjectPackageOverridesUserPackage(autoload: Bool?) async throws {
    let fixture = try PackageManagerTestFixture()
    let source = "git:github.com/example/pi-tools"
    _ = try fixture.writeAgentFile("git/github.com/example/pi-tools/extensions/user.ts", content: "")
    let project = try fixture.writeFile(".pi/git/github.com/example/pi-tools/extensions/project.ts", content: "")
    fixture.settingsManager.setPackages([.simple(source)])
    fixture.settingsManager.setProjectPackages([.filtered(.init(source: source, autoload: autoload))])

    let result = try await fixture.packageManager.resolve()
    #expect(result.extensions.count == 1)
    let selected = try #require(result.extensions.first)
    #expect(samePackagePath(selected.path, project))
    #expect(result.extensions.first?.metadata.scope == "project")
    #expect(result.extensions.first?.enabled == true)
}

// Upstream: should not install or check autoload-disabled project deltas over user packages.
@Test(.processEnvironment, .timeLimit(.minutes(1))) func pinnedUserPackageIgnoresStaleProjectInstall() async throws {
    let fixture = try PackageManagerTestFixture()
    let manifest = #"{"name":"pi-tools","version":"1.0.0"}"#
    _ = try fixture.writeAgentFile("npm/node_modules/pi-tools/package.json", content: manifest)
    fixture.settingsManager.setPackages([.simple("npm:pi-tools@1.0.0")])
    fixture.settingsManager.setProjectPackages([
        .filtered(.init(source: "npm:pi-tools", autoload: false, extensions: ["-extensions/foo.ts"])),
    ])
    let recorder = CommandRecorder()
    fixture.packageManager.setCommandRunnerForTests { command, args, cwd in
        recorder.append(command: command, args: args, cwd: cwd)
        return ExecResult(stdout: "1.2.3", stderr: "", code: 0, killed: false)
    }

    try await fixture.packageManager.update(nil)
    try await fixture.packageManager.update("npm:pi-tools")
    #expect(!FileManager.default.fileExists(atPath: fixture.tempDir + "/.pi/npm"))
    let stale = try fixture.writeFile(".pi/npm/node_modules/pi-tools/package.json", content: manifest)
    let available = await fixture.packageManager.checkForAvailableUpdates()
    #expect(available.isEmpty)
    #expect(recorder.calls.isEmpty)
    #expect(try String(contentsOfFile: stale, encoding: .utf8) == manifest)
}

// Upstream: should update autoload-disabled project packages without a user package.
@Test(.processEnvironment, .timeLimit(.minutes(1))) func standaloneProjectPackageUpdatesInProjectScope() async throws {
    let fixture = try PackageManagerTestFixture()
    fixture.settingsManager.setProjectPackages([.filtered(.init(source: "npm:pi-tools", autoload: false))])
    let recorder = CommandRecorder()
    fixture.packageManager.setCommandRunnerForTests { command, args, cwd in
        recorder.append(command: command, args: args, cwd: cwd)
        return ExecResult(stdout: "", stderr: "", code: 0, killed: false)
    }

    try await fixture.packageManager.update(nil)
    #expect(recorder.calls.count == 1)
    let call = try #require(recorder.calls.first)
    #expect(call.command == "npm")
    #expect(call.args.contains("install"))
    #expect(call.args.contains("pi-tools@latest"))
    let root = URL(fileURLWithPath: fixture.tempDir + "/.pi/npm").resolvingSymlinksInPath().path
    #expect(call.args.contains(root))
}

@Test(.processEnvironment, .timeLimit(.minutes(1)), arguments: [nil, "npm:pi-tools"] as [String?])
func filteredProjectPackageUpdatesUserInstallOnce(source: String?) async throws {
    let fixture = try PackageManagerTestFixture()
    let old = #"{"version":"1.0.0"}"#
    let new = #"{"version":"1.2.3"}"#
    let user = try fixture.writeAgentFile("npm/node_modules/pi-tools/package.json", content: old)
    let stale = try fixture.writeFile(".pi/npm/node_modules/pi-tools/package.json", content: old)
    fixture.settingsManager.setPackages([.simple("npm:pi-tools")])
    fixture.settingsManager.setProjectPackages([.filtered(.init(source: "npm:pi-tools", autoload: false))])
    let recorder = CommandRecorder()
    fixture.packageManager.setCommandRunnerForTests { command, args, cwd in
        recorder.append(command: command, args: args, cwd: cwd)
        if command == "npm", args.first == "view" {
            return ExecResult(stdout: "1.2.3", stderr: "", code: 0, killed: false)
        }
        if command == "npm", args.contains("install"), args.contains("pi-tools@latest") {
            let prefix = try #require(args.firstIndex(of: "--prefix"))
            let root = try #require(args.dropFirst(prefix + 1).first)
            try new.write(toFile: root + "/node_modules/pi-tools/package.json", atomically: true, encoding: .utf8)
            return ExecResult(stdout: "", stderr: "", code: 0, killed: false)
        }
        throw TestCommandError.unavailable
    }

    let summary = try await fixture.packageManager.updateWithResult(source)
    #expect(summary.checked == 1)
    #expect(summary.attempted == 1)
    #expect(summary.updated == ["npm:pi-tools 1.0.0 -> 1.2.3"])
    #expect(recorder.calls.filter { $0.args.contains("install") }.count == 1)
    #expect(try String(contentsOfFile: user, encoding: .utf8) == new)
    #expect(try String(contentsOfFile: stale, encoding: .utf8) == old)
}

@Test(.processEnvironment, .timeLimit(.minutes(1)), arguments: [(true, false), (false, false), (true, true)])
func availabilityChecksOnlyInstalledUnpinnedPackages(trusted: Bool, offline: Bool) async throws {
    let fixture = try PackageManagerTestFixture()
    let userSettings = try fixture.writeAgentFile("settings.json", content: """
        { "packages": [ "git:github.com/example/tools", "npm:@example/tools" ] }
        """)
    let projectSettings = try fixture.writeFile(".pi/settings.json", content: """
        { "packages": [
            "npm:@example/tools", "npm:current", "npm:ahead", "npm:pinned@1.0.0",
            "git:github.com/example/fixed@v1", "./local-tools", "npm:absent", "git:github.com/example/absent",
            { "source": "git:github.com/example/tools", "autoload": false }
        ] }
        """)
    let settingsFiles = [userSettings, projectSettings]
    let initialDate = Date(timeIntervalSince1970: 1_000_000)
    for file in settingsFiles {
        try FileManager.default.setAttributes([.modificationDate: initialDate], ofItemAtPath: file)
    }
    let initialContents = try settingsFiles.map { try Data(contentsOf: URL(fileURLWithPath: $0)) }

    for name in ["@example/tools", "current", "ahead", "pinned"] {
        _ = try fixture.writeFile(".pi/npm/node_modules/\(name)/package.json", content: #"{"version":"1.0.0"}"#)
    }
    _ = try fixture.writeAgentFile("npm/node_modules/@example/tools/package.json", content: #"{"version":"1.0.0"}"#)
    _ = try fixture.createDir(".pi/git/github.com/example/fixed")
    _ = try fixture.createDir(".pi/local-tools")
    _ = try fixture.createDir(".pi/git/github.com/example/tools")
    let gitPath = try fixture.createAgentDir("git/github.com/example/tools")
    let settings = SettingsManager.create(fixture.tempDir, fixture.agentDir)
    let manager = DefaultPackageManager(cwd: fixture.tempDir, agentDir: fixture.agentDir, settingsManager: settings,
                                        projectTrusted: trusted, offline: offline)
    let recorder = CommandRecorder()
    manager.setCommandRunnerForTests { command, args, cwd in
        recorder.append(command: command, args: args, cwd: cwd)
        let output: String
        if command == "npm", args.first == "view", args.contains("@example/tools") {
            output = "1.2.3"
        } else if command == "npm", args.first == "view", args.contains("current") {
            output = "1.0.0"
        } else if command == "npm", args.first == "view", args.contains("ahead") {
            output = "0.9.9"
        } else if command == "git", cwd == gitPath, args == ["rev-parse", "HEAD"] {
            output = String(repeating: "a", count: 40)
        } else if command == "git", cwd == gitPath, args == ["rev-parse", "--abbrev-ref", "@{upstream}"] {
            output = "origin/topic"
        } else if command == "git", cwd == gitPath, args == ["ls-remote", "origin", "refs/heads/topic"] {
            output = String(repeating: "b", count: 40) + "\trefs/heads/topic\n"
        } else {
            Issue.record("Unexpected command \(command) \(args) in \(cwd)")
            throw TestCommandError.unavailable
        }
        return ExecResult(stdout: output, stderr: "", code: 0, killed: false)
    }

    let updates = await manager.checkForAvailableUpdates()
    if offline {
        #expect(updates.isEmpty)
        #expect(recorder.calls.isEmpty)
    } else {
        let names = updates.map(\.displayName)
        let expectedNames = trusted ? ["@example/tools", "github.com/example/tools"] : ["github.com/example/tools", "@example/tools"]
        #expect(names == expectedNames)
        let npm = try #require(updates.first { $0.type == .npm })
        #expect(npm.source == "npm:@example/tools")
        #expect(npm.scope == (trusted ? "project" : "user"))
        let git = try #require(updates.first { $0.type == .git })
        #expect(git.source == "git:github.com/example/tools")
        #expect(git.scope == "user")
        let registryChecks = recorder.calls.filter { $0.command == "npm" }
        #expect(registryChecks.count == (trusted ? 3 : 1))
        #expect(registryChecks.allSatisfy { $0.args.first == "view" })
    }
    #expect(!recorder.calls.contains { $0.args.contains("install") })
    await settings.flush()
    for (file, original) in zip(settingsFiles, initialContents) {
        #expect(try Data(contentsOf: URL(fileURLWithPath: file)) == original)
        let attributes = try FileManager.default.attributesOfItem(atPath: file)
        #expect(attributes[.modificationDate] as? Date == initialDate)
    }
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func availabilityUsesConfiguredNpmSpecAndLegacyUserRoot() async throws {
    let fixture = try PackageManagerTestFixture()
    let root = try fixture.createDir("legacy/node_modules")
    _ = try fixture.writeFile("legacy/node_modules/tools/package.json", content: #"{"version":"1.1.0"}"#)
    fixture.settingsManager.setPackages([.simple("npm:tools@^1.0.0")])
    fixture.settingsManager.setNpmCommand(["wrapped-npm", "--quiet"])
    let recorder = CommandRecorder()
    fixture.packageManager.setCommandRunnerForTests { command, args, cwd in
        recorder.append(command: command, args: args, cwd: cwd)
        let output = args.contains("root") ? root : #"["1.2.0","1.0.1"]"#
        return ExecResult(stdout: output, stderr: "", code: 0, killed: false)
    }

    let updates = await fixture.packageManager.checkForAvailableUpdates()
    #expect(updates.map(\.source) == ["npm:tools@^1.0.0"])
    #expect(updates.map(\.scope) == ["user"])
    #expect(recorder.calls.map(\.command) == ["wrapped-npm", "wrapped-npm"])
    #expect(recorder.calls.map(\.args) == [
        ["--quiet", "root", "-g"], ["--quiet", "view", "tools@^1.0.0", "version", "--json"],
    ])
}

@Test(arguments: [
    ("1.2.3", "1.2.3", true),
    ("=v1.2.3+requested", "v1.2.3+installed", true),
    ("^1.2.3", "1.9.0", true),
    ("^1.2.3", "2.0.0", false),
    ("^0.2.3", "0.3.0", false),
    ("^0.0.3", "0.0.4", false),
    ("^0.0", "0.0.9", true),
    ("~1.2.3", "1.3.0", false),
    ("~ 1.2", "1.2.9", true),
    ("~1", "1.9.9", true),
    ("> 1.1.0 <= 1.2.0", "1.2.0", true),
    (">=1.2.0 <1.2.1", "1.2.1", false),
    (">1.2", "1.2.9", false),
    ("<=1.2", "1.2.9", true),
    ("1.2.x", "1.2.0", true),
    ("1.X", "1.9.0", true),
    ("1.2", "1.3.0", false),
    ("1.2 - 2.3", "2.3.9", true),
    ("1.2.3 - 2.3.4", "2.3.5", false),
    ("^1.0.0 || 3.x", "3.2.0", true),
    ("^1.0.0 || 3.x", "2.2.0", false),
    (">=1.2.3-beta.2 <2", "1.2.3-beta.10", true),
    (">=1.2.3-beta.2 <2", "1.2.4-beta.1", false),
    ("^1.2.3 || >=2.0.0-beta.1 <2.0.0", "2.0.0-beta.2", true),
    ("^1.2.3 || >=2.0.0-beta.1 <2.0.0", "1.3.0-beta.2", false),
    ("*", "1.2.3-beta.1", false),
    ("", "1.2.3", true),
    ("next", "1.2.3", nil),
    ("1.02.3", "1.2.3", nil),
    ("1.2.3+", "1.2.3", nil),
    ("1.2.3-01", "1.2.3", nil),
    ("^1.0.0 || next", "1.2.3", nil),
] as [(String, String, Bool?)])
func npmRangeMatchesVersion(range: String, version: String, expected: Bool?) throws {
    let candidate = try #require(NpmVersion(version))
    #expect(NpmVersionRange(range)?.matches(candidate) == expected)
}

@Test(.processEnvironment, .timeLimit(.minutes(1)), arguments: [false, true])
func resolvingChangedNpmRangeChecksCachedVersion(offline: Bool) async throws {
    let fixture = try PackageManagerTestFixture()
    let path = try fixture.writeFile(".pi/npm/node_modules/tools/package.json", content: #"{"version":"2.0.0"}"#)
    _ = try fixture.writeFile(".pi/npm/node_modules/tools/extensions/main.ts", content: "export default function() {}")
    fixture.settingsManager.setProjectPackages([.simple("npm:tools@^1.2.0")])
    let manager = DefaultPackageManager(cwd: fixture.tempDir, agentDir: fixture.agentDir,
                                        settingsManager: fixture.settingsManager, offline: offline)
    let recorder = CommandRecorder()
    manager.setCommandRunnerForTests { command, args, cwd in
        recorder.append(command: command, args: args, cwd: cwd)
        try #"{"version":"1.2.3"}"#.write(toFile: path, atomically: true, encoding: .utf8)
        return ExecResult(stdout: "", stderr: "", code: 0, killed: false)
    }

    let result = try await manager.resolve()
    #expect(result.extensions.contains { $0.path.hasSuffix("extensions/main.ts") } == !offline)
    #expect(recorder.calls.map { Array($0.args.prefix(2)) } == (offline ? [] : [["install", "tools@^1.2.0"]]))
    #expect(try String(contentsOfFile: path, encoding: .utf8).contains(offline ? "2.0.0" : "1.2.3"))
}

@Test(.processEnvironment, .timeLimit(.minutes(1)), arguments: [
    ("1.2.0", "^1.0.0", false), ("1.2.0", "^1.0.0", true), ("2.8.0", "^1.0.0", true), ("2.8.0", "next", false),
])
func npmUpdateChecksHighestMatchingVersion(installed: String, configured: String, hasUpdate: Bool) async throws {
    let fixture = try PackageManagerTestFixture()
    let path = try fixture.writeFile(".pi/npm/node_modules/tools/package.json", content: "{\"version\":\"\(installed)\"}")
    let spec = "tools@\(configured)"
    let source = "npm:\(spec)"
    fixture.settingsManager.setProjectPackages([.simple(source)])
    let recorder = CommandRecorder()
    fixture.packageManager.setCommandRunnerForTests { command, args, cwd in
        recorder.append(command: command, args: args, cwd: cwd)
        if args.first == "view" {
            let matching = hasUpdate ? "1.5.0" : "1.2.0"
            return ExecResult(stdout: "[\"2.8.0\",\"\(matching)\",\"1.1.0\",\"1.6.0-beta.1\"]", stderr: "", code: 0, killed: false)
        }
        try #"{"version":"1.5.0"}"#.write(toFile: path, atomically: true, encoding: .utf8)
        return ExecResult(stdout: "", stderr: "", code: 0, killed: false)
    }

    let updates = await fixture.packageManager.checkForAvailableUpdates()
    #expect(updates.map(\.source) == (hasUpdate ? [source] : []))
    let summary = try await fixture.packageManager.updateWithResult(nil)
    #expect(summary.attempted == (hasUpdate ? 1 : 0))
    #expect(summary.updated == (hasUpdate ? ["\(source) (project) \(installed) -> 1.5.0"] : []))
    let view = ["view", spec, "version", "--json"]
    #expect(recorder.calls.filter { $0.args.first == "view" }.map(\.args) == [view, view])
    #expect(recorder.calls.filter { $0.args.first == "install" }.map { Array($0.args.prefix(2)) }
        == (hasUpdate ? [["install", spec]] : []))
}

@Test(.processEnvironment, .timeLimit(.minutes(1)))
func resolvesPinnedNpmVersionWithPrefixAndBuildMetadata() async throws {
    let fixture = try PackageManagerTestFixture()
    _ = try fixture.writeFile(".pi/npm/node_modules/tools/package.json", content: #"{"version":"1.2.3+installed"}"#)
    _ = try fixture.writeFile(".pi/npm/node_modules/tools/extensions/main.ts", content: "export default function() {}")
    fixture.settingsManager.setProjectPackages([.simple("npm:tools@v1.2.3")])
    fixture.packageManager.setCommandRunnerForTests { _, _, _ in
        Issue.record("The installed version satisfies the pin")
        throw TestCommandError.unavailable
    }

    let result = try await fixture.packageManager.resolve()
    #expect(result.extensions.contains { $0.path.hasSuffix("extensions/main.ts") })
}

@Test(.processEnvironment, .timeLimit(.minutes(1)))
func npmRootUsesStdoutWithLargeCommandOutput() throws {
    let fixture = try PackageManagerTestFixture()
    let root = try fixture.createDir("legacy")
    let package = try fixture.createDir("legacy/tools")
    let script = try fixture.writeFile("mock-npm", content: #"""
        /bin/dd if=/dev/zero bs=4096 count=32 2>/dev/null | /usr/bin/tr '\000' ' '
        printf '%s\n' "$1"
        /bin/dd if=/dev/zero bs=4096 count=32 >&2 2>/dev/null
        printf 'npm warning\n' >&2
        """#)
    fixture.settingsManager.setNpmCommand(["/bin/sh", script, root])

    #expect(fixture.packageManager.getInstalledPath("npm:tools", scope: "user") == package)
}

@Test(.processEnvironment, .timeLimit(.minutes(1)))
func failedNpmRootLookupIsCachedPerCommand() async throws {
    let fixture = try PackageManagerTestFixture()
    let calls = try fixture.writeFile("root-calls", content: "")
    let root = try fixture.createDir("legacy")
    _ = try fixture.createDir("legacy/tools")
    let script = try fixture.writeFile("mock-npm", content: #"""
        printf '%s\n' "$3" >> "$1"
        printf '%s\n' "$2"
        exit 1
        """#)
    fixture.settingsManager.setPackages([.simple("npm:tools")])
    let manager = DefaultPackageManager(cwd: fixture.tempDir, agentDir: fixture.agentDir, settingsManager: fixture.settingsManager)
    let secondManager = DefaultPackageManager(cwd: fixture.tempDir, agentDir: fixture.agentDir, settingsManager: fixture.settingsManager)
    for profile in ["one", "two", "one"] {
        fixture.settingsManager.setNpmCommand(["/bin/sh", script, calls, root, profile])
        #expect(manager.getInstalledPath("npm:tools", scope: "user") == nil)
        #expect(await secondManager.checkForAvailableUpdates().isEmpty)
    }
    #expect(try String(contentsOfFile: calls, encoding: .utf8) == "one\ntwo\n")
}

@Test(.processEnvironment, .timeLimit(.minutes(1)))
func failedNpmRootLookupIsSharedByConcurrentChecks() async throws {
    let fixture = try PackageManagerTestFixture()
    fixture.settingsManager.setPackages([.simple("npm:one"), .simple("npm:two"), .simple("npm:three")])
    let recorder = CommandRecorder()
    fixture.packageManager.setCommandRunnerForTests { command, args, cwd in
        recorder.append(command: command, args: args, cwd: cwd)
        await Task.yield()
        throw TestCommandError.unavailable
    }

    #expect(await fixture.packageManager.checkForAvailableUpdates().isEmpty)
    #expect(await fixture.packageManager.checkForAvailableUpdates().isEmpty)
    #expect(recorder.calls.map(\.args) == [["root", "-g"]])
}

@Test(.processEnvironment)
func gitDependencyFlagsUseTrustedNpmCommand() throws {
    let fixture = try PackageManagerTestFixture()
    _ = try fixture.writeAgentFile("settings.json", content: #"{"npmCommand":["mise","exec","--","pnpm"]}"#)
    _ = try fixture.writeFile(".pi/settings.json", content: #"{"npmCommand":["bun"]}"#)
    let settings = SettingsManager.create(fixture.tempDir, fixture.agentDir)
    let trusted = DefaultPackageManager(cwd: fixture.tempDir, agentDir: fixture.agentDir, settingsManager: settings)
    let untrusted = DefaultPackageManager(cwd: fixture.tempDir, agentDir: fixture.agentDir,
                                          settingsManager: settings, projectTrusted: false)

    #expect(try trusted.gitDependencyInstallArgs() == ["install", "--omit=dev", "--omit=peer"])
    #expect(try untrusted.gitDependencyInstallArgs().contains("--config.auto-install-peers=false"))
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func namedUpdateDistinguishesMatchedAndUnknownSources() async throws {
    let fixture = try PackageManagerTestFixture()
    _ = try fixture.createAgentDir("tools")
    fixture.settingsManager.setPackages([.simple("./tools")])
    fixture.settingsManager.setProjectPackages([.filtered(.init(source: "../agent/tools", autoload: false))])

    let summary = try await fixture.packageManager.updateWithResult("./agent/tools")
    #expect(summary.attempted == 0)
    await #expect(throws: (any Error).self) {
        try await fixture.packageManager.update("./tools")
    }
}

@Test(.processEnvironment, .timeLimit(.minutes(1))) func missingDeltaBaseInstallsPinnedUserSourceOnce() async throws {
    let fixture = try PackageManagerTestFixture()
    let userRoot = fixture.agentDir + "/npm"
    fixture.settingsManager.setPackages([.simple("npm:tools@1.0.0")])
    fixture.settingsManager.setProjectPackages([.filtered(.init(source: "npm:tools", autoload: false))])
    let recorder = CommandRecorder()
    fixture.packageManager.setCommandRunnerForTests { command, args, cwd in
        recorder.append(command: command, args: args, cwd: cwd)
        if args == ["root", "-g"] {
            return ExecResult(stdout: cwd + "/legacy", stderr: "", code: 0, killed: false)
        }
        let prefix = try #require(args.firstIndex(of: "--prefix"))
        let root = try #require(args.dropFirst(prefix + 1).first)
        #expect(samePackagePath(root, userRoot))
        #expect(args.contains("tools@1.0.0"))
        let package = URL(fileURLWithPath: root + "/node_modules/tools")
        let extensions = package.appendingPathComponent("extensions")
        try FileManager.default.createDirectory(at: extensions, withIntermediateDirectories: true)
        try Data(#"{"version":"1.0.0"}"#.utf8).write(to: package.appendingPathComponent("package.json"))
        try Data().write(to: extensions.appendingPathComponent("main.ts"))
        return ExecResult(stdout: "", stderr: "", code: 0, killed: false)
    }

    let resources = try await fixture.packageManager.resolve { source in
        #expect(source == "npm:tools@1.0.0")
        return .install
    }
    #expect(resources.installFailures.isEmpty)
    #expect(resources.extensions.map(\.metadata.scope) == ["user"])
    #expect(recorder.calls.filter { $0.args.first == "install" }.count == 1)
    #expect(!FileManager.default.fileExists(atPath: fixture.tempDir + "/.pi/npm"))
}
