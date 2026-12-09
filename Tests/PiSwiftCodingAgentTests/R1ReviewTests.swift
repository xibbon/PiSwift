import Foundation
import Testing
@testable import PiSwiftAI
@testable import PiSwiftCodingAgent

@Test func r1InMemorySettingsMigrateLegacyNotices() {
    var settings = Settings()
    settings.showCacheMissNotices = true
    settings.notices = NoticeSettings(cacheWarming: false)
    let manager = SettingsManager.inMemory(settings)
    #expect(manager.getNotices() == NoticeSettings(cacheMisses: true, cacheWarming: false,
        compactionCosts: true, reasoningDrops: true))
    #expect(manager.getGlobalSettings().showCacheMissNotices == nil)
}

@Test func r1InMemorySettingsMigrateLegacySkills() {
    var settings = Settings()
    settings.skills = SkillsSettings(enableSkillCommands: false, customDirectories: ["/tmp/skills"])
    let manager = SettingsManager.inMemory(settings)
    #expect(manager.getGlobalSettings().enableSkillCommands == false)
    #expect(manager.getGlobalSettings().skillPaths == ["/tmp/skills"])
}

@Test func r1StoredCommandAuthIsReadyBeforeSynchronousRead() async throws {
    let auth = AuthStorage(":memory:")
    let marker = FileManager.default.temporaryDirectory.appendingPathComponent("r1-auth-\(UUID())")
    defer { try? FileManager.default.removeItem(at: marker) }
    auth.set("anthropic", credential: .apiKey(ApiKeyCredential(
        key: "!printf run >> '\(marker.path)'; printf token")))
    let registry = ModelRegistry(auth, nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
    let model = try #require(registry.find("anthropic", "claude-sonnet-4-6"))
    #expect(!registry.hasConfiguredAuth(model))
    #expect(!FileManager.default.fileExists(atPath: marker.path))
    await registry.resolveUnknownStoredProviderAuth()
    #expect(registry.hasConfiguredAuth(model))
    #expect(registry.getProviderAuthStatus("anthropic").configured)
    #expect(try String(contentsOf: marker, encoding: .utf8) == "run")
}

@Test func r1CancelledAuthRefreshKeepsPreviousValue() async throws {
    let auth = AuthStorage(":memory:")
    auth.set("anthropic", credential: .apiKey(ApiKeyCredential(key: "token")))
    let registry = ModelRegistry(auth, nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
    #expect(registry.getProviderAuthStatus("anthropic").configured)
    auth.set("anthropic", credential: .apiKey(ApiKeyCredential(key: "!sleep 1; exit 1")))
    let refresh = Task { await registry.refreshProviderAuthStatus("anthropic") }
    refresh.cancel()
    await refresh.value
    #expect(registry.getProviderAuthStatus("anthropic").configured)
}

@Test func r1StructuredBashDoesNotWriteUnreportedFile() throws {
    let marker = FileManager.default.temporaryDirectory.appendingPathComponent("r1-bash-\(UUID())")
    defer { try? FileManager.default.removeItem(at: marker) }
    let writer = OutputFileWriter { _, _, _ in
        try? Data("called".utf8).write(to: marker)
        return .saved(marker.path)
    }
    let result = structuredBashOutput(String(repeating: "a", count: 1_100_000),
        tempFilePath: nil, writer: writer)
    #expect(result.truncated)
    #expect(!FileManager.default.fileExists(atPath: marker.path))
}

private struct R1BashOperations: BashOperations {
    let output: String
    func execute(_ command: String, options: BashExecutorOptions?) async throws -> BashResult {
        options?.onChunk?(output)
        return BashResult(output: output, exitCode: 0, cancelled: false, truncated: false)
    }
}

@Test(arguments: ["\n", "\r\n"])
func r1BashTruncationNoteUsesPartialLineSize(ending: String) async throws {
    let line = String(repeating: "x", count: 60_000)
    let tool = createBashTool(cwd: FileManager.default.currentDirectoryPath,
        options: BashToolOptions(operations: R1BashOperations(output: line + ending)))
    let result = try await tool.execute("bash", ["command": AnyCodable("printf test")], nil, nil)
    let text = result.content.compactMap { block -> String? in
        if case .text(let value) = block { return value.text }
        return nil
    }.joined()
    #expect(text.contains("line is \(formatSize(60_000 + (ending == "\r\n" ? 1 : 0)))"))
    #expect(!text.contains("line is 0B"))
    if let path = (result.details?.value as? [String: Any])?["fullOutputPath"] as? String {
        try? FileManager.default.removeItem(atPath: path)
    }
}

@Test(.timeLimit(.minutes(1)))
@MainActor func r1ExtensionDialogSignalAndTimeoutReturnDefaults() async throws {
    let signal = CancellationToken()
    let task = Task { @MainActor in
        await runExtensionDialog(options: ExtensionUIDialogOptions(signal: signal),
            defaultValue: Optional<String>.none) {
            try? await Task.sleep(for: .seconds(2))
            return "late"
        }
    }
    try await Task.sleep(for: .milliseconds(20))
    signal.cancel()
    #expect(await task.value == nil)
    #expect(signal.activeCancellationHandlerCount == 0)

    let timed = await runExtensionDialog(options: ExtensionUIDialogOptions(timeout: 20),
        defaultValue: false) {
        try? await Task.sleep(for: .seconds(2))
        return true
    }
    #expect(!timed)

    let completedSignal = CancellationToken()
    let completed = await runExtensionDialog(options: ExtensionUIDialogOptions(signal: completedSignal,
        timeout: 2_000), defaultValue: false) { true }
    #expect(completed)
    #expect(completedSignal.activeCancellationHandlerCount == 0)

    let noUI = NoOpHookUIContext()
    #expect(await noUI.confirm("Confirm", "Message", options: .init(signal: signal)) == false)
}
