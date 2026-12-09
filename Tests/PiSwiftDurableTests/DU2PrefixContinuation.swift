import Foundation
import Testing
@testable import PiSwiftDurable

/// The release matrix runs the same restart with the tables under pi_.
func openContinuationSqlite(path: String) async throws -> SqliteStorage {
    #if os(macOS)
    guard ProcessInfo.processInfo.environment["PI_DU2_PREFIX"] == "1" else {
        return try await SqliteStorage.open(path: path)
    }
    if FileManager.default.fileExists(atPath: path) {
        // A supplied export already has the prefix. Only legacy seeds need a move.
        let db = try AppleSqliteDatabase(path: path)
        let needsPrefix = try db.get("SELECT 1 FROM sqlite_schema WHERE name = 'durable_schema'") != nil
        try db.close()
        if needsPrefix {
            let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Scripts/durable-fixtures/prefix-continuation.mjs")
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            child.arguments = ["node", script.path, path]
            try child.run()
            child.waitUntilExit()
            try #require(child.terminationStatus == 0)
        }
    }
    return try await SqliteStorage.open(path: path, prefix: "pi_")
    #else
    return try await SqliteStorage.open(path: path)
    #endif
}
