import Foundation
import PiSwiftChord
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

internal actor LocalBinaryReader: BinaryReader {
    private var fd: Int32
    private let path: String
    private let io: LocalFileIO
    init(fd: Int32, path: String, io: LocalFileIO) { self.fd = fd; self.path = path; self.io = io }
    deinit { if fd >= 0 { _ = closeDescriptor(fd) } }
    private func check(_ context: ChordContext) throws {
        try LocalFS.check(context, path: path)
        if fd < 0 { throw FileError(.invalid, message: "Binary reader is closed", path: path) }
    }
    func info(context: ChordContext) async -> Result<FileInfo, FileError> {
        LocalFS.result {
            try check(context)
            var value = stat()
            guard fstat(fd, &value) == 0 else { throw LocalFS.error(path: path) }
            return try LocalFS.info(path, stats: value)
        }
    }
    func read(offset: Int64, length: Int, context: ChordContext) async -> Result<[UInt8], FileError> {
        do {
            try check(context)
            guard offset >= 0, offset <= LocalFS.maxSafeInteger, length >= 0, Int64(length) <= LocalFS.maxSafeInteger else {
                throw FileError(.invalid, message: "Offset and length must be non-negative safe integers", path: path)
            }
            var bytes: [UInt8] = []
            while bytes.count < length {
                await io.beforeRead?()
                // Recheck the descriptor after a test hook yields to close().
                if fd < 0 { throw FileError(.invalid, message: "Binary reader is closed", path: path) }
                let chunk = try LocalFS.read(fd, offset: offset + Int64(bytes.count), length: min(length - bytes.count, 1024 * 1024), path: path)
                try LocalFS.check(context, path: path)
                if chunk.isEmpty { break }
                bytes.append(contentsOf: chunk)
            }
            return .success(bytes)
        } catch let failure as FileError { return .failure(failure) }
        catch { return .failure(FileError(.unknown, message: String(describing: error), path: path)) }
    }
    func scanLines(options: ScanLinesOptions, context: ChordContext) async -> Result<LineScan, FileError> {
        do {
            try check(context)
            var scanner = try LineScanner(startLine: options.startLine, endLine: options.endLine)
            var offset: Int64 = 0
            while true {
                await io.beforeRead?()
                if fd < 0 { throw FileError(.invalid, message: "Binary reader is closed", path: path) }
                let bytes = try LocalFS.read(fd, offset: offset, length: 64 * 1024, path: path)
                try LocalFS.check(context, path: path)
                if bytes.isEmpty { return .success(scanner.finish()) }
                scanner.push(bytes)
                offset += Int64(bytes.count)
            }
        } catch let failure as FileError { return .failure(FileError(failure.code, message: failure.message, path: path)) }
        catch { return .failure(FileError(.unknown, message: String(describing: error), path: path)) }
    }
    func close(context: ChordContext) async {
        if fd >= 0 { _ = closeDescriptor(fd); fd = -1 }
    }
}

internal actor LocalTextLineReader: TextLineReader {
    private var fd: Int32
    private let path: String
    private let io: LocalFileIO
    private var offset: Int64 = 0
    private var buffered: [UInt8] = []
    private var start = 0
    private var scan = 0
    private var scannedBytes = 0
    private var copiedBytes = 0
    private var decoder = StreamDecoder()
    private var ended = false
    init(fd: Int32, path: String, io: LocalFileIO) { self.fd = fd; self.path = path; self.io = io }
    deinit { if fd >= 0 { _ = closeDescriptor(fd) } }
    internal func workCounts() -> (scanned: Int, copied: Int) { (scannedBytes, copiedBytes) }
    internal func appendDecoded(_ text: String) {
        copiedBytes += text.utf8.count
        buffered.append(contentsOf: text.utf8)
    }
    func readLine(context: ChordContext) async -> Result<TextLine?, FileError> {
        do {
            try LocalFS.check(context, path: path)
            if fd < 0 { throw FileError(.invalid, message: "Text line reader is closed", path: path) }
            while true {
                // UTF-8 LF is one byte. Keep CR in the line, including CR before LF.
                while scan < buffered.count {
                    scannedBytes += 1
                    if buffered[scan] == 0x0a { break }
                    scan += 1
                }
                if scan < buffered.count {
                    let text = String(decoding: buffered[start..<scan], as: UTF8.self)
                    copiedBytes += scan - start
                    start = scan + 1
                    scan = start
                    return .success(TextLine(text: text, terminated: true))
                }
                if ended {
                    if start == buffered.count { return .success(nil) }
                    let text = String(decoding: buffered[start...], as: UTF8.self)
                    copiedBytes += buffered.count - start
                    buffered.removeAll(keepingCapacity: true); start = 0; scan = 0
                    return .success(TextLine(text: text, terminated: false))
                }
                if start == buffered.count {
                    buffered.removeAll(keepingCapacity: true); start = 0; scan = 0
                } else if start > buffered.count / 2 {
                    copiedBytes += buffered.count - start
                    buffered.removeFirst(start)
                    scan -= start; start = 0
                }
                await io.beforeRead?()
                if fd < 0 { throw FileError(.invalid, message: "Text line reader is closed", path: path) }
                let bytes = try LocalFS.read(fd, offset: offset, length: 64 * 1024, path: path)
                try LocalFS.check(context, path: path)
                offset += Int64(bytes.count)
                if bytes.isEmpty { appendDecoded(decoder.decode()); ended = true }
                else { appendDecoded(decoder.decode(bytes)) }
            }
        } catch let failure as FileError { return .failure(failure) }
        catch { return .failure(FileError(.unknown, message: String(describing: error), path: path)) }
    }
    func close(context: ChordContext) async {
        if fd >= 0 { _ = closeDescriptor(fd); fd = -1; buffered.removeAll(); start = 0; scan = 0 }
    }
}

internal actor LocalDirReader: DirReader {
    // The address is used only in actor-isolated, synchronous operations.
    private var address: UInt
    private let path: String
    private var done = false
    init(directory: UnsafeMutablePointer<DIR>, path: String) { address = UInt(bitPattern: directory); self.path = path }
    deinit { if let directory = UnsafeMutablePointer<DIR>(bitPattern: address) { closedir(directory) } }
    func next(maxEntries: Int, context: ChordContext) async -> Result<DirectoryPage, FileError> {
        LocalFS.result {
            try LocalFS.check(context, path: path)
            guard let directory = UnsafeMutablePointer<DIR>(bitPattern: address) else { throw FileError(.invalid, message: "Directory reader is closed", path: path) }
            guard maxEntries > 0, Int64(maxEntries) <= LocalFS.maxSafeInteger else { throw FileError(.invalid, message: "maxEntries must be a positive safe integer", path: path) }
            var entries: [FileInfo] = []
            while !done && entries.count < maxEntries {
                errno = 0
                guard let entry = readdir(directory) else {
                    if errno != 0 { throw LocalFS.error(path: path) }
                    done = true; break
                }
                try LocalFS.check(context, path: path)
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                let entryPath = LocalFS.normalize(path + "/" + name)
                let value: stat
                do { value = try LocalFS.stats(entryPath) }
                catch let failure as FileError { if failure.code == .notFound { continue }; throw failure }
                if let info = try? LocalFS.info(entryPath, stats: value) { entries.append(info) }
            }
            return DirectoryPage(entries: entries, done: done)
        }
    }
    func close(context: ChordContext) async {
        if let directory = UnsafeMutablePointer<DIR>(bitPattern: address) { closedir(directory); address = 0 }
    }
}

private func closeDescriptor(_ fd: Int32) -> Int32 {
    #if canImport(Darwin)
    Darwin.close(fd)
    #else
    Glibc.close(fd)
    #endif
}
