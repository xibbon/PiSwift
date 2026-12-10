import Foundation
import PiSwiftAI
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(macOS)
import Darwin
#endif

/// The largest JSON-RPC message accepted by the upstream MCP transports.
public let mcpDefaultMaxMessageBytes = 16 * 1024 * 1024

public let STATELESS_PROTOCOL_VERSION = "2026-07-28"

public struct McpTransportSendOptions: Sendable {
    /// Cancel this token to stop dispatch and retries. Stateless HTTP also
    /// closes the POST or its response stream.
    public var signal: CancellationToken?
    public var headers: [String: String]

    public init(signal: CancellationToken? = nil, headers: [String: String] = [:]) {
        self.signal = signal
        self.headers = headers
    }
}

/// A pull-based transport. Framing is transport-specific: stdio uses newline
/// delimiters; HTTP sends a single JSON value in each request body.
public protocol McpTransport: Sendable {
    var sendsHeaders: Bool { get }
    func start() async throws
    func send(_ data: Data) async throws
    func send(_ data: Data, options: McpTransportSendOptions) async throws
    func receive() async throws -> Data
    func close() async
    func setProtocolVersion(_ version: String) async
}

public extension McpTransport {
    var sendsHeaders: Bool { false }
    func start() async throws {}
    func setProtocolVersion(_ version: String) async {}

    /// A transport that waits before dispatch must also check the token after
    /// that wait. Implement this overload to check each authorization retry.
    func send(_ data: Data, options: McpTransportSendOptions) async throws {
        guard options.signal?.isCancelled != true else { throw McpError.aborted }
        try await send(data)
    }
}

public protocol McpSessionAwareTransport: McpTransport {
    func hasSessionIdentifier() async -> Bool
}

public enum McpTransportError: Error, Sendable, Equatable {
    case messageTooLarge(limit: Int)
    case stdioMessageTooLarge(limit: Int)
    case stdioUnavailable
    case connectionClosed(stderr: String)
    case invalidResponse(String)
    case responseStreamFailed(String)
}

public struct McpHTTPError: Error, Sendable, Equatable {
    public let status: Int
    public let body: String
    public let message: String

    public init(status: Int, body: String, message: String) {
        self.status = status
        self.body = body
        self.message = message
    }
}

/// A stateless JSON-RPC error with server data or a code outside the Swift Int range.
public struct McpRPCResponseError: LocalizedError, Sendable, Equatable, Codable {
    public let code: Double
    public let message: String
    public let data: AnyCodable?

    public init(code: Double, message: String, data: AnyCodable? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        code = try values.decode(Double.self, forKey: .code)
        message = try values.decode(String.self, forKey: .message)
        data = values.contains(.data) ? try values.decode(AnyCodable.self, forKey: .data) : nil
    }

    public var errorDescription: String? { message }
}

public struct McpAuthRequiredError: LocalizedError, Sendable, Equatable {
    public let status: Int
    public let body: String
    public let wwwAuthenticate: String?
    public var errorDescription: String? { "MCP server requires authentication" }

    public init(status: Int, body: String, wwwAuthenticate: String?) {
        self.status = status
        self.body = body
        self.wwwAuthenticate = wwwAuthenticate
    }
}

public struct McpSessionExpiredError: Error, Sendable, Equatable {
    public let body: String

    public init(body: String) { self.body = body }
}

#if os(macOS)
private let liveStdioProcessGroups = LockedState<Set<pid_t>>([])
private let stdioExitHook: Void = {
    atexit {
        liveStdioProcessGroups.withLock { groups in
            for pid in groups { _ = kill(-pid, SIGTERM) }
        }
    }
}()

private func reapStdioChild(_ pid: pid_t) {
    while waitpid(pid, nil, 0) == -1 && errno == EINTR {}
}

private func waitForStdioExit(_ pid: pid_t) async -> Bool {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .utility).async {
            var info = siginfo_t()
            var result: Int32
            repeat {
                result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT)
            } while result == -1 && errno == EINTR
            continuation.resume(returning: result == 0)
        }
    }
}

// An unreaped group member reserves its PGID on Darwin. If a helper still
// holds a pipe, this short-lived child lets us reap the server immediately.
private func reserveStdioGroup(_ group: pid_t) -> pid_t? {
    var attributes: posix_spawnattr_t?
    guard posix_spawnattr_init(&attributes) == 0 else { return nil }
    defer { posix_spawnattr_destroy(&attributes) }
    guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
          posix_spawnattr_setpgroup(&attributes, group) == 0 else { return nil }
    return "/usr/bin/true".withCString { path in
        var argv: [UnsafeMutablePointer<CChar>?] = [UnsafeMutablePointer(mutating: path), nil]
        var emptyEnvironment: UnsafeMutablePointer<CChar>?
        var child: pid_t = 0
        let error = posix_spawn(&child, path, nil, &attributes, &argv, &emptyEnvironment)
        return error == 0 ? child : nil
    }
}

// Node reports spawn failures with the POSIX error name, not strerror text.
private func stdioSpawnError(_ code: Int32, command: String) -> McpError {
    let name: String
    switch code {
    case ENOENT: name = "ENOENT"
    case EACCES: name = "EACCES"
    case ENOTDIR: name = "ENOTDIR"
    case ELOOP: name = "ELOOP"
    case ENOEXEC: name = "ENOEXEC"
    case ETXTBSY: name = "ETXTBSY"
    case E2BIG: name = "E2BIG"
    case ENOMEM: name = "ENOMEM"
    case EMFILE: name = "EMFILE"
    case ENFILE: name = "ENFILE"
    case EIO: name = "EIO"
    case EINVAL: name = "EINVAL"
    case EAGAIN: name = "EAGAIN"
    case EPERM: name = "EPERM"
    default: name = "UNKNOWN"
    }
    return .connectionFailed("spawn \(command) \(name)")
}

/// A local MCP server with its own process group. `close()` shuts stdin,
/// waits briefly, then signals the entire group, including wrapper children.
public actor StdioTransport: McpTransport {
    private let command: String
    private let args: [String]
    private let env: [String: String]?
    private let inheritEnv: Bool
    private let cwd: String?
    private let debug: Bool
    private let onStderr: (@Sendable (String) -> Void)?
    private let onError: (@Sendable (Error) -> Void)?
    private let maxMessageBytes: Int
    private let maxStderrBytes: Int
    private let closeTimeout: Duration
    private let lines: JsonRpcLineReader
    private var stdoutContinuation: AsyncStream<Data>.Continuation?
    private var stderrContinuation: AsyncStream<Data>.Continuation?
    private var stdoutTask: Task<Void, Never>?
    private var stderrTask: Task<Void, Never>?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var pid: pid_t?
    private var groupMember: pid_t?
    private var closeTask: Task<Void, Never>?
    private var closed = false
    private var exited = false

    public init(
        command: String,
        args: [String] = [],
        env: [String: String]? = nil,
        inheritEnv: Bool = true,
        cwd: String? = nil,
        debug: Bool = false,
        onStderr: (@Sendable (String) -> Void)? = nil,
        onError: (@Sendable (Error) -> Void)? = nil,
        maxMessageBytes: Int = mcpDefaultMaxMessageBytes,
        maxStderrBytes: Int = 64 * 1024,
        closeTimeout: Duration = .seconds(2)
    ) {
        self.command = command
        self.args = args
        self.env = env
        self.inheritEnv = inheritEnv
        self.cwd = cwd
        self.debug = debug
        self.onStderr = onStderr
        self.onError = onError
        self.maxMessageBytes = maxMessageBytes
        self.maxStderrBytes = maxStderrBytes
        self.closeTimeout = closeTimeout
        self.lines = JsonRpcLineReader(maxMessageBytes: maxMessageBytes, maxStderrBytes: maxStderrBytes, onStderr: onStderr, onError: onError)
    }

    deinit {
        stdoutContinuation?.finish()
        stderrContinuation?.finish()
        guard let pid, let groupMember else { return }
        liveStdioProcessGroups.withLock { groups in
            if groups.remove(pid) != nil { _ = kill(-pid, SIGTERM) }
        }
        DispatchQueue.global(qos: .utility).async { reapStdioChild(groupMember) }
    }

    public var processID: Int32? { pid }
    public var stderr: String { get async { await lines.stderr } }

    public static func create(
        command: String,
        args: [String] = [],
        env: [String: String]? = nil,
        cwd: String? = nil,
        debug: Bool = false
    ) throws -> StdioTransport {
        StdioTransport(command: command, args: args, env: env, cwd: cwd, debug: debug)
    }

    public func start() async throws {
        guard !closed else { throw McpError.transportClosed }
        guard pid == nil else { return }

        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        var actions: posix_spawn_file_actions_t? = nil
        var attributes: posix_spawnattr_t? = nil
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_adddup2(&actions, stdin.fileHandleForReading.fileDescriptor, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stdout.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stderr.fileHandleForWriting.fileDescriptor, STDERR_FILENO)
        posix_spawn_file_actions_addclose(&actions, stdin.fileHandleForWriting.fileDescriptor)
        posix_spawn_file_actions_addclose(&actions, stdout.fileHandleForReading.fileDescriptor)
        posix_spawn_file_actions_addclose(&actions, stderr.fileHandleForReading.fileDescriptor)
        if let cwd {
            let directory = NSString(string: cwd).expandingTildeInPath
            let code = directory.withCString { posix_spawn_file_actions_addchdir_np(&actions, $0) }
            guard code == 0 else { throw stdioSpawnError(code, command: command) }
        }
        // Only the three standard descriptors go to the server. A duplicate
        // pipe writer would keep the transport open after a helper redirects it.
        func checkSpawnAttribute(_ result: Int32) throws {
            guard result == 0 else { throw stdioSpawnError(result, command: command) }
        }
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        try checkSpawnAttribute(posix_spawnattr_setflags(&attributes, Int16(flags)))
        try checkSpawnAttribute(posix_spawnattr_setpgroup(&attributes, 0))
        // A Swift worker can block SIGTERM. Start the server with the usual
        // signal dispositions and an empty mask so it can handle shutdown.
        var defaults = sigset_t()
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)
        var mask = sigset_t()
        sigemptyset(&mask)
        try checkSpawnAttribute(posix_spawnattr_setsigdefault(&attributes, &defaults))
        try checkSpawnAttribute(posix_spawnattr_setsigmask(&attributes, &mask))

        var environment = inheritEnv ? ProcessInfo.processInfo.environment : [:]
        for (key, value) in env ?? [:] { environment[key] = value }
        let executable = NSString(string: command).expandingTildeInPath
        var argv = ([executable] + args).map { strdup($0) }
        argv.append(nil)
        var envp = environment.map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var child: pid_t = 0
        let result = argv.withUnsafeMutableBufferPointer { argBuffer in
            envp.withUnsafeMutableBufferPointer { envBuffer in
                posix_spawnp(&child, executable, &actions, &attributes, argBuffer.baseAddress, envBuffer.baseAddress)
            }
        }
        guard result == 0 else {
            throw stdioSpawnError(result, command: command)
        }
        _ = stdioExitHook
        liveStdioProcessGroups.withLock { $0.insert(child) }

        stdin.fileHandleForReading.closeFile()
        stdout.fileHandleForWriting.closeFile()
        stderr.fileHandleForWriting.closeFile()
        stdinPipe = stdin
        stdoutPipe = stdout
        stderrPipe = stderr
        pid = child
        groupMember = child
        let lineReader = lines
        let (stdoutBytes, stdoutSink) = AsyncStream<Data>.makeStream()
        let (stderrBytes, stderrSink) = AsyncStream<Data>.makeStream()
        stdoutContinuation = stdoutSink
        stderrContinuation = stderrSink
        let stdoutTask = Task {
            for await data in stdoutBytes { await lineReader.readStdout(data) }
        }
        let stderrTask = Task {
            for await data in stderrBytes { await lineReader.readStderr(data) }
        }
        self.stdoutTask = stdoutTask
        self.stderrTask = stderrTask
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { stdoutSink.finish() }
            else { stdoutSink.yield(data) }
        }
        let showStderr = debug
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { stderrSink.finish() }
            else {
                stderrSink.yield(data)
                if showStderr { fputs("[mcp-stdio-stderr] \(String(decoding: data, as: UTF8.self))", Foundation.stderr) }
            }
        }
        let serverPID = child
        let exitTask = Task.detached { [weak self] in
            let observed = await waitForStdioExit(serverPID)
            await self?.didExit(serverPID, observed: observed)
        }
        Task { [weak self] in
            await stdoutTask.value
            await stderrTask.value
            await exitTask.value
            await self?.finishNaturalExit()
        }
    }

    private func didExit(_ child: pid_t, observed: Bool) {
        guard pid == child else { return }
        exited = true
        guard observed else {
            // Another reaper can consume the exit status. Drop the group ID.
            liveStdioProcessGroups.withLock { $0.remove(child) }
            groupMember = nil
            return
        }
        guard !closed else { return }
        let inheritedPipe = [stdoutPipe, stderrPipe].contains { pipe in
            guard let pipe else { return false }
            var fd = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            return poll(&fd, 1, 0) <= 0 || (fd.revents & Int16(POLLHUP)) == 0
        }
        if inheritedPipe, let member = reserveStdioGroup(child) {
            groupMember = member
            reapStdioChild(child)
        }
    }

    private func finishNaturalExit() async {
        guard !closed else { return }
        closed = true
        releaseGroup(terminate: true)
        closePipes()
        await lines.end()
    }

    public func send(_ data: Data) async throws {
        guard !closed, let stdinPipe else { throw McpError.transportClosed }
        guard data.count <= maxMessageBytes else { throw McpTransportError.messageTooLarge(limit: maxMessageBytes) }
        var framed = data
        if framed.last != UInt8(ascii: "\n") { framed.append(UInt8(ascii: "\n")) }
        do {
            try stdinPipe.fileHandleForWriting.write(contentsOf: framed)
        } catch {
            throw McpTransportError.connectionClosed(stderr: await lines.stderr)
        }
    }

    public func receive() async throws -> Data {
        if let line = await lines.next() { return line }
        await stderrTask?.value
        throw McpTransportError.connectionClosed(stderr: await lines.stderr)
    }

    public func close() async {
        if let closeTask {
            await closeTask.value
            return
        }
        guard !closed else { return }
        closed = true
        let task = Task { await closeExplicitly() }
        closeTask = task
        await task.value
        closeTask = nil
    }

    private func closeExplicitly() async {
        stdinPipe?.fileHandleForWriting.closeFile()
        stdinPipe = nil
        guard let pid else {
            await lines.end()
            return
        }
        let grace = min(closeTimeout, .milliseconds(500))
        let graceDeadline = ContinuousClock.now + grace
        while !exited && ContinuousClock.now < graceDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        // The parent can exit while a child in its process group keeps
        // running. Check the group itself before deciding it is gone.
        if groupMember != nil { _ = kill(-pid, SIGTERM) }
        let deadline = ContinuousClock.now + closeTimeout
        while groupMember != nil && kill(-pid, 0) == 0 && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        if groupMember != nil && kill(-pid, 0) == 0 {
            _ = kill(-pid, SIGKILL)
            let killDeadline = ContinuousClock.now + .seconds(1)
            while groupMember != nil && kill(-pid, 0) == 0 && ContinuousClock.now < killDeadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        releaseGroup(terminate: false)
        closePipes()
        await stdoutTask?.value
        await stderrTask?.value
        await lines.end()
    }

    private func releaseGroup(terminate: Bool) {
        guard let pid else { return }
        liveStdioProcessGroups.withLock { groups in
            if groups.remove(pid) != nil && terminate { _ = kill(-pid, SIGTERM) }
        }
        if let groupMember {
            if groupMember == pid && exited {
                reapStdioChild(groupMember)
            } else {
                // The close timeout can expire while this child is still alive.
                DispatchQueue.global(qos: .utility).async { reapStdioChild(groupMember) }
            }
        }
        groupMember = nil
        self.pid = nil
    }

    private func closePipes() {
        stdinPipe?.fileHandleForWriting.closeFile()
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        stdoutContinuation?.finish()
        stderrContinuation?.finish()
        stdoutPipe?.fileHandleForReading.closeFile()
        stderrPipe?.fileHandleForReading.closeFile()
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
    }
}

#else
public actor StdioTransport: McpTransport {
    public init(command: String, args: [String] = [], env: [String: String]? = nil, inheritEnv: Bool = true, cwd: String? = nil, debug: Bool = false, onStderr: (@Sendable (String) -> Void)? = nil, onError: (@Sendable (Error) -> Void)? = nil, maxMessageBytes: Int = mcpDefaultMaxMessageBytes, maxStderrBytes: Int = 64 * 1024, closeTimeout: Duration = .seconds(2)) {}
    public static func create(command: String, args: [String] = [], env: [String: String]? = nil, cwd: String? = nil, debug: Bool = false) throws -> StdioTransport { throw McpTransportError.stdioUnavailable }
    public func start() async throws { throw McpTransportError.stdioUnavailable }
    public func send(_ data: Data) async throws { throw McpTransportError.stdioUnavailable }
    public func receive() async throws -> Data { throw McpTransportError.stdioUnavailable }
    public func close() async {}
}
#endif

// Readable texts for `localizedDescription` (shown by `pi mcp list` and `/mcp`); upstream wording.
extension McpTransportError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .messageTooLarge(let limit):
            return "MCP message exceeds \(limit) bytes"
        case .stdioMessageTooLarge(let limit):
            return "MCP stdio message exceeds \(limit) bytes"
        case .stdioUnavailable:
            return "MCP stdio servers are not available on this platform"
        case .connectionClosed(let stderr):
            let tail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return tail.isEmpty ? "Connection closed" : "Connection closed\n\(String(tail.suffix(2_000)))"
        case .invalidResponse(let message), .responseStreamFailed(let message):
            return message
        }
    }
}

extension McpHTTPError: LocalizedError {
    public var errorDescription: String? { message }
}
