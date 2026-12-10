import Foundation
import Testing
import PiSwiftCodingAgent
import PiSwiftAI

@Test func settingsPreservesExternalEdits() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-test-\(UUID().uuidString)")
        .path
    try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let settingsPath = URL(fileURLWithPath: tempDir).appendingPathComponent("settings.json").path
    let initial = """
    {"theme":"dark","extra":{"foo":"bar"},"compaction":{"enabled":true,"reserveTokens":1234,"keepRecentTokens":5678}}
    """
    try initial.data(using: .utf8)?.write(to: URL(fileURLWithPath: settingsPath))

    let manager = SettingsManager.create(tempDir, tempDir)
    manager.setCompactionEnabled(false)

    let data = try Data(contentsOf: URL(fileURLWithPath: settingsPath))
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

    let extra = json?["extra"] as? [String: Any]
    #expect(extra?["foo"] as? String == "bar")

    let compaction = json?["compaction"] as? [String: Any]
    #expect(compaction?["enabled"] as? Bool == false)
    #expect(compaction?["reserveTokens"] as? Int == 1234)
    #expect(compaction?["keepRecentTokens"] as? Int == 5678)
    #expect(json?["theme"] as? String == "dark")
}

@Test func settingsInvalidJsonDoesNotOverwrite() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-bad-\(UUID().uuidString)")
        .path
    try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let settingsPath = URL(fileURLWithPath: tempDir).appendingPathComponent("settings.json").path
    let invalid = "{"
    try invalid.data(using: .utf8)?.write(to: URL(fileURLWithPath: settingsPath))

    let manager = SettingsManager.create(tempDir, tempDir)
    manager.setTheme("light")

    let contents = try String(contentsOfFile: settingsPath, encoding: .utf8)
    #expect(contents == invalid)
}

@Test func settingsQuietStartupRoundTrip() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-quiet-\(UUID().uuidString)")
        .path
    try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let settingsPath = URL(fileURLWithPath: tempDir).appendingPathComponent("settings.json").path

    let manager = SettingsManager.create(tempDir, tempDir)
    manager.setQuietStartup(true)

    let data = try Data(contentsOf: URL(fileURLWithPath: settingsPath))
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    #expect(json?["quietStartup"] as? Bool == true)

    let reloaded = SettingsManager.create(tempDir, tempDir)
    // Upstream settings-manager.test.ts: quietStartup now has a header-only value.
    #expect(reloaded.getQuietStartup() == .on)
}

@Test func settingsCacheMissNoticesDefaultAndRoundTrip() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-cache-miss-\(UUID().uuidString)")
        .path
    try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let manager = SettingsManager.create(tempDir, tempDir)
    #expect(manager.getNotices() == NoticeSettings(cacheMisses: false, cacheWarming: false,
                                                  compactionCosts: false, reasoningDrops: false))
    for key in NoticeKey.allCases {
        manager.setNotice(key, shown: true)
    }

    let settingsPath = URL(fileURLWithPath: tempDir).appendingPathComponent("settings.json").path
    let data = try Data(contentsOf: URL(fileURLWithPath: settingsPath))
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    #expect(json?["showCacheMissNotices"] == nil)
    let notices = json?["notices"] as? [String: Bool]
    #expect(notices == ["cacheMisses": true, "cacheWarming": true, "compactionCosts": true, "reasoningDrops": true])
    let reloaded = SettingsManager.create(tempDir, tempDir)
    #expect(reloaded.getNotices() == NoticeSettings(cacheMisses: true, cacheWarming: true,
                                                    compactionCosts: true, reasoningDrops: true))
}

@Test func settingsShellPathExpandsLeadingTilde() {
    let manager = SettingsManager.inMemory()
    manager.setShellPath("~/bin/custom-shell")
    let expected = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("bin/custom-shell")
        .path
    #expect(manager.getShellPath() == expected)
}

@Test func settingsTransportRoundTrip() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-transport-\(UUID().uuidString)")
        .path
    try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let settingsPath = URL(fileURLWithPath: tempDir).appendingPathComponent("settings.json").path

    let manager = SettingsManager.create(tempDir, tempDir)
    manager.setTransport(.websocket)

    let data = try Data(contentsOf: URL(fileURLWithPath: settingsPath))
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    #expect(json?["transport"] as? String == "websocket")

    let reloaded = SettingsManager.create(tempDir, tempDir)
    #expect(reloaded.getTransport() == .websocket)
}

@Test func settingsTransportDefaultsToAuto() throws {
    let manager = SettingsManager.inMemory()
    #expect(manager.getTransport() == .auto)
}

@Test func settingsMigratesLegacyWebsocketsFlagToTransport() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-websockets-\(UUID().uuidString)")
        .path
    try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let settingsPath = URL(fileURLWithPath: tempDir).appendingPathComponent("settings.json").path
    let initial = """
    {"websockets":true}
    """
    try initial.data(using: .utf8)?.write(to: URL(fileURLWithPath: settingsPath))

    let manager = SettingsManager.create(tempDir, tempDir)
    #expect(manager.getTransport() == .websocket)
}

@Test func settingsParityFieldsRoundTrip() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-parity-\(UUID().uuidString)")
        .path
    try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let settingsPath = URL(fileURLWithPath: tempDir).appendingPathComponent("settings.json").path
    let initial = """
    {
      "defaultProjectTrust":"never",
      "editorPaddingX":9,
      "showHardwareCursor":true,
      "markdown":{"codeBlockIndent":"    "},
      "httpIdleTimeoutMs":"disabled",
      "websocketConnectTimeoutMs":"1234"
    }
    """
    try initial.data(using: .utf8)?.write(to: URL(fileURLWithPath: settingsPath))

    let manager = SettingsManager.create(tempDir, tempDir)
    #expect(manager.getDefaultProjectTrust() == .never)
    #expect(manager.getEditorPaddingX() == 3)
    #expect(manager.getShowHardwareCursor() == true)
    #expect(manager.getCodeBlockIndent() == "    ")
    #expect(manager.getHttpIdleTimeoutMs() == 0)
    #expect(manager.getWebSocketConnectTimeoutMs() == 1234)

    manager.setDefaultProjectTrust(.always)
    manager.setEditorPaddingX(-4)
    manager.setShowHardwareCursor(false)
    manager.setHttpIdleTimeoutMs(60_000)
    manager.setWebSocketConnectTimeoutMs(nil)

    let data = try Data(contentsOf: URL(fileURLWithPath: settingsPath))
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    #expect(json?["defaultProjectTrust"] as? String == "always")
    #expect(json?["editorPaddingX"] as? Int == 0)
    #expect(json?["showHardwareCursor"] as? Bool == false)
    #expect(json?["httpIdleTimeoutMs"] as? Int == 60_000)
    #expect(json?["websocketConnectTimeoutMs"] == nil)

    let markdown = json?["markdown"] as? [String: Any]
    #expect(markdown?["codeBlockIndent"] as? String == "    ")
}

@Test func fullscreenSettingsDefaultsAndRoundTrip() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-fullscreen-\(UUID().uuidString)")
        .path
    try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let manager = SettingsManager.create(tempDir, tempDir)
    // Upstream settings-manager.test.ts: fullscreen is the default and invalid-value fallback.
    #expect(manager.getTuiMode() == "fullscreen")
    #expect(manager.getFullscreenScrollbar() == "auto")
    #expect(manager.getMouseWheelStep() == 1)
    #expect(manager.getMermaidEnabled() == true)
    #expect(manager.getMermaidRenderWhileStreaming() == true)
    #expect(manager.getLatexEnabled() == false)
    #expect(manager.getOutputPad() == 1)

    // Upstream settings-manager.test.ts: round trip uses the non-default regular mode.
    manager.setTuiMode("regular")
    manager.setFullscreenScrollbar("hidden")
    manager.setMouseWheelStep(4)
    manager.setMermaidEnabled(false)
    manager.setMermaidRenderWhileStreaming(false)
    manager.setLatexEnabled(true)
    manager.setOutputPad(0)

    let settingsPath = URL(fileURLWithPath: tempDir).appendingPathComponent("settings.json")
    let data = try Data(contentsOf: settingsPath)
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let markdown = try #require(json["markdown"] as? [String: Any])
    #expect(json["tuiMode"] as? String == "regular")
    #expect(json["fullscreenScrollbar"] as? String == "hidden")
    // C19: the compatibility setter now writes only fullscreenWheelScrollLines.
    #expect(json["fullscreenWheelScrollLines"] as? Int == 4)
    #expect(json["mouseWheelStep"] == nil)
    #expect(json["outputPad"] as? Int == 0)
    #expect(markdown["mermaidEnabled"] as? Bool == false)
    #expect(markdown["mermaidRenderWhileStreaming"] as? Bool == false)
    #expect(markdown["latexEnabled"] as? Bool == true)

    let reloaded = SettingsManager.create(tempDir, tempDir)
    #expect(reloaded.getTuiMode() == "regular")
    #expect(reloaded.getFullscreenScrollbar() == "hidden")
    #expect(reloaded.getMouseWheelStep() == 4)
    #expect(reloaded.getMermaidEnabled() == false)
    #expect(reloaded.getMermaidRenderWhileStreaming() == false)
    #expect(reloaded.getLatexEnabled() == true)
    #expect(reloaded.getOutputPad() == 0)
}

@Test func fullscreenSettingsRejectInvalidStoredValues() throws {
    var settings = Settings()
    settings.outputPad = 2
    settings.mouseWheelStep = 0
    settings.tuiMode = "other"
    settings.fullscreenScrollbar = "sometimes"
    let manager = SettingsManager.inMemory(settings)

    #expect(manager.getOutputPad() == 1)
    #expect(manager.getMouseWheelStep() == 1)
    // Upstream settings-manager.test.ts: fullscreen is the default and invalid-value fallback.
    #expect(manager.getTuiMode() == "fullscreen")
    #expect(manager.getFullscreenScrollbar() == "auto")
}

@Test func projectNestedSettingsDeepMergeWithGlobalSettings() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-nested-merge-\(UUID().uuidString)")
        .path
    let projectDir = URL(fileURLWithPath: tempDir).appendingPathComponent("project")
    let agentDir = URL(fileURLWithPath: tempDir).appendingPathComponent("agent")
    let projectSettingsDir = projectDir.appendingPathComponent(CONFIG_DIR_NAME)
    try FileManager.default.createDirectory(at: projectSettingsDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: agentDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    try """
    {
      "markdown": {
        "codeBlockIndent": "    ",
        "mermaidEnabled": true,
        "mermaidRenderWhileStreaming": false,
        "latexEnabled": true
      },
      "terminal": {
        "showImages": false,
        "imageWidthCells": 88,
        "showTerminalProgress": true
      }
    }
    """.write(
        to: agentDir.appendingPathComponent("settings.json"),
        atomically: true,
        encoding: .utf8
    )
    try """
    {
      "markdown": {"mermaidEnabled": false},
      "terminal": {"showImages": true}
    }
    """.write(
        to: projectSettingsDir.appendingPathComponent("settings.json"),
        atomically: true,
        encoding: .utf8
    )

    let manager = SettingsManager.create(projectDir.path, agentDir.path)
    #expect(manager.getMermaidEnabled() == false)
    #expect(manager.getCodeBlockIndent() == "    ")
    #expect(manager.getMermaidRenderWhileStreaming() == false)
    #expect(manager.getLatexEnabled() == true)
    #expect(manager.getShowImages() == true)
    #expect(manager.getImageWidthCells() == 88)
    #expect(manager.getShowTerminalProgress() == true)
}

@Test func settingsAnalyticsOptInGeneratesTrackingId() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-analytics-\(UUID().uuidString)")
        .path
    try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let manager = SettingsManager.create(tempDir, tempDir)
    #expect(manager.getEnableAnalytics() == false)
    #expect(manager.getTrackingId() == nil)

    manager.setEnableAnalytics(true)
    let trackingId = try #require(manager.getTrackingId())
    #expect(!trackingId.isEmpty)

    manager.setEnableAnalytics(false)
    #expect(manager.getEnableAnalytics() == false)
    #expect(manager.getTrackingId() == trackingId)

    let reloaded = SettingsManager.create(tempDir, tempDir)
    #expect(reloaded.getEnableAnalytics() == false)
    #expect(reloaded.getTrackingId() == trackingId)
}

@Test func settingsProjectOverridesParityFields() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-parity-project-\(UUID().uuidString)")
        .path
    let projectDir = URL(fileURLWithPath: tempDir).appendingPathComponent("project").path
    let agentDir = URL(fileURLWithPath: tempDir).appendingPathComponent("agent").path
    try? FileManager.default.createDirectory(atPath: projectDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: agentDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let globalPath = URL(fileURLWithPath: agentDir).appendingPathComponent("settings.json").path
    let projectPath = URL(fileURLWithPath: projectDir).appendingPathComponent(".pi").appendingPathComponent("settings.json").path
    try? FileManager.default.createDirectory(
        atPath: URL(fileURLWithPath: projectPath).deletingLastPathComponent().path,
        withIntermediateDirectories: true
    )
    try #"{"editorPaddingX":1,"httpIdleTimeoutMs":300000,"websocketConnectTimeoutMs":2222}"#.write(
        toFile: globalPath,
        atomically: true,
        encoding: .utf8
    )
    try #"{"editorPaddingX":2,"websocketConnectTimeoutMs":3333}"#.write(
        toFile: projectPath,
        atomically: true,
        encoding: .utf8
    )

    let manager = SettingsManager.create(projectDir, agentDir)
    #expect(manager.getEditorPaddingX() == 2)
    #expect(manager.getHttpIdleTimeoutMs() == 300_000)
    #expect(manager.getWebSocketConnectTimeoutMs() == 3333)
}

// MARK: - Packages tests

@Test func settingsLocalExtensionsInExtensionPaths() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-ext-\(UUID().uuidString)")
        .path
    try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let settingsPath = URL(fileURLWithPath: tempDir).appendingPathComponent("settings.json").path
    let initial = """
    {"extensions":["/local/ext.swift","./relative/ext.swift"]}
    """
    try initial.data(using: .utf8)?.write(to: URL(fileURLWithPath: settingsPath))

    let manager = SettingsManager.create(tempDir, tempDir)

    #expect(manager.getPackages().isEmpty)
    #expect(manager.getExtensionPaths() == ["/local/ext.swift", "./relative/ext.swift"])
}

@Test func settingsPackagesWithFilteringObjects() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-pkg-\(UUID().uuidString)")
        .path
    try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let settingsPath = URL(fileURLWithPath: tempDir).appendingPathComponent("settings.json").path
    let initial = """
    {"packages":["npm:simple-pkg",{"source":"npm:filtered-pkg","extensions":["ext/one.swift"],"skills":[]}]}
    """
    try initial.data(using: .utf8)?.write(to: URL(fileURLWithPath: settingsPath))

    let manager = SettingsManager.create(tempDir, tempDir)

    let packages = manager.getPackages()
    #expect(packages.count == 2)

    if case .simple(let first) = packages[0] {
        #expect(first == "npm:simple-pkg")
    } else {
        #expect(Bool(false), "Expected first package to be a simple string")
    }

    if case .filtered(let filtered) = packages[1] {
        #expect(filtered.source == "npm:filtered-pkg")
        #expect(filtered.extensions == ["ext/one.swift"])
        #expect(filtered.skills?.isEmpty == true)
    } else {
        #expect(Bool(false), "Expected second package to be a filtered object")
    }
}

@Test(arguments: [false, true])
func settingsPackageAutoloadRoundTrip(project: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let directory = project ? root.appendingPathComponent(CONFIG_DIR_NAME) : root
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let path = directory.appendingPathComponent("settings.json")
    let initial = """
    {"packages":[
        "npm:simple",
        {"source":"npm:default","skills":[]},
        {"source":"npm:enabled","autoload":true,"prompts":["one.md"]},
        {"source":"npm:disabled","autoload":false},
        {"source":"npm:numeric","autoload":0}
    ]}
    """
    try Data(initial.utf8).write(to: path)
    let manager = SettingsManager.create(root.path, root.path)
    let expected: [PackageSource] = [
        .simple("npm:simple"),
        .filtered(.init(source: "npm:default", skills: [])),
        .filtered(.init(source: "npm:enabled", autoload: true, prompts: ["one.md"])),
        .filtered(.init(source: "npm:disabled", autoload: false)),
        .filtered(.init(source: "npm:numeric"))
    ]
    let packages = manager.getPackages()
    #expect(packages == expected)
    #expect(packages.map { $0.filter?.autoload } == [nil, nil, true, false, nil])

    let updated = packages + [.simple("npm:new")]
    if project {
        manager.setProjectPackages(updated)
    } else {
        manager.setPackages(updated)
    }
    await manager.flush()
    let data = try Data(contentsOf: path)
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let entries = try #require(json["packages"] as? [Any])
    let objects = entries.compactMap { $0 as? [String: Any] }
    let explicit = objects.filter { $0["autoload"] != nil }
    #expect(explicit.compactMap { $0["source"] as? String } == ["npm:enabled", "npm:disabled"])
    await manager.reload()
    #expect(manager.getPackages() == expected + [.simple("npm:new")])
    #expect(manager.drainErrors().isEmpty)
}

@Test func settingsPreservesEnableModelsOnThinkingLevelChange() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-models-\(UUID().uuidString)")
        .path
    try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let settingsPath = URL(fileURLWithPath: tempDir).appendingPathComponent("settings.json").path
    let initial = """
    {"theme":"dark","defaultModel":"claude-sonnet"}
    """
    try initial.data(using: .utf8)?.write(to: URL(fileURLWithPath: settingsPath))

    let manager = SettingsManager.create(tempDir, tempDir)

    // Simulate user editing settings.json externally to add enabledModels
    let updated = """
    {"theme":"dark","defaultModel":"claude-sonnet","enabledModels":["claude-opus-4-5","gpt-5.2-codex"]}
    """
    try updated.data(using: .utf8)?.write(to: URL(fileURLWithPath: settingsPath))

    // User changes thinking level
    manager.setDefaultThinkingLevel("high")

    let data = try Data(contentsOf: URL(fileURLWithPath: settingsPath))
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

    let enabledModels = json?["enabledModels"] as? [String]
    #expect(enabledModels == ["claude-opus-4-5", "gpt-5.2-codex"])
    #expect(json?["defaultThinkingLevel"] as? String == "high")
    #expect(json?["theme"] as? String == "dark")
    #expect(json?["defaultModel"] as? String == "claude-sonnet")
}

@Test func settingsInMemoryOverridesFileChanges() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-inmem-\(UUID().uuidString)")
        .path
    try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let settingsPath = URL(fileURLWithPath: tempDir).appendingPathComponent("settings.json").path
    let initial = """
    {"theme":"dark"}
    """
    try initial.data(using: .utf8)?.write(to: URL(fileURLWithPath: settingsPath))

    let manager = SettingsManager.create(tempDir, tempDir)

    // User externally sets thinking level to "low"
    let external = """
    {"theme":"dark","defaultThinkingLevel":"low"}
    """
    try external.data(using: .utf8)?.write(to: URL(fileURLWithPath: settingsPath))

    // But then changes it via UI to "high"
    manager.setDefaultThinkingLevel("high")

    let data = try Data(contentsOf: URL(fileURLWithPath: settingsPath))
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    #expect(json?["defaultThinkingLevel"] as? String == "high")
}

@Test func settingsShellCommandPrefix() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-prefix-\(UUID().uuidString)")
        .path
    try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let settingsPath = URL(fileURLWithPath: tempDir).appendingPathComponent("settings.json").path
    let initial = """
    {"shellCommandPrefix":"shopt -s expand_aliases"}
    """
    try initial.data(using: .utf8)?.write(to: URL(fileURLWithPath: settingsPath))

    let manager = SettingsManager.create(tempDir, tempDir)
    #expect(manager.getShellCommandPrefix() == "shopt -s expand_aliases")

    // Test setting a new prefix
    manager.setShellCommandPrefix("source ~/.bashrc")
    #expect(manager.getShellCommandPrefix() == "source ~/.bashrc")

    let data = try Data(contentsOf: URL(fileURLWithPath: settingsPath))
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    #expect(json?["shellCommandPrefix"] as? String == "source ~/.bashrc")
}

@Test func settingsDrainErrorsIncludesGlobalAndProjectParseErrors() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-errors-\(UUID().uuidString)")
        .path
    let projectDir = URL(fileURLWithPath: tempDir).appendingPathComponent("project").path
    let agentDir = URL(fileURLWithPath: tempDir).appendingPathComponent("agent").path
    try? FileManager.default.createDirectory(atPath: projectDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: agentDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let globalPath = URL(fileURLWithPath: agentDir).appendingPathComponent("settings.json").path
    let projectPath = URL(fileURLWithPath: projectDir).appendingPathComponent(".pi").appendingPathComponent("settings.json").path
    try? FileManager.default.createDirectory(
        atPath: URL(fileURLWithPath: projectPath).deletingLastPathComponent().path,
        withIntermediateDirectories: true
    )
    try "{invalid-global".write(toFile: globalPath, atomically: true, encoding: .utf8)
    try "{invalid-project".write(toFile: projectPath, atomically: true, encoding: .utf8)

    let manager = SettingsManager.create(projectDir, agentDir)
    let errors = manager.drainErrors()
    #expect(errors.count == 2)
    #expect(Set(errors.map { $0.scope }) == Set(["global", "project"]))
    #expect(manager.drainErrors().isEmpty)
}

@Test func settingsManagerSkipsProjectSettingsWhenUntrusted() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-untrusted-\(UUID().uuidString)")
        .path
    let projectDir = URL(fileURLWithPath: tempDir).appendingPathComponent("project").path
    let agentDir = URL(fileURLWithPath: tempDir).appendingPathComponent("agent").path
    try? FileManager.default.createDirectory(atPath: projectDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: agentDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let globalPath = URL(fileURLWithPath: agentDir).appendingPathComponent("settings.json").path
    let projectPath = URL(fileURLWithPath: projectDir).appendingPathComponent(".pi").appendingPathComponent("settings.json").path
    try? FileManager.default.createDirectory(
        atPath: URL(fileURLWithPath: projectPath).deletingLastPathComponent().path,
        withIntermediateDirectories: true
    )
    try #"{"defaultModel":"global-model"}"#.write(toFile: globalPath, atomically: true, encoding: .utf8)
    try #"{"defaultModel":"project-model","extensions":["extensions/project.swift"]}"#.write(toFile: projectPath, atomically: true, encoding: .utf8)

    let manager = SettingsManager.create(projectDir, agentDir, projectTrusted: false)

    #expect(manager.getDefaultModel() == "global-model")
    #expect(manager.getProjectSettings().extensions == nil)
    #expect(manager.drainErrors().isEmpty)
}

@Test func projectTrustManagerPersistsDecisionInGlobalSettings() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-project-trust-\(UUID().uuidString)")
        .path
    let projectDir = URL(fileURLWithPath: tempDir).appendingPathComponent("project").path
    let agentDir = URL(fileURLWithPath: tempDir).appendingPathComponent("agent").path
    try? FileManager.default.createDirectory(atPath: projectDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: agentDir, withIntermediateDirectories: true)
    try writeTrustRequiringProjectSettings(projectDir)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let manager = SettingsManager.create(projectDir, agentDir, projectTrusted: false)
    let trustManager = ProjectTrustManager(settingsManager: manager)
    let denied = trustManager.resolve(cwd: projectDir, choice: .untrusted, persistChoice: true)
    #expect(!denied.trusted)

    let reloaded = SettingsManager.create(projectDir, agentDir, projectTrusted: false)
    #expect(ProjectTrustManager(settingsManager: reloaded).resolve(cwd: projectDir).trusted == false)
}

@Test func projectTrustManagerCanPersistExtensionDecision() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-project-trust-extension-\(UUID().uuidString)")
        .path
    let projectDir = URL(fileURLWithPath: tempDir).appendingPathComponent("project").path
    let agentDir = URL(fileURLWithPath: tempDir).appendingPathComponent("agent").path
    try? FileManager.default.createDirectory(atPath: projectDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: agentDir, withIntermediateDirectories: true)
    try writeTrustRequiringProjectSettings(projectDir)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let manager = SettingsManager.create(projectDir, agentDir, projectTrusted: false)
    let decision = ProjectTrustEventResult(trusted: .yes, remember: true)
    let resolved = ProjectTrustManager(settingsManager: manager).resolve(cwd: projectDir, extensionDecision: decision)

    #expect(resolved.trusted == true)
    #expect(resolved.source == "extension-saved")

    let reloaded = SettingsManager.create(projectDir, agentDir, projectTrusted: false)
    #expect(ProjectTrustManager(settingsManager: reloaded).resolve(cwd: projectDir).trusted == true)
}

@Test func projectTrustManagerAppliesDefaultProjectTrustPolicy() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-project-trust-default-policy-\(UUID().uuidString)")
        .path
    let projectDir = URL(fileURLWithPath: tempDir).appendingPathComponent("project").path
    let agentDir = URL(fileURLWithPath: tempDir).appendingPathComponent("agent").path
    try? FileManager.default.createDirectory(atPath: projectDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: agentDir, withIntermediateDirectories: true)
    try writeTrustRequiringProjectSettings(projectDir)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let manager = SettingsManager.create(projectDir, agentDir, projectTrusted: false)
    let trustManager = ProjectTrustManager(settingsManager: manager)

    manager.setDefaultProjectTrust(.always)
    let always = trustManager.resolve(cwd: projectDir)
    #expect(always.trusted == true)
    #expect(always.source == "default-always")

    manager.setDefaultProjectTrust(.never)
    let never = trustManager.resolve(cwd: projectDir)
    #expect(never.trusted == false)
    #expect(never.source == "default-never")

    manager.setDefaultProjectTrust(.ask)
    let askNoUI = trustManager.resolve(cwd: projectDir, hasUI: false)
    #expect(askNoUI.trusted == false)
    #expect(askNoUI.source == "ask-no-ui")
}

@Test func projectTrustManagerTrustsProjectsWithoutTrustRequiringResources() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-project-trust-no-resources-\(UUID().uuidString)")
        .path
    let projectDir = URL(fileURLWithPath: tempDir).appendingPathComponent("project").path
    let agentDir = URL(fileURLWithPath: tempDir).appendingPathComponent("agent").path
    try? FileManager.default.createDirectory(atPath: projectDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: agentDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let manager = SettingsManager.create(projectDir, agentDir, projectTrusted: false)
    manager.setDefaultProjectTrust(.never)
    let resolved = ProjectTrustManager(settingsManager: manager).resolve(cwd: projectDir)

    #expect(resolved.trusted == true)
    #expect(resolved.source == "no-project-resources")
}

@Test func projectTrustOptionsMatchPersistentAndSessionChoices() throws {
    let cwd = "/tmp/pi-trust-options/project/subdir"
    let trustPath = normalizeProjectTrustPathForOptions(cwd)
    let parentPath = try #require(getProjectTrustParentPath(cwd))
    let options = getProjectTrustOptions(cwd, includeSessionOnly: true)

    #expect(options.count == 5)
    #expect(options[0] == ProjectTrustOption(
        label: "Trust",
        trusted: true,
        updates: [ProjectTrustUpdate(path: trustPath, decision: true)],
        savedPath: trustPath
    ))
    #expect(options[1] == ProjectTrustOption(
        label: "Trust parent folder (\(parentPath))",
        trusted: true,
        updates: [
            ProjectTrustUpdate(path: parentPath, decision: true),
            ProjectTrustUpdate(path: trustPath, decision: nil),
        ],
        savedPath: parentPath
    ))
    #expect(options[2] == ProjectTrustOption(label: "Trust (this session only)", trusted: true, updates: []))
    #expect(options[3] == ProjectTrustOption(
        label: "Do not trust",
        trusted: false,
        updates: [ProjectTrustUpdate(path: trustPath, decision: false)],
        savedPath: trustPath
    ))
    #expect(options[4] == ProjectTrustOption(label: "Do not trust (this session only)", trusted: false, updates: []))
}

@Test func settingsManagerUsesNearestProjectTrustDecision() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-project-trust-parent-\(UUID().uuidString)")
        .path
    let projectDir = URL(fileURLWithPath: tempDir).appendingPathComponent("project").path
    let childDir = URL(fileURLWithPath: projectDir).appendingPathComponent("child").path
    let agentDir = URL(fileURLWithPath: tempDir).appendingPathComponent("agent").path
    try? FileManager.default.createDirectory(atPath: childDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: agentDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let manager = SettingsManager.create(childDir, agentDir, projectTrusted: false)
    manager.setProjectTrust(projectDir, trusted: true)

    #expect(manager.getProjectTrust(childDir) == true)

    manager.setProjectTrust(childDir, trusted: false)
    #expect(manager.getProjectTrust(childDir) == false)

    manager.applyProjectTrustUpdates([
        ProjectTrustUpdate(path: projectDir, decision: true),
        ProjectTrustUpdate(path: childDir, decision: nil),
    ])
    #expect(manager.getProjectTrust(childDir) == true)
}

@Test func hasTrustRequiringProjectResourcesDetectsPiResources() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-project-trust-resources-\(UUID().uuidString)")
        .path
    let projectDir = URL(fileURLWithPath: tempDir).appendingPathComponent("project").path
    let piDir = URL(fileURLWithPath: projectDir).appendingPathComponent(".pi").path
    try FileManager.default.createDirectory(atPath: projectDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    #expect(hasTrustRequiringProjectResources(projectDir) == false)

    try FileManager.default.createDirectory(atPath: piDir, withIntermediateDirectories: true)
    try "{}".write(
        toFile: URL(fileURLWithPath: piDir).appendingPathComponent("settings.json").path,
        atomically: true,
        encoding: .utf8
    )

    #expect(hasTrustRequiringProjectResources(projectDir) == true)
}

@Test func hasTrustRequiringProjectResourcesDetectsAncestorAgentsSkills() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-project-trust-agents-skills-\(UUID().uuidString)")
        .path
    let projectDir = URL(fileURLWithPath: tempDir).appendingPathComponent("project").path
    let childDir = URL(fileURLWithPath: projectDir).appendingPathComponent("child").path
    let skillsDir = URL(fileURLWithPath: projectDir)
        .appendingPathComponent(".agents")
        .appendingPathComponent("skills")
        .path
    try FileManager.default.createDirectory(atPath: childDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    #expect(hasTrustRequiringProjectResources(childDir) == false)

    try FileManager.default.createDirectory(atPath: skillsDir, withIntermediateDirectories: true)
    #expect(hasTrustRequiringProjectResources(childDir) == true)
}

private func writeTrustRequiringProjectSettings(_ projectDir: String) throws {
    let settingsPath = URL(fileURLWithPath: projectDir)
        .appendingPathComponent(CONFIG_DIR_NAME)
        .appendingPathComponent("settings.json")
    try FileManager.default.createDirectory(
        at: settingsPath.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try "{}".write(to: settingsPath, atomically: true, encoding: .utf8)
}

@Test func settingsPreserveExternalProjectEditWhenChangingUnrelatedProjectField() async throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-project-preserve-\(UUID().uuidString)")
        .path
    let projectDir = URL(fileURLWithPath: tempDir).appendingPathComponent("project").path
    let agentDir = URL(fileURLWithPath: tempDir).appendingPathComponent("agent").path
    try? FileManager.default.createDirectory(atPath: projectDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: agentDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let projectSettingsPath = URL(fileURLWithPath: projectDir).appendingPathComponent(".pi").appendingPathComponent("settings.json").path
    try? FileManager.default.createDirectory(
        atPath: URL(fileURLWithPath: projectSettingsPath).deletingLastPathComponent().path,
        withIntermediateDirectories: true
    )
    let initial = """
    {"extensions":["./old-extension.ts"],"prompts":["./old-prompt.md"]}
    """
    try initial.write(toFile: projectSettingsPath, atomically: true, encoding: .utf8)

    let manager = SettingsManager.create(projectDir, agentDir)

    let external = """
    {"extensions":["./old-extension.ts"],"prompts":["./new-prompt.md"]}
    """
    try external.write(toFile: projectSettingsPath, atomically: true, encoding: .utf8)

    manager.setProjectExtensionPaths(["./updated-extension.ts"])
    await manager.flush()

    let data = try Data(contentsOf: URL(fileURLWithPath: projectSettingsPath))
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    #expect(json?["prompts"] as? [String] == ["./new-prompt.md"])
    #expect(json?["extensions"] as? [String] == ["./updated-extension.ts"])
}

@Test func settingsProjectInMemoryChangeOverridesExternalChangeForSameField() async throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-settings-project-override-\(UUID().uuidString)")
        .path
    let projectDir = URL(fileURLWithPath: tempDir).appendingPathComponent("project").path
    let agentDir = URL(fileURLWithPath: tempDir).appendingPathComponent("agent").path
    try? FileManager.default.createDirectory(atPath: projectDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: agentDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let projectSettingsPath = URL(fileURLWithPath: projectDir).appendingPathComponent(".pi").appendingPathComponent("settings.json").path
    try? FileManager.default.createDirectory(
        atPath: URL(fileURLWithPath: projectSettingsPath).deletingLastPathComponent().path,
        withIntermediateDirectories: true
    )
    try #"{"extensions":["./initial-extension.ts"]}"#.write(
        toFile: projectSettingsPath,
        atomically: true,
        encoding: .utf8
    )

    let manager = SettingsManager.create(projectDir, agentDir)

    try #"{"extensions":["./external-extension.ts"]}"#.write(
        toFile: projectSettingsPath,
        atomically: true,
        encoding: .utf8
    )

    manager.setProjectExtensionPaths(["./in-memory-extension.ts"])
    await manager.flush()

    let data = try Data(contentsOf: URL(fileURLWithPath: projectSettingsPath))
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    #expect(json?["extensions"] as? [String] == ["./in-memory-extension.ts"])
}
