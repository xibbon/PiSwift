#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

public struct LegacySessionDirectoryMigration: Sendable {
    public fileprivate(set) var movedFileCount = 0
    /// Source files that still exist because their destinations were in use.
    public fileprivate(set) var skippedConflicts: [String] = []
    public fileprivate(set) var rewrittenParentLinkCount = 0
    public fileprivate(set) var removedFolders: [String] = []
}

private struct SessionDirectoryMove {
    let source: URL
    let target: URL
    let sourcePathKey: String
}

private struct SessionParentReference {
    let file: URL
    let parentPath: String
    let parentPathKey: String
}

/// Move sessions from the old Swift folders in the specified agent profile.
public func migrateLegacySessionDirectories(
    agentDir: String = getAgentDir()
) throws -> LegacySessionDirectoryMigration {
    let manager = FileManager.default
    let root = URL(fileURLWithPath: agentDir, isDirectory: true).appendingPathComponent("sessions", isDirectory: true)
    var report = LegacySessionDirectoryMigration()
    let folders: [URL]
    do {
        // A file can occupy the destination of another pending move. Move out
        // of shorter folder names first. Each move removes one leading hyphen.
        folders = try migrationDirectoryContents(root).sorted {
            $0.lastPathComponent.utf8.count < $1.lastPathComponent.utf8.count
        }
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        return report
    }

    var candidates: [SessionDirectoryMove] = []
    var references: [SessionParentReference] = []
    for folder in folders {
        guard try folder.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType == .directory else { continue }
        for file in try migrationDirectoryContents(folder) where file.pathExtension == "jsonl" {
            guard try file.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType == .regular,
                  let header = try readMigrationHeader(file) else { continue }
            if let parent = header["parentSession"] as? String, parent.hasPrefix("/") {
                references.append(SessionParentReference(file: file, parentPath: parent, parentPathKey: migrationPathKey(parent)))
            }
            guard let cwd = header["cwd"] as? String,
                  folder.lastPathComponent == legacySessionFolderName(forCwd: cwd) else { continue }
            let name = sessionFolderName(forCwd: cwd)
            guard name != folder.lastPathComponent else { continue }
            let target = root.appendingPathComponent(name, isDirectory: true).appendingPathComponent(file.lastPathComponent)
            candidates.append(SessionDirectoryMove(source: file, target: target, sourcePathKey: migrationPathKey(file.path)))
        }
    }

    var moves: [SessionDirectoryMove] = []
    var previousHeaders: [(file: URL, header: Data)] = []
    do {
        for candidate in candidates {
            let folder = candidate.target.deletingLastPathComponent()
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            guard try folder.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType == .directory else {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: folder.path])
            }
            // One exclusive rename keeps an existing file, including a broken symlink.
            if exclusiveRename(candidate.source.path, candidate.target.path) == 0 {
                moves.append(candidate)
            } else if errno == EEXIST {
                report.skippedConflicts.append(candidate.source.path)
            } else {
                throw migrationFileError(errno, candidate.source.path)
            }
        }

        let oldFolders = Set(moves.map { $0.source.deletingLastPathComponent().path })
        for folder in oldFolders.sorted() {
            if try removeEmptyMigrationFolder(folder) { report.removedFolders.append(folder) }
        }

        let targets = Dictionary(uniqueKeysWithValues: moves.map { ($0.sourcePathKey, $0.target) })
        let movedFiles = Dictionary(uniqueKeysWithValues: moves.map { ($0.source, $0.target) })
        for reference in references {
            guard let target = targets[reference.parentPathKey] else { continue }
            let file = movedFiles[reference.file] ?? reference.file
            if let original = try rewriteMigrationParent(in: file, from: reference.parentPath, to: target.path) {
                previousHeaders.append((file, original))
            }
        }
    } catch {
        // Restore the old links and paths so the operation can be retried.
        for (file, header) in previousHeaders.reversed() {
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            try replaceMigrationHeader(in: file, data: data, with: header)
        }
        for move in moves.reversed() {
            try manager.createDirectory(at: move.source.deletingLastPathComponent(), withIntermediateDirectories: true)
            if exclusiveRename(move.target.path, move.source.path) != 0 {
                throw migrationFileError(errno, move.target.path)
            }
        }
        throw error
    }
    report.movedFileCount = moves.count
    report.rewrittenParentLinkCount = previousHeaders.count
    report.skippedConflicts.sort()
    return report
}

private func migrationFileError(_ code: Int32, _ path: String) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: path])
}

private func migrationDirectoryContents(_ folder: URL) throws -> [URL] {
    // Keep the caller's profile path in reports and in new parent links.
    try FileManager.default.contentsOfDirectory(atPath: folder.path)
        .sorted().map { folder.appendingPathComponent($0) }
}

private func migrationPathKey(_ path: String) -> String {
    URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
}

private func removeEmptyMigrationFolder(_ folder: String) throws -> Bool {
    let names = try FileManager.default.contentsOfDirectory(atPath: folder)
    guard names.allSatisfy({ $0 == ".DS_Store" }) else { return false }
    if !names.isEmpty {
        let metadata = (folder as NSString).appendingPathComponent(".DS_Store")
        if unlink(metadata) != 0 && errno != ENOENT { throw migrationFileError(errno, metadata) }
    }
    // rmdir leaves a file in place if one appears after the directory scan.
    if rmdir(folder) == 0 { return true }
    if errno == ENOTEMPTY || errno == ENOENT { return false }
    throw migrationFileError(errno, folder)
}

private func readMigrationHeader(_ file: URL) throws -> [String: Any]? {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var line = Data()
    while let chunk = try handle.read(upToCount: 4096), !chunk.isEmpty {
        if let lf = chunk.firstIndex(of: 0x0A) {
            line.append(chunk[..<lf])
            break
        }
        line.append(chunk)
    }
    return migrationHeader(line)
}

private func migrationHeader(_ line: Data) -> [String: Any]? {
    guard let header = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
          header["type"] as? String == "session" else { return nil }
    return header
}

private func migrationHeaderEnd(in data: Data) -> Data.Index {
    let lf = data.firstIndex(of: 0x0A) ?? data.endIndex
    return lf > data.startIndex && data[lf - 1] == 0x0D ? lf - 1 : lf
}

private func replaceMigrationHeader(in file: URL, data: Data, with header: Data) throws {
    var updated = header
    updated.append(data[migrationHeaderEnd(in: data)...])
    // Keep the modification time used by the picker and continueRecent.
    let modified = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    let manager = FileManager.default
    let directory = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                    appropriateFor: file, create: true)
    defer { try? manager.removeItem(at: directory) }
    let replacement = directory.appendingPathComponent(file.lastPathComponent)
    try updated.write(to: replacement)
    if let modified {
        try manager.setAttributes([.modificationDate: modified], ofItemAtPath: replacement.path)
    }
    _ = try manager.replaceItemAt(file, withItemAt: replacement)
}

private func rewriteMigrationParent(in file: URL, from oldPath: String, to newPath: String) throws -> Data? {
    let data = try Data(contentsOf: file, options: .mappedIfSafe)
    let original = data[..<migrationHeaderEnd(in: data)]
    guard var header = migrationHeader(original), header["parentSession"] as? String == oldPath else { return nil }
    header["parentSession"] = newPath
    try replaceMigrationHeader(in: file, data: data, with: JSONSerialization.data(withJSONObject: header))
    return Data(original)
}

/// Rename without replacing an existing target; sets errno to EEXIST when the target is in use.
private func exclusiveRename(_ source: String, _ target: String) -> Int32 {
    #if canImport(Darwin)
    return renamex_np(source, target, UInt32(RENAME_EXCL))
    #else
    // link() refuses an existing target. Both paths are in the same profile, so on one file system.
    guard link(source, target) == 0 else { return -1 }
    return unlink(source)
    #endif
}
