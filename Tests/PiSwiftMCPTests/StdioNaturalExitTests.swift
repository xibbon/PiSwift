#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import PiSwiftMCP

private func waitForStdioCondition(_ condition: () async -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + .seconds(3)
    repeat {
        if await condition() { return true }
        try await Task.sleep(for: .milliseconds(25))
    } while ContinuousClock.now < deadline
    return await condition()
}

// v1.9.0 stdio.test.ts: "kills the children of a server that exited on its own, before any close".
@Test("Cleans up the process group after a natural stdio exit", arguments: [false, true])
func stdioNaturalExit(keepHelperAlive: Bool) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let pidFile = directory.appendingPathComponent("pid")
    defer {
        if let text = try? String(contentsOf: pidFile, encoding: .utf8),
           let helper = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            _ = kill(helper, SIGKILL)
        }
        try? FileManager.default.removeItem(at: directory)
    }
    let script = #"""
    /bin/sh -c '
        signal_log="$1/signals"
        mode="$2"
        on_term() {
            echo TERM >> "$signal_log"
            if [ "$mode" = exit ]; then exit 0; fi
        }
        trap on_term TERM
        touch "$1/ready"
        while [ -d "$1" ]; do
            if [ -f "$1/check" ]; then touch "$1/checked"; fi
            /bin/sleep 0.025
        done
    ' helper "$1" "$2" </dev/null >/dev/null 2>&1 &
    echo "$!" > "$1/pid"
    attempts=0
    while [ ! -f "$1/ready" ]; do
        attempts=$((attempts + 1))
        if [ "$attempts" -ge 80 ] || [ ! -d "$1" ]; then kill -KILL "$!" 2>/dev/null; exit 1; fi
        /bin/sleep 0.025
    done
    echo "helper $!" >&2
    echo '{"jsonrpc":"2.0","method":"ready"}'
    """#
    let transport = StdioTransport(command: "/bin/sh", args: [
        "-c", script, "wrapper", directory.path, keepHelperAlive ? "stay" : "exit"
    ], closeTimeout: .milliseconds(100))
    try await transport.start()

    let naturallyClosed = try await waitForStdioCondition { await transport.processID == nil }
    try #require(naturallyClosed)
    let helperText = try String(contentsOf: pidFile, encoding: .utf8)
    let helper = try #require(pid_t(helperText.trimmingCharacters(in: .whitespacesAndNewlines)))
    #expect(try await transport.receive() == Data(#"{"jsonrpc":"2.0","method":"ready"}"#.utf8))
    await #expect(throws: McpTransportError.connectionClosed(stderr: "helper \(helper)\n")) {
        try await transport.receive()
    }

    let signals = directory.appendingPathComponent("signals")
    let receivedTerm = try await waitForStdioCondition { FileManager.default.fileExists(atPath: signals.path) }
    try #require(receivedTerm)
    if keepHelperAlive {
        await transport.close()
        try Data().write(to: directory.appendingPathComponent("check"))
        let checked = try await waitForStdioCondition {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("checked").path)
        }
        #expect(checked)
        #expect(try String(contentsOf: signals, encoding: .utf8) == "TERM\n")
    } else {
        let exited = try await waitForStdioCondition { kill(helper, 0) == -1 && errno == ESRCH }
        #expect(exited)
        if exited { try FileManager.default.removeItem(at: pidFile) }
        await transport.close()
    }
}
#endif
