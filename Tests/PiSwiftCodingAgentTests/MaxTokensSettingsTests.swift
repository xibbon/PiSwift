import Foundation
import Testing
@testable import PiSwiftCodingAgent

@Test func settingsManagerPersistsReloadsAndClearsMaxTokens() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("piswift-maxtokens-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let manager = SettingsManager.create(dir.path, dir.path, projectTrusted: false)
    #expect(manager.getMaxTokens() == nil)

    manager.setMaxTokens(4_096)
    #expect(manager.getMaxTokens() == 4_096)

    let reloaded = SettingsManager.create(dir.path, dir.path, projectTrusted: false)
    #expect(reloaded.getMaxTokens() == 4_096)

    reloaded.setMaxTokens(0)
    #expect(reloaded.getMaxTokens() == nil)

    let cleared = SettingsManager.create(dir.path, dir.path, projectTrusted: false)
    #expect(cleared.getMaxTokens() == nil)
}
