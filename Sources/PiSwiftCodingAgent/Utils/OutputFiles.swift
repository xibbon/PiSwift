import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Output can contain private data. Create each file with access for its owner only.
private func outputFilePath(prefix: String, extension fileExtension: String) -> String {
    let suffix = (0..<8).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    return FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(suffix)\(fileExtension)").path
}

/// Open a new file without replacing an existing file or following a link.
/// The path overload also permits tests of an existing file and a link.
func createOutputFileStream(at path: String) throws -> FileHandle {
    let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
    guard descriptor >= 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
}

func createOutputFileStream(prefix: String, extension fileExtension: String) throws -> (path: String, stream: FileHandle) {
    let path = outputFilePath(prefix: prefix, extension: fileExtension)
    return (path, try createOutputFileStream(at: path))
}

func writeOutputFile(prefix: String, extension fileExtension: String, data: Data,
                     write: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) },
                     close: (FileHandle) throws -> Void = { try $0.close() }) throws -> String {
    let file = try createOutputFileStream(prefix: prefix, extension: fileExtension)
    do {
        try write(file.stream, data)
        try close(file.stream)
    } catch {
        try? file.stream.close()
        try? FileManager.default.removeItem(atPath: file.path)
        throw error
    }
    return file.path
}

enum OutputFileResult: Sendable {
    case saved(String)
    case failed(String)

    var path: String? {
        if case .saved(let path) = self { return path }
        return nil
    }

    var error: String? {
        if case .failed(let error) = self { return error }
        return nil
    }
}

struct OutputFileWriter: Sendable {
    var write: @Sendable (String, String, Data) -> OutputFileResult

    static let live = OutputFileWriter { prefix, fileExtension, data in
        do { return .saved(try writeOutputFile(prefix: prefix, extension: fileExtension, data: data)) }
        catch { return .failed(String(describing: error)) }
    }
}
