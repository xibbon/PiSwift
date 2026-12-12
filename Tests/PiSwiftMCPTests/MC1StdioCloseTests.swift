#if os(macOS)
import Darwin
import Foundation
import Synchronization
import Testing
@testable import PiSwiftMCP

private enum MC1Server: String, CaseIterable {
    case cooperative, stubborn, escaped
}

private struct MC1Fixture {
    let directory: URL
    let script: URL

    init(directory: URL? = nil) throws {
        script = try #require(Bundle.module.url(forResource: "mc1-stdio-server",
                                               withExtension: "pl", subdirectory: "fixtures"))
        if let directory {
            self.directory = directory
        } else {
            self.directory = FileManager.default.temporaryDirectory.appendingPathComponent("mc1-\(UUID())")
            try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: false)
        }
    }

    func read(_ name: String) -> String? {
        let text = try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
        return text?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func pid(_ name: String) -> pid_t? {
        guard let text = read(name), let pid = pid_t(text), pid > 1 else { return nil }
        return pid
    }

    func cleanUp() {
        for name in ["helper", "server"] {
            if let pid = pid(name), !mc1ProcessIsGone(pid) { _ = kill(pid, SIGKILL) }
        }
        try? FileManager.default.removeItem(at: directory)
    }
}

private func mc1Wait(_ timeout: Duration, until condition: () async -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !(await condition()) {
        guard ContinuousClock.now < deadline else { return false }
        try await Task.sleep(for: .milliseconds(10))
    }
    return true
}

private func mc1ProcessIsGone(_ pid: pid_t) -> Bool {
    kill(pid, 0) == -1 && errno == ESRCH
}

private func mc1Run(
    _ executable: URL, arguments: [String], environment: [String: String]? = nil, log: URL
) async throws -> String {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    process.environment = environment
    try Data().write(to: log)
    let output = try FileHandle(forWritingTo: log)
    defer { try? output.close() }
    process.standardOutput = output
    process.standardError = output
    try process.run()
    defer {
        if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
    }
    try #require(try await mc1Wait(.seconds(10)) { !process.isRunning })
    let text = try String(contentsOf: log, encoding: .utf8)
    try #require(process.terminationReason == .exit && process.terminationStatus == 0, "\(text)")
    return text
}

@Test("Stdio close releases both pipes even if a helper keeps them open",
      .timeLimit(.minutes(1)), arguments: MC1Server.allCases, [false, true])
private func mc1StdioCloseTiming(server: MC1Server, useDefault: Bool) async throws {
    let fixture = try MC1Fixture()
    defer { fixture.cleanUp() }
    let args = [fixture.script.path, server.rawValue, fixture.directory.path]
    let transportEnd = Mutex(0)
    let onError: @Sendable (any Error) -> Void = { error in
        if let error = error as? McpTransportError,
           error == .invalidResponse("MCP stdio server closed with an incomplete JSON-RPC message") {
            transportEnd.withLock { $0 += 1 }
        }
    }
    let transport = useDefault
        ? StdioTransport(command: "/usr/bin/perl", args: args, onError: onError)
        : StdioTransport(command: "/usr/bin/perl", args: args, onError: onError, closeTimeout: .milliseconds(100))
    let clientEnd = Mutex(0)
    let client = McpClient(requestTimeoutMs: 2_000, connectionClosedHandler: {
        clientEnd.withLock { $0 += 1 }
    })
    try await client.connect(transport: transport)
    let launcher = try #require(await transport.processID)
    if server == .escaped {
        try #require(try await mc1Wait(.seconds(2)) {
            guard let pid = fixture.pid("helper") else { return false }
            return await transport.stderr.contains("helper \(pid)\n")
        })
        let pid = try #require(fixture.pid("helper"))
        let output = try await mc1Run(URL(fileURLWithPath: "/bin/ps"),
                                      arguments: ["-o", "pid=,pgid=", "-p", "\(launcher),\(pid)"],
                                      log: fixture.directory.appendingPathComponent("ps"))
        var groups: [pid_t: pid_t] = [:]
        for line in output.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
            if fields.count == 2 { groups[fields[0]] = fields[1] }
        }
        let helperGroup = try #require(groups[pid])
        #expect(groups[launcher] == launcher)
        try #require(helperGroup != launcher)
        print("MC1 escaped launcher PGID=\(launcher) helper PGID=\(helperGroup)")
    }

    let timeout: Duration = useDefault ? .seconds(2) : .milliseconds(100)
    let grace = min(timeout, .milliseconds(500))
    // Allow one poll interval per wait, plus time for scheduling and the small drain.
    let bound = grace + timeout + .seconds(1) + .milliseconds(30) + .seconds(1)
    let elapsed = Mutex<Duration?>(nil)
    let started = ContinuousClock.now
    let closing = Task {
        await transport.close()
        let duration = ContinuousClock.now - started
        elapsed.withLock { $0 = duration }
    }
    try #require(try await mc1Wait(bound) { elapsed.withLock { $0 != nil } }, "close exceeded \(bound)")
    await closing.value
    let duration = try #require(elapsed.withLock { $0 })
    print("MC1 close \(server.rawValue) timeout=\(timeout) elapsed=\(duration)")
    #expect(duration <= bound)
    if server == .stubborn {
        #expect(duration >= grace + timeout)
    }
    #expect(await transport.processID == nil)
    try #require(try await mc1Wait(.seconds(2)) { mc1ProcessIsGone(launcher) })
    try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("server"))
    if server != .stubborn {
        #expect(fixture.read("eof") == String(launcher))
    }

    if server == .escaped {
        let pid = try #require(fixture.pid("helper"))
        try #require(kill(pid, 0) == 0)
        try #require(kill(pid, SIGUSR1) == 0)
        try #require(try await mc1Wait(.seconds(2)) { fixture.read("pipes") != nil })
        #expect(fixture.read("pipes") == "1,1")
        try #require(kill(pid, SIGKILL) == 0)
        try #require(try await mc1Wait(.seconds(2)) { mc1ProcessIsGone(pid) })
        try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("helper"))
    }

    try #require(try await mc1Wait(.seconds(2)) { clientEnd.withLock { $0 == 1 } })
    await client.close()
    await transport.close()
    #expect(clientEnd.withLock { $0 } == 1)
    #expect(transportEnd.withLock { $0 } == (server == .escaped ? 1 : 0))
    await #expect(throws: McpTransportError.connectionClosed(stderr: await transport.stderr)) {
        try await transport.receive()
    }
}

private let mc1HostDirectory = "PI_MC1_STDIO_HOST_DIRECTORY"
private final class MC1TestBundle: NSObject {}

@Test("Host exit terminates the stdio server and its helper", .timeLimit(.minutes(1)))
private func mc1StdioHostExit() async throws {
    if let path = ProcessInfo.processInfo.environment[mc1HostDirectory] {
        let fixture = try MC1Fixture(directory: URL(fileURLWithPath: path))
        let transport = StdioTransport(command: "/usr/bin/perl", args: [fixture.script.path, "host", path])
        try await transport.start()
        try #require(try await mc1Wait(.seconds(2)) {
            guard let pid = fixture.pid("helper") else { return false }
            return await transport.stderr.contains("helper \(pid)\n")
        })
        let pid = try #require(fixture.pid("helper"))
        FileHandle.standardOutput.write(Data("MC1 host helper \(pid)\n".utf8))
        withExtendedLifetime(transport) { Darwin.exit(0) }
    }

    let fixture = try MC1Fixture()
    defer { fixture.cleanUp() }
    let runner = URL(fileURLWithPath: CommandLine.arguments[0])
    var args = ["--testing-library", "swift-testing", "--filter", "PiSwiftMCPTests.mc1StdioHostExit"]
    if runner.lastPathComponent == "swiftpm-testing-helper" {
        let bundle = try #require(Bundle(for: MC1TestBundle.self).executableURL)
        // The helper expects the bundle argument before the Swift Testing arguments.
        args.insert(contentsOf: ["--test-bundle-path", bundle.path], at: 0)
    } else {
        try #require(runner.path.contains(".xctest/Contents/MacOS/"))
    }
    var environment = ProcessInfo.processInfo.environment
    environment[mc1HostDirectory] = fixture.directory.path
    let log = try await mc1Run(runner, arguments: args, environment: environment,
                               log: fixture.directory.appendingPathComponent("host.log"))
    let helper = try #require(fixture.pid("helper"), "\(log)")
    let server = try #require(fixture.pid("server"))
    try #require(log.contains("MC1 host helper \(helper)\n"), "\(log)")
    let exited = ContinuousClock.now
    try #require(try await mc1Wait(.seconds(2)) {
        mc1ProcessIsGone(helper) && mc1ProcessIsGone(server)
    })
    for name in ["helper", "server"] {
        try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent(name))
    }
    print("MC1 host exit helper and server gone after \(ContinuousClock.now - exited)")
    #expect(fixture.read("term") == String(helper))
}
#endif
