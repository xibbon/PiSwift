import Foundation
import PiSwiftAI
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct BashExecutorOptions: Sendable {
    public var onChunk: (@Sendable (String) -> Void)?
    public var signal: CancellationToken?
    public var timeoutSeconds: Double?
    public var environment: [String: String]?
    public var cwd: String?
    // A caller that saves the stream itself sets this to nil for all nested executors.
    var outputFileWriter: OutputFileWriter? = .live

    public init(
        onChunk: (@Sendable (String) -> Void)? = nil,
        signal: CancellationToken? = nil,
        timeoutSeconds: Double? = nil,
        environment: [String: String]? = nil,
        cwd: String? = nil
    ) {
        self.onChunk = onChunk
        self.signal = signal
        self.timeoutSeconds = timeoutSeconds
        self.environment = environment
        self.cwd = cwd
    }
}

struct BashShellExit: Sendable {
    var exitCode: Int
    var afterSeconds: Double
}

public struct BashResult: Sendable {
    public var output: String
    public var exitCode: Int?
    public var cancelled: Bool
    public var truncated: Bool
    public var fullOutputPath: String?
    public var fullOutputError: String?
    var timeoutShellExit: BashShellExit?

    public init(output: String, exitCode: Int?, cancelled: Bool, truncated: Bool, fullOutputPath: String? = nil, fullOutputError: String? = nil) {
        self.output = output
        self.exitCode = exitCode
        self.cancelled = cancelled
        self.truncated = truncated
        self.fullOutputPath = fullOutputPath
        self.fullOutputError = fullOutputError
    }
}

public struct BashExecutorProvider: Sendable {
    public let execute: @Sendable (String, BashExecutorOptions?) async throws -> BashResult
    public let isAvailable: @Sendable () -> Bool

    public init(
        execute: @escaping @Sendable (String, BashExecutorOptions?) async throws -> BashResult,
        isAvailable: @escaping @Sendable () -> Bool = { true }
    ) {
        self.execute = execute
        self.isAvailable = isAvailable
    }
}

public enum BashExecutorRegistry {
    private static let state = LockedState<BashExecutorProvider>(defaultBashProvider)

    public static func register(_ provider: BashExecutorProvider) {
        state.withLock { $0 = provider }
    }

    public static func provider() -> BashExecutorProvider {
        state.withLock { $0 }
    }

    public static func isAvailable() -> Bool {
        provider().isAvailable()
    }
}

public func executeBashWithOperations(
    _ command: String,
    operations: BashOperations,
    options: BashExecutorOptions? = nil
) async throws -> BashResult {
    _ = try validatedShellTimeout(options?.timeoutSeconds)
    let buffer = OutputBuffer()
    var forwardedOptions = options ?? BashExecutorOptions()
    forwardedOptions.onChunk = { chunk in
        buffer.appendText(chunk, onChunk: options?.onChunk)
    }
    var result: BashResult
    do {
        result = try await operations.execute(command, options: forwardedOptions)
    } catch {
        // v1.1.0 bash-executor.ts:122-130: keep partial output when canceled.
        buffer.freeze(onChunk: options?.onChunk)
        guard options?.signal?.isCancelled == true else { throw error }
        let data = buffer.snapshot()
        let truncation = truncateTail(buffer.retainedOutput)
        var file: OutputFileResult?
        if truncation.truncated || buffer.discardedOutput {
            file = forwardedOptions.outputFileWriter?.write("pi-bash", ".log", data)
        }
        return BashResult(
            output: truncation.content, exitCode: nil, cancelled: true,
            truncated: truncation.truncated || buffer.discardedOutput,
            fullOutputPath: file?.path, fullOutputError: file?.error
        )
    }
    buffer.freeze(onChunk: options?.onChunk)
    if buffer.snapshot(matchingRawText: Data(result.output.utf8)) != nil {
        // Keep the chunk boundaries that released long unfinished ANSI sequences.
        let truncation = truncateTail(buffer.retainedOutput)
        result.output = truncation.content
        result.truncated = result.truncated || buffer.discardedOutput || truncation.truncated
    } else {
        // Custom operations can return a tail or a separate result without streaming it.
        var outputStream = BashOutputStream()
        result.output = outputStream.appendText(result.output) + outputStream.finish()
    }
    result.truncated = result.truncated || buffer.discardedOutput
    guard let writer = forwardedOptions.outputFileWriter else { return result }
    if result.truncated && result.fullOutputPath == nil && result.fullOutputError == nil {
        let file = writer.write("pi-bash", ".log", buffer.snapshot())
        result.fullOutputPath = file.path
        result.fullOutputError = file.error
    }
    // A custom operation can return a spill file with raw bytes. Keep its file intact.
    if let path = result.fullOutputPath,
       let bytes = try? Data(contentsOf: URL(fileURLWithPath: path)) {
        var fileStream = BashOutputStream()
        let cleanBytes = buffer.snapshot(matchingRawText: bytes) ??
            Data((fileStream.append(bytes) + fileStream.finish()).utf8)
        if cleanBytes != bytes {
            let file = writer.write("pi-bash", ".log", cleanBytes)
            result.fullOutputPath = file.path
            result.fullOutputError = file.error
        }
    }
    return result
}

public func executeBash(_ command: String, options: BashExecutorOptions? = nil) async throws -> BashResult {
    _ = try validatedShellTimeout(options?.timeoutSeconds)
    return try await executeBashWithOperations(
        command, operations: ProviderBashOperations(provider: BashExecutorRegistry.provider()), options: options
    )
}

private struct ProviderBashOperations: BashOperations {
    let provider: BashExecutorProvider

    func execute(_ command: String, options: BashExecutorOptions?) async throws -> BashResult {
        try await provider.execute(command, options)
    }
}

private let defaultBashProvider: BashExecutorProvider = {
    #if canImport(UIKit)
    return BashExecutorProvider(
        execute: { _, _ in
            BashResult(output: "Not available on iOS", exitCode: 1, cancelled: false, truncated: false)
        },
        isAvailable: { false }
    )
    #else
    return BashExecutorProvider(
        execute: { command, options in
            try await executeSystemBash(command, options: options)
        },
        isAvailable: { true }
    )
    #endif
}()

#if !canImport(UIKit)
/// Runs commands in the system shell, never through `BashExecutorRegistry`. Embedders that
/// bind bash to one session use it, so a provider another session registers cannot take over.
public struct SystemBashOperations: BashOperations {
    public init() {}

    public func execute(_ command: String, options: BashExecutorOptions?) async throws -> BashResult {
        try await executeSystemBash(command, options: options)
    }
}

private func executeSystemBash(_ command: String, options: BashExecutorOptions? = nil) async throws -> BashResult {
    let timeoutSeconds = try validatedShellTimeout(options?.timeoutSeconds)
    let process = Process()
    if let cwd = options?.cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    let shellConfig = try getShellConfig()
    process.executableURL = URL(fileURLWithPath: shellConfig.shell)
    process.arguments = shellConfig.args + [command]
    var environment = ProcessInfo.processInfo.environment
    for name in piSessionEnvironmentVariableNames {
        environment.removeValue(forKey: name)
    }
    if let overrides = options?.environment {
        environment.merge(overrides) { _, override in override }
    }
    process.environment = environment

    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe

    let buffer = OutputBuffer()

    let appendData: @Sendable (Data) -> Void = { data in
        buffer.append(data, onChunk: options?.onChunk)
    }

    // Each pipe has its own queue. Cancel closes the handle after the last read.
    let readers = DispatchGroup()
    func startReader(_ pipe: Pipe, append: @escaping @Sendable (Data) -> Void) -> any DispatchSourceRead {
        let handle = pipe.fileHandleForReading
        let source = DispatchSource.makeReadSource(
            fileDescriptor: handle.fileDescriptor,
            queue: DispatchQueue(label: "PiSwiftCodingAgent.process.read")
        )
        readers.enter()
        source.setEventHandler { [weak source] in
            guard let source, !source.isCancelled else { return }
            do {
                let count = max(1, Int(min(source.data, 65_536)))
                let data = try handle.read(upToCount: count) ?? Data()
                if data.isEmpty { source.cancel() }
                else { append(data) }
            } catch {
                source.cancel()
            }
        }
        source.setCancelHandler {
            #if canImport(Darwin) || canImport(Glibc)
            // Read only the bytes now in the pipe. A child can keep its write end open.
            #if canImport(Darwin)
            // Darwin's FIONREAD macro is not available in Swift.
            let request: UInt = 0x4004667f
            #else
            let request = UInt(FIONREAD)
            #endif
            var remaining: Int32 = 0
            if ioctl(handle.fileDescriptor, request, &remaining) == 0 {
                while remaining > 0 {
                    guard let data = try? handle.read(upToCount: min(Int(remaining), 65_536)),
                          !data.isEmpty else { break }
                    append(data)
                    remaining -= Int32(data.count)
                }
            }
            #endif
            try? handle.close()
            readers.leave()
        }
        source.resume()
        return source
    }
    let stdoutReader = startReader(stdoutPipe, append: appendData)
    let stderrReader = startReader(stderrPipe, append: appendData)

    // Foundation reports exit independently of the queues that drain the pipes.
    let startedAt = ContinuousClock.now
    let shellExit = LockedState<BashShellExit?>(nil)
    let timeoutShellExit = LockedState<BashShellExit?>(nil)
    readers.enter()
    process.terminationHandler = { process in
        let duration = ContinuousClock.now - startedAt
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        shellExit.withLock {
            $0 = BashShellExit(
                exitCode: Int(process.terminationStatus) + (process.terminationReason == .uncaughtSignal ? 128 : 0),
                afterSeconds: (seconds * 10).rounded() / 10
            )
        }
        readers.leave()
    }
    do {
        try process.run()
    } catch {
        process.terminationHandler = nil
        readers.leave()
        stdoutReader.cancel()
        stderrReader.cancel()
        throw error
    }
    try? stdoutPipe.fileHandleForWriting.close()
    try? stderrPipe.fileHandleForWriting.close()

    let spawnedPid = process.processIdentifier
    trackDetachedChildPid(spawnedPid)

    let cancelledFlag = ManagedAtomic(false)

    let removeCancellationHandler = options?.signal?.onCancel {
        cancelledFlag.store(true)
        if process.isRunning { killProcessTree(process.processIdentifier) }
        stdoutReader.cancel()
        stderrReader.cancel()
    }

    var timeoutTimer: DispatchSourceTimer?
    if let timeoutSeconds {
        let timer = DispatchSource.makeTimerSource()
        timer.schedule(deadline: .now() + timeoutSeconds)
        timer.setEventHandler {
            timeoutShellExit.withLock { $0 = shellExit.withLock { $0 } }
            cancelledFlag.store(true)
            if process.isRunning {
                killProcessTree(process.processIdentifier)
            }
            stdoutReader.cancel()
            stderrReader.cancel()
            timer.cancel()
        }
        timer.resume()
        timeoutTimer = timer
    }

    let timeoutTimerRef = timeoutTimer
    return await withCheckedContinuation { continuation in
        readers.notify(queue: .global()) {
            untrackDetachedChildPid(spawnedPid)
            buffer.freeze(onChunk: options?.onChunk)
            removeCancellationHandler?()
            timeoutTimerRef?.cancel()

            let combinedData = buffer.snapshot()
            let cancelled = cancelledFlag.load()

            var output = String(decoding: combinedData, as: UTF8.self)

            var fullOutputFile: OutputFileResult? = nil
            var truncated = false

            let truncation = truncateTail(output)
            if truncation.truncated || buffer.discardedOutput {
                truncated = true
                fullOutputFile = (options ?? BashExecutorOptions()).outputFileWriter?.write("pi-bash", ".log", combinedData)
                output = truncation.content
            }

            var result = BashResult(
                output: output.isEmpty ? "" : output,
                exitCode: cancelled ? nil : Int(process.terminationStatus) + (process.terminationReason == .uncaughtSignal ? 128 : 0),
                cancelled: cancelled,
                truncated: truncated,
                fullOutputPath: fullOutputFile?.path,
                fullOutputError: fullOutputFile?.error
            )
            result.timeoutShellExit = timeoutShellExit.withLock { $0 }
            continuation.resume(returning: result)
        }
    }
}
#endif

private final class ManagedAtomic: Sendable {
    private let state: LockedState<Bool>

    init(_ initial: Bool) {
        state = LockedState(initial)
    }

    func store(_ newValue: Bool) {
        state.withLock { $0 = newValue }
    }

    func load() -> Bool {
        state.withLock { $0 }
    }
}

/// Shared shell output stream for bytes from the system shell and text from custom operations.
struct BashOutputStream: Sendable {
    private var decoder = Utf8StreamDecoder()
    private var pendingAnsi = ""

    mutating func append(_ data: Data) -> String {
        appendText(decoder.decode(data))
    }

    mutating func appendText(_ text: String) -> String {
        let split = splitIncompleteAnsiSuffix(pendingAnsi + text)
        pendingAnsi = split.pending
        return clean(split.complete)
    }

    mutating func finish() -> String {
        let rest = pendingAnsi + decoder.flush()
        pendingAnsi = ""
        return clean(rest)
    }

    private func clean(_ text: String) -> String {
        // v1.1.0 bash-executor.ts:78: strip ANSI before binary and CR removal (decision U4).
        sanitizeBinaryOutput(stripAnsi(text)).replacingOccurrences(of: "\r", with: "")
    }
}

private final class OutputBuffer: Sendable {
    private struct State: Sendable {
        var data = Data()
        var stream = BashOutputStream()
        var receivedByteCount = 0
        var rawText: Data?
        var retainedChunks: [String] = []
        var retainedBytes = 0
        var discardedOutput = false
        var acceptingOutput = true

        mutating func retain(_ text: String) {
            guard !text.isEmpty else { return }
            retainedChunks.append(text)
            retainedBytes += text.utf8.count
            while retainedBytes > DEFAULT_MAX_BYTES * 2 && retainedChunks.count > 1 {
                retainedBytes -= retainedChunks.removeFirst().utf8.count
                discardedOutput = true
            }
        }
    }

    private let state = LockedState(State())

    func append(_ chunk: Data, onChunk: (@Sendable (String) -> Void)?) {
        guard !chunk.isEmpty else { return }
        let text = state.withLock { state in
            guard state.acceptingOutput else { return "" }
            state.receivedByteCount += chunk.count
            let text = state.stream.append(chunk)
            state.data.append(contentsOf: text.utf8)
            state.retain(text)
            return text
        }
        if !text.isEmpty { onChunk?(text) }
    }

    func appendText(_ chunk: String, onChunk: (@Sendable (String) -> Void)?) {
        guard !chunk.isEmpty else { return }
        let text = state.withLock { state in
            guard state.acceptingOutput else { return "" }
            state.receivedByteCount += chunk.utf8.count
            if state.rawText == nil { state.rawText = Data() }
            state.rawText?.append(contentsOf: chunk.utf8)
            let text = state.stream.appendText(chunk)
            state.data.append(contentsOf: text.utf8)
            state.retain(text)
            return text
        }
        if !text.isEmpty { onChunk?(text) }
    }

    func flushPending(onChunk: (@Sendable (String) -> Void)?) {
        let text = state.withLock { state in
            let text = state.stream.finish()
            state.data.append(contentsOf: text.utf8)
            state.retain(text)
            return text
        }
        if !text.isEmpty { onChunk?(text) }
    }

    func freeze(onChunk: (@Sendable (String) -> Void)?) {
        let text = state.withLock { state in
            guard state.acceptingOutput else { return "" }
            state.acceptingOutput = false
            let text = state.stream.finish()
            state.data.append(contentsOf: text.utf8)
            state.retain(text)
            return text
        }
        if !text.isEmpty { onChunk?(text) }
    }

    func snapshot() -> Data {
        state.withLock { $0.data }
    }

    func snapshot(matchingRawText rawText: Data) -> Data? {
        state.withLock { $0.rawText == rawText ? $0.data : nil }
    }

    var retainedOutput: String {
        state.withLock { $0.retainedChunks.joined() }
    }

    var discardedOutput: Bool {
        state.withLock { $0.discardedOutput }
    }

    var receivedByteCount: Int {
        state.withLock { $0.receivedByteCount }
    }
}

private struct Utf8StreamDecoder: Sendable {
    private var pending: [UInt8] = []
    private var atStart = true

    mutating func decode(_ data: Data) -> String {
        pending.append(contentsOf: data)
        var end = pending.count
        // Hold only a valid, incomplete UTF-8 prefix. Invalid bytes must not block later text.
        if let leadIndex = pending.indices.reversed().first(where: { pending[$0] & 0xc0 != 0x80 }) {
            let lead = pending[leadIndex]
            let expectedLength: Int
            switch lead {
            case 0xc2...0xdf: expectedLength = 2
            case 0xe0...0xef: expectedLength = 3
            case 0xf0...0xf4: expectedLength = 4
            default: expectedLength = 0
            }
            let availableLength = pending.count - leadIndex
            if expectedLength > availableLength {
                var valid = true
                if availableLength > 1 {
                    let second = pending[leadIndex + 1]
                    switch lead {
                    case 0xe0: valid = second >= 0xa0
                    case 0xed: valid = second <= 0x9f
                    case 0xf0: valid = second >= 0x90
                    case 0xf4: valid = second <= 0x8f
                    default: break
                    }
                }
                if valid { end = leadIndex }
            }
        }
        let decoded = String(decoding: pending[..<end], as: UTF8.self)
        pending = Array(pending[end...])
        return removeInitialBom(decoded)
    }

    mutating func flush() -> String {
        let decoded = String(decoding: pending, as: UTF8.self)
        pending.removeAll()
        return removeInitialBom(decoded)
    }

    private mutating func removeInitialBom(_ text: String) -> String {
        guard atStart, !text.isEmpty else { return text }
        atStart = false
        return text.hasPrefix("\u{feff}") ? String(text.dropFirst()) : text
    }
}
