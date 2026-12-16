import Foundation
import PiSwiftAI
import PiSwiftAgent

enum BashToolError: LocalizedError, Sendable {
    case operationAborted
    case missingCommand
    case commandTimedOut(seconds: Double, output: String, shellExit: BashShellExit?)
    case commandAborted(output: String)
    case noExitCode(output: String)

    var errorDescription: String? {
        switch self {
        case .operationAborted:
            return "Operation aborted"
        case .missingCommand:
            return "Missing command"
        case let .commandTimedOut(seconds, output, shellExit):
            let suffix = output.isEmpty ? "" : "\n\n"
            var status = "Command timed out after \(bashSecondsText(seconds)) seconds"
            if let shellExit {
                status += ". The shell exited with code \(shellExit.exitCode) after \(bashSecondsText(shellExit.afterSeconds)) seconds, but background processes it started kept writing output until the timeout."
            }
            return "\(output)\(suffix)\(status)"
        case let .commandAborted(output):
            let suffix = output.isEmpty ? "" : "\n\n"
            return "\(output)\(suffix)Command aborted"
        case let .noExitCode(output):
            let suffix = output.isEmpty ? "" : "\n\n"
            return "\(output)\(suffix)Command terminated without an exit code"
        }
    }
}

private func bashSecondsText(_ value: Double) -> String {
    value.rounded() == value ? String(format: "%.0f", value) : String(value)
}

public struct BashToolDetails: Sendable {
    public var truncation: TruncationResult?
    public var fullOutputPath: String?
    public var fullOutputError: String?
}

private let structuredOutputMaxBytes = 1024 * 1024

/// Read the complete output when it fits. Otherwise, keep the first and last 512 KiB.
/// The temp file is the source when output is large, as in the upstream accumulator.
func structuredBashOutput(_ output: String, tempFilePath: String?, writer: OutputFileWriter = .live, fileFailed: Bool = false) -> (content: String, truncated: Bool) {
    let bytes = Data(output.utf8)
    let retainedLimit = DEFAULT_MAX_BYTES * 2
    guard bytes.count > (fileFailed ? retainedLimit : structuredOutputMaxBytes) else {
        return (output, false)
    }
    if fileFailed {
        var start = bytes.count - retainedLimit
        while start < bytes.count && (bytes[start] & 0xC0) == 0x80 { start += 1 }
        let rawTail = Data(bytes[start...])
        let text = String(decoding: rawTail, as: UTF8.self)
        let tail: String
        if let newline = text.firstIndex(of: "\n"), newline < text.index(before: text.endIndex),
           text[text.index(after: newline)...].contains("\n") {
            tail = String(text[text.index(after: newline)...])
        } else {
            tail = text
        }
        return ("[... \(bytes.count - tail.utf8.count) bytes omitted ...]\n\n\(tail)", true)
    }
    let size = bytes.count
    let headSize = structuredOutputMaxBytes / 2
    let tailSize = structuredOutputMaxBytes - headSize
    let head = Data(bytes.prefix(headSize))
    let tail = Data(bytes.suffix(tailSize))

    // Remove an incomplete final character from the head and continuation bytes from the tail.
    var headEnd = head.count
    let headBytes = Array(head)
    let tailBytes = Array(tail)
    let fullBytes = Array(bytes)
    while headEnd > 0 && headEnd < fullBytes.count && (fullBytes[headEnd] & 0xC0) == 0x80 {
        headEnd -= 1
    }
    var tailStart = 0
    while tailStart < tailBytes.count && (tailBytes[tailStart] & 0xC0) == 0x80 {
        tailStart += 1
    }
    let headText = String(decoding: headBytes[..<headEnd], as: UTF8.self)
    let tailText = String(decoding: tailBytes[tailStart...], as: UTF8.self)
    let omitted = size - headSize - tailSize
    return ("\(headText)\n\n[... \(omitted) bytes omitted ...]\n\n\(tailText)", true)
}

public protocol BashOperations: Sendable {
    func execute(_ command: String, options: BashExecutorOptions?) async throws -> BashResult
}

public struct DefaultBashOperations: BashOperations {
    public init() {}

    public func execute(_ command: String, options: BashExecutorOptions?) async throws -> BashResult {
        try await executeBash(command, options: options)
    }
}

public struct BashToolOptions: Sendable {
    public var operations: BashOperations?
    /// Command prefix prepended to every command (e.g., "shopt -s expand_aliases" for alias support)
    public var commandPrefix: String?
    /// Supplies current session metadata at execution time. Default tools expose it.
    public var sessionEnvironment: (@Sendable () -> [String: String])?
    public var exposeSessionEnvironment: Bool
    var outputFileWriter: OutputFileWriter?

    public init(
        operations: BashOperations? = nil,
        commandPrefix: String? = nil,
        sessionEnvironment: (@Sendable () -> [String: String])? = nil,
        exposeSessionEnvironment: Bool = true
    ) {
        self.operations = operations
        self.commandPrefix = commandPrefix
        self.sessionEnvironment = sessionEnvironment
        self.exposeSessionEnvironment = exposeSessionEnvironment
    }
}

public let piSessionEnvironmentVariableNames = [
    "PI_SESSION_ID",
    "PI_SESSION_FILE",
    "PI_PROVIDER",
    "PI_MODEL",
    "PI_REASONING_LEVEL",
]

public func makePiSessionEnvironment(
    sessionId: String,
    sessionFile: String?,
    provider: String?,
    model: String?,
    reasoningLevel: String?
) -> [String: String] {
    [
        "PI_SESSION_ID": sessionId,
        "PI_SESSION_FILE": sessionFile ?? "",
        "PI_PROVIDER": provider ?? "",
        "PI_MODEL": model ?? "",
        "PI_REASONING_LEVEL": reasoningLevel ?? "",
    ]
}

public func createBashTool(cwd: String, options: BashToolOptions? = nil) -> PiSwiftAgent.AgentTool {
    let parameters: [String: AnyCodable] = [
        "type": AnyCodable("object"),
        "properties": AnyCodable([
            "command": ["type": "string", "description": "Shell command to execute"],
            "timeout": ["type": "number", "description": "Timeout in seconds (optional, no default timeout)"],
        ]),
        "required": AnyCodable(["command"]),
    ]
    let outputSchema: [String: AnyCodable] = [
        "type": AnyCodable("object"),
        "properties": AnyCodable([
            "output": [
                "type": "string",
                "description": "Combined stdout and stderr, possibly truncated",
            ],
            "truncated": ["type": "boolean"],
            "full_output_path": ["type": "string", "description": "Full output, when truncated"],
            "full_output_error": ["type": "string", "description": "Why the full output could not be saved, when truncated and saving failed"],
            "exit_code": ["type": "number"],
            "wall_time_seconds": ["type": "number"],
        ]),
        "required": AnyCodable(["output", "truncated", "exit_code", "wall_time_seconds"]),
    ]
    @Sendable func execute(
        _ toolCallId: String,
        _ params: [String: AnyCodable],
        _ signal: CancellationToken?,
        _ onUpdate: AgentToolUpdateCallback?
    ) async throws -> AgentToolResult {
        _ = toolCallId
        if signal?.isCancelled == true {
            throw BashToolError.operationAborted
        }
        guard let command = params["command"]?.value as? String else {
            throw BashToolError.missingCommand
        }
        // Apply command prefix if configured (e.g., "shopt -s expand_aliases" for alias support)
        let resolvedCommand: String
        if let prefix = options?.commandPrefix {
            resolvedCommand = "\(prefix)\n\(command)"
        } else {
            resolvedCommand = command
        }
        let timeoutValue: Double? = doubleValue(params["timeout"])
        _ = try validatedShellTimeout(timeoutValue)
        let operations: BashOperations = options?.operations ?? DefaultBashOperations()

        // Track output for truncation using thread-safe state
        struct TempFileState: Sendable {
            var output: String = ""
            var tempFilePath: String?
            var tempFileHandle: FileHandle?
            var tempFileError: String?
        }
        let state: LockedState<TempFileState> = LockedState(TempFileState())

        // Always capture output for truncation, even without streaming
        let onChunk: @Sendable (String) -> Void = { chunk in
            let (current, tempPath, tempError): (String, String?, String?) = state.withLock { s in
                s.output += chunk
                if options?.outputFileWriter == nil && s.tempFileError == nil {
                    let data: Data
                    if s.output.utf8.count > DEFAULT_MAX_BYTES && s.tempFileHandle == nil {
                        do {
                            let file = try createOutputFileStream(prefix: "pi-bash", extension: ".log")
                            s.tempFilePath = file.path
                            s.tempFileHandle = file.stream
                            data = Data(s.output.utf8)
                        } catch {
                            s.tempFileError = String(describing: error)
                            return (s.output, nil, s.tempFileError)
                        }
                    } else {
                        data = Data(chunk.utf8)
                    }
                    if let handle = s.tempFileHandle {
                        do { try handle.write(contentsOf: data) }
                        catch {
                            s.tempFileError = String(describing: error)
                            try? handle.close()
                            if let path = s.tempFilePath { try? FileManager.default.removeItem(atPath: path) }
                            s.tempFilePath = nil
                            s.tempFileHandle = nil
                        }
                    }
                }
                return (s.output, s.tempFilePath, s.tempFileError)
            }

            // Stream truncated output to callback if provided
            if let onUpdate {
                let truncation = truncateTail(current)
                let text = truncation.content.isEmpty ? "(no output)" : truncation.content
                var detailFields: [String: Any] = [
                    "truncation": [
                        "truncated": truncation.truncated,
                        "truncatedBy": truncation.truncatedBy as Any,
                        "totalLines": truncation.totalLines,
                        "totalBytes": truncation.totalBytes,
                        "outputLines": truncation.outputLines,
                        "outputBytes": truncation.outputBytes,
                    ],
                ]
                if let tempPath { detailFields["fullOutputPath"] = tempPath }
                if let tempError { detailFields["fullOutputError"] = tempError }
                let details: AnyCodable? = truncation.truncated ? AnyCodable(detailFields) : nil
                onUpdate(AgentToolResult(content: [.text(TextContent(text: text))], details: details))
            }
        }

        let startedAt = ContinuousClock.now
        var executorOptions = BashExecutorOptions(
            onChunk: onChunk,
            signal: signal,
            timeoutSeconds: timeoutValue,
            environment: options?.exposeSessionEnvironment == false ? nil : options?.sessionEnvironment?(),
            cwd: cwd
        )
        // Only the tool knows which path it reports in updates and in the final result.
        executorOptions.outputFileWriter = nil
        let result: BashResult
        do {
            result = try await executeBashWithOperations(resolvedCommand, operations: operations, options: executorOptions)
        } catch {
            state.withLock { s in
                try? s.tempFileHandle?.close()
                if let path = s.tempFilePath { try? FileManager.default.removeItem(atPath: path) }
            }
            throw error
        }

        // Get final state and close temp file handle
        let (fullOutput, streamedFile): (String, OutputFileResult?) = state.withLock { s in
            if let handle = s.tempFileHandle {
                do { try handle.close() }
                catch {
                    s.tempFileError = String(describing: error)
                    if let path = s.tempFilePath { try? FileManager.default.removeItem(atPath: path) }
                    s.tempFilePath = nil
                }
                s.tempFileHandle = nil
            }
            let file: OutputFileResult? = s.tempFileError.map { .failed($0) }
                ?? s.tempFilePath.map { .saved($0) }
            return (s.output, file)
        }

        let truncation = truncateTail(fullOutput)
        let outputFile: OutputFileResult? = truncation.truncated
            ? (streamedFile ?? (options?.outputFileWriter ?? .live).write("pi-bash", ".log", Data(fullOutput.utf8))) : nil
        let tempFilePath = outputFile?.path
        let fullOutputError = outputFile?.error
        var outputText = truncation.content.isEmpty ? "(no output)" : truncation.content

        // Build details with truncation info
        var details: AnyCodable? = nil
        if truncation.truncated {
            let fullOutputNote = fullOutputError.map { "Could not save the full output: \($0)" }
                ?? "Full output: \(tempFilePath ?? "unavailable")"
            let startLine = truncation.totalLines - truncation.outputLines + 1
            let endLine = truncation.totalLines

            // Build actionable notice
            if truncation.lastLinePartial {
                var lines = fullOutput.components(separatedBy: "\n")
                if fullOutput.hasSuffix("\n") { lines.removeLast() }
                let lastLineSize = formatSize(lines.indices.contains(startLine - 1) ? lines[startLine - 1].utf8.count : 0)
                outputText += "\n\n[Showing last \(formatSize(truncation.outputBytes)) of line \(startLine) (line is \(lastLineSize)). \(fullOutputNote)]"
            } else if truncation.truncatedBy == "lines" {
                outputText += "\n\n[Showing lines \(startLine)-\(endLine) of \(truncation.totalLines). \(fullOutputNote)]"
            } else {
                outputText += "\n\n[Showing lines \(startLine)-\(endLine) of \(truncation.totalLines) (\(formatSize(DEFAULT_MAX_BYTES)) limit). \(fullOutputNote)]"
            }

            var detailFields: [String: Any] = [
                "truncation": [
                    "truncated": truncation.truncated,
                    "truncatedBy": truncation.truncatedBy as Any,
                    "totalLines": truncation.totalLines,
                    "totalBytes": truncation.totalBytes,
                    "outputLines": truncation.outputLines,
                    "outputBytes": truncation.outputBytes,
                    "lastLinePartial": truncation.lastLinePartial,
                ],
            ]
            if let tempFilePath { detailFields["fullOutputPath"] = tempFilePath }
            if let fullOutputError { detailFields["fullOutputError"] = fullOutputError }
            details = AnyCodable(detailFields)
        }

        if result.cancelled {
            if let timeoutValue, signal?.isCancelled != true {
                throw BashToolError.commandTimedOut(seconds: timeoutValue, output: outputText, shellExit: result.timeoutShellExit)
            }
            throw BashToolError.commandAborted(output: outputText)
        }
        guard let exitCode = result.exitCode else {
            throw BashToolError.noExitCode(output: outputText)
        }
        let structuredOutput = structuredBashOutput(fullOutput, tempFilePath: tempFilePath,
            writer: options?.outputFileWriter ?? .live, fileFailed: fullOutputError != nil)
        let wallTime = ContinuousClock.now - startedAt
        let wallTimeSeconds = Double(wallTime.components.seconds) + Double(wallTime.components.attoseconds) / 1e18
        let structuredContent: [String: Any] = [
            "output": structuredOutput.content,
            "truncated": structuredOutput.truncated,
            "exit_code": exitCode,
            "wall_time_seconds": (wallTimeSeconds * 10).rounded() / 10,
        ]
        var structured = structuredContent
        if structuredOutput.truncated, let tempFilePath {
            structured["full_output_path"] = tempFilePath
        }
        if structuredOutput.truncated, let fullOutputError {
            structured["full_output_error"] = fullOutputError
        }
        if exitCode != 0 {
            outputText += "\n\nCommand exited with code \(exitCode)"
        }
        return AgentToolResult(
            content: [.text(TextContent(text: outputText))],
            details: details,
            structuredContent: AnyCodable(structured),
            isError: exitCode != 0 ? true : nil
        )
    }
    return PiSwiftAgent.AgentTool(
        label: "bash",
        name: "bash",
        description: "Execute a bash command in the current working directory. Returns stdout and stderr. Output is truncated to last \(DEFAULT_MAX_LINES) lines or \(DEFAULT_MAX_BYTES / 1024)KB (whichever is hit first). If truncated, full output is saved to a temp file. Optionally provide a timeout in seconds.",
        parameters: parameters,
        execute: execute,
        executeWithContext: { id, params, signal, onUpdate, context in
            try await createBashTool(cwd: resolveToolExecutionCwd(context, fallback: cwd), options: options)
                .execute(id, params, signal, onUpdate)
        },
        constrainedSampling: .jsonSchema(strict: .prefer),
        outputSchema: outputSchema
    )
}

/// Create a `BashOperations` instance that executes commands locally.
/// Extensions can use this to compose bash behavior without duplicating execution logic.
public func createLocalBashOperations() -> BashOperations {
    DefaultBashOperations()
}
