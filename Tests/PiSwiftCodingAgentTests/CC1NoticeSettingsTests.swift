import Foundation
import Testing
@testable import PiSwiftCodingAgent

private func cc1Directory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("cc1-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func cc1JSON(_ url: URL) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
}

@Test func fillsInDefaultsForUnsetNotices() {
    // Upstream settings-manager.test.ts: "fills in defaults for unset notices".
    var settings = Settings()
    settings.notices = NoticeSettings(cacheMisses: true)
    #expect(SettingsManager.inMemory(settings).getNotices() == NoticeSettings(
        cacheMisses: true, cacheWarming: false, compactionCosts: false, reasoningDrops: false))
}

@Test func migratesShowCacheMissNoticesToEveryNoticeAndDropsItOnSave() throws {
    // Upstream: "migrates showCacheMissNotices to every notice and drops it on save".
    let root = try cc1Directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("settings.json")
    try Data(#"{"showCacheMissNotices":false}"#.utf8).write(to: path)
    let manager = SettingsManager.create(root.path, root.path)
    #expect(manager.getNotices() == NoticeSettings(cacheMisses: false, cacheWarming: false,
                                                  compactionCosts: false, reasoningDrops: false))
    manager.setNotice(.reasoningDrops, shown: true)
    let saved = try cc1JSON(path)
    #expect(saved["showCacheMissNotices"] == nil)
    #expect(saved["notices"] as? [String: Bool] == ["cacheMisses": false, "cacheWarming": false,
                                                     "compactionCosts": false, "reasoningDrops": true])
}

@Test func writesOnlyTheToggledNoticeToGlobalSettings() throws {
    // Upstream: "writes only the toggled notice to global settings".
    let root = try cc1Directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project")
    let agent = root.appendingPathComponent("agent")
    try FileManager.default.createDirectory(at: project.appendingPathComponent(".pi"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: agent, withIntermediateDirectories: true)
    try Data(#"{"notices":{"cacheMisses":true}}"#.utf8).write(to: project.appendingPathComponent(".pi/settings.json"))
    let manager = SettingsManager.create(project.path, agent.path)
    manager.setNotice(.cacheWarming, shown: false)
    let saved = try cc1JSON(agent.appendingPathComponent("settings.json"))
    #expect(saved["notices"] as? [String: Bool] == ["cacheWarming": false])
    #expect(manager.getNotices() == NoticeSettings(cacheMisses: true, cacheWarming: false,
                                                  compactionCosts: false, reasoningDrops: false))
}

@Test func keepsNoticesAlreadySetOverTheLegacySetting() throws {
    // Upstream: "keeps notices already set over the legacy setting".
    let root = try cc1Directory()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data(#"{"showCacheMissNotices":true,"notices":{"cacheWarming":false}}"#.utf8)
        .write(to: root.appendingPathComponent("settings.json"))
    let manager = SettingsManager.create(root.path, root.path)
    #expect(manager.getNotices() == NoticeSettings(cacheMisses: true, cacheWarming: false,
                                                  compactionCosts: true, reasoningDrops: true))
}

@Test func bundledSchemaDefinesFourNoticesAndLegacyInput() throws {
    // Upstream v1.7.0 schemas/settings.schema.json:613-643, 796-804.
    let url = try #require(BundledConfigSchema.settings.url)
    let schema = try cc1JSON(url)
    let properties = try #require(schema["properties"] as? [String: Any])
    let notices = try #require(properties["notices"] as? [String: Any])
    let keys = try #require(notices["properties"] as? [String: [String: Any]])
    #expect(Set(keys.keys) == Set(["cacheMisses", "cacheWarming", "compactionCosts", "reasoningDrops"]))
    for key in keys.values { #expect(key["default"] as? Bool == false) }
    #expect(properties["enableInstallTelemetry"] == nil)
    let legacy = try #require(properties["showCacheMissNotices"] as? [String: Any])
    #expect(legacy["deprecated"] as? Bool == true)
}
