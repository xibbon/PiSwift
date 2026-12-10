import Foundation

/// Parsed Server-Sent Events frame. Mirrors upstream `pi-mono`'s `ServerSentEvent` shape so
/// providers that fetch via raw HTTP and parse SSE in-process (instead of relying on a vendor
/// SDK) have a consistent typed surface to work against.
public struct ServerSentEvent: Sendable {
    /// `event:` line value (e.g., `"message_start"` for Anthropic). May be `nil` for
    /// generic data-only frames.
    public let event: String?
    /// `data:` lines joined by newline. SSE spec allows multiple `data:` lines per event.
    public let data: String
    /// Original line forms received before joining. Useful for diagnostics when a JSON
    /// payload fails to parse.
    public let raw: [String]
}

/// Parses a streaming HTTP body's bytes into SSE frames. Supports CR, LF, and CRLF line
/// endings, multi-line `data:` fields, comment lines (lines starting with `:`), and the
/// `event:` field. Behaves like `iterateSseMessages` in upstream pi-mono — accumulates lines
/// in a state machine and flushes when an empty line is seen.
public func iterateSseEvents(
    bytes: URLSession.AsyncBytes,
    signal: CancellationToken? = nil
) -> AsyncThrowingStream<ServerSentEvent, Error> {
    AsyncThrowingStream { continuation in
        let task = Task {
            do {
                var lines = SseLineBuffer()
                var state = SseDecoderState()
                for try await byte in bytes {
                    if signal?.isCancelled == true {
                        throw CancellationError()
                    }
                    lines.append(byte)
                    lines.drain(state: &state, final: false) { continuation.yield($0) }
                }
                lines.finish(state: &state) { continuation.yield($0) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
    }
}

/// Parses a byte stream supplied by a custom HTTP transport.
public func iterateSseEvents(
    bytes: AsyncThrowingStream<UInt8, Error>,
    signal: CancellationToken? = nil
) -> AsyncThrowingStream<ServerSentEvent, Error> {
    AsyncThrowingStream { continuation in
        let task = Task {
            do {
                var lines = SseLineBuffer()
                var state = SseDecoderState()
                for try await byte in bytes {
                    if signal?.isCancelled == true { throw CancellationError() }
                    lines.append(byte)
                    lines.drain(state: &state, final: false) { continuation.yield($0) }
                }
                lines.finish(state: &state) { continuation.yield($0) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
    }
}

/// Parses provider-client body chunks into SSE frames.
public func iterateSseEvents(
    body: AsyncThrowingStream<Data, Error>,
    signal: CancellationToken? = nil
) -> AsyncThrowingStream<ServerSentEvent, Error> {
    AsyncThrowingStream { continuation in
        let task = Task {
            do {
                var lines = SseLineBuffer()
                var state = SseDecoderState()
                for try await chunk in body {
                    if signal?.isCancelled == true {
                        throw CancellationError()
                    }
                    lines.append(chunk)
                    lines.drain(state: &state, final: false) { continuation.yield($0) }
                }
                lines.finish(state: &state) { continuation.yield($0) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
    }
}

/// Accumulates body bytes and splits them into lines. Each byte is examined
/// once, so a long line (for example, a base64 image) costs linear time.
struct SseLineBuffer {
    private var bytes: [UInt8] = []
    private(set) var scannedByteCount = 0
    /// The first byte of the current line.
    private var start = 0
    /// The next byte to examine.
    private var scan = 0
    /// A CR ended the last chunk; skip its optional LF when it arrives.
    private var skipLeadingLF = false

    mutating func append(_ byte: UInt8) {
        bytes.append(byte)
    }

    mutating func append(_ data: Data) {
        bytes.append(contentsOf: data)
    }

    /// The next complete line, without its terminator. A CR ends the line at
    /// once; an LF in the next chunk is then skipped as the rest of CRLF.
    mutating func nextLine(final: Bool) -> String? {
        if skipLeadingLF, scan < bytes.count {
            skipLeadingLF = false
            if bytes[scan] == 10 {
                scannedByteCount += 1
                scan += 1
                start = scan
                compact()
            }
        }
        while scan < bytes.count {
            let byte = bytes[scan]
            scannedByteCount += 1
            guard byte == 10 || byte == 13 else {
                scan += 1
                continue
            }
            var next = scan + 1
            if byte == 13 {
                if next == bytes.count {
                    skipLeadingLF = !final
                } else if bytes[next] == 10 {
                    scannedByteCount += 1
                    next += 1
                }
            }
            let line = String(decoding: bytes[start..<scan], as: UTF8.self)
            start = next
            scan = next
            compact()
            return line
        }
        return nil
    }

    /// Bytes after the last line terminator.
    var remainder: String? {
        start < bytes.count ? String(decoding: bytes[start...], as: UTF8.self) : nil
    }

    private mutating func compact() {
        guard start > 0 else { return }
        if start == bytes.count {
            bytes.removeAll(keepingCapacity: true)
        } else if start >= 64 * 1024 && start * 2 >= bytes.count {
            bytes.removeFirst(start)
        } else {
            return
        }
        scan -= start
        start = 0
    }

    fileprivate mutating func drain(state: inout SseDecoderState, final: Bool, _ yield: (ServerSentEvent) -> Void) {
        while let line = nextLine(final: final) {
            if let event = decodeSseLine(line, state: &state) {
                yield(event)
            }
        }
    }

    fileprivate mutating func finish(state: inout SseDecoderState, _ yield: (ServerSentEvent) -> Void) {
        drain(state: &state, final: true, yield)
        if let line = remainder, let event = decodeSseLine(line, state: &state) {
            yield(event)
        }
        if let trailing = flushSseEvent(state: &state) {
            yield(trailing)
        }
    }
}

fileprivate struct SseDecoderState {
    var firstLine = true
    var event: String?
    var data: [String] = []
    var raw: [String] = []
}

private func flushSseEvent(state: inout SseDecoderState) -> ServerSentEvent? {
    if (state.event?.isEmpty ?? true) && state.data.isEmpty {
        state.event = nil
        state.raw = []
        return nil
    }
    let event = ServerSentEvent(
        event: state.event,
        data: state.data.joined(separator: "\n"),
        raw: state.raw
    )
    state.event = nil
    state.data = []
    state.raw = []
    return event
}

private func decodeSseLine(_ originalLine: String, state: inout SseDecoderState) -> ServerSentEvent? {
    var line = originalLine
    if state.firstLine {
        state.firstLine = false
        if line.hasPrefix("\u{FEFF}") { line.removeFirst() }
    }
    if line.isEmpty {
        return flushSseEvent(state: &state)
    }
    state.raw.append(line)
    if line.hasPrefix(":") {
        return nil
    }
    let delimiter = line.firstIndex(of: ":")
    let fieldName: String
    var value: String
    if let delimiter {
        fieldName = String(line[..<delimiter])
        value = String(line[line.index(after: delimiter)...])
    } else {
        fieldName = line
        value = ""
    }
    if value.hasPrefix(" ") {
        value.removeFirst()
    }
    if fieldName == "event" {
        state.event = value
    } else if fieldName == "data" {
        state.data.append(value)
    }
    return nil
}

/// Pull frames from each HTTP chunk in the consuming task. The caller can stop
/// requesting chunks as soon as a terminal provider event arrives.
struct SseFrameDecoder {
    private var lines = SseLineBuffer()
    private var state = SseDecoderState()

    mutating func decode(_ chunk: Data?) -> [ServerSentEvent] {
        var frames: [ServerSentEvent] = []
        if let chunk {
            lines.append(chunk)
            lines.drain(state: &state, final: false) { frames.append($0) }
        } else {
            lines.finish(state: &state) { frames.append($0) }
        }
        return frames
    }
}
