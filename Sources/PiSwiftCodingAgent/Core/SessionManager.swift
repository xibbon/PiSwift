import Foundation
import Darwin
import PiSwiftAI
import PiSwiftAgent

/// Strip all control characters (C0/C1) from text for safe display.
private func stripControlCharacters(_ text: String) -> String {
    text.unicodeScalars.filter { scalar in
        // Keep printable characters, spaces, and common whitespace (tab, newline)
        scalar.value >= 0x20 || scalar.value == 0x09 || scalar.value == 0x0A || scalar.value == 0x0D
    }.map { String($0) }.joined()
}

public enum SessionManagerError: LocalizedError, Sendable {
    case entryNotFound(String)
    case invalidSessionFile(String)
    case invalidContextEdit(String)
    case writeFailed(String, Int32)
    case invalidSessionId

    public var errorDescription: String? {
        switch self {
        case .invalidSessionFile(let path):
            return "Session file is not a valid \(APP_NAME) session: \(path). Repair or delete the file."
        case .entryNotFound(let id):
            return "Entry \(id) not found"
        case .invalidContextEdit(let reason):
            return reason
        case .writeFailed(let path, let code):
            return "Could not write session file \(path) (errno \(code))"
        case .invalidSessionId:
            return "Session id must be non-empty, contain only alphanumeric characters, '-', '_', and '.', and start and end with an alphanumeric character"
        }
    }
}

public struct SessionCwdIssue: Sendable, Equatable {
    public let sessionFile: String?
    public let sessionCwd: String
    public let fallbackCwd: String

    public init(sessionFile: String?, sessionCwd: String, fallbackCwd: String) {
        self.sessionFile = sessionFile
        self.sessionCwd = sessionCwd
        self.fallbackCwd = fallbackCwd
    }

    public var errorMessage: String {
        let file = sessionFile.map { "\nSession file: \($0)" } ?? ""
        return "Stored session working directory does not exist: \(sessionCwd)\(file)\nCurrent working directory: \(fallbackCwd)"
    }

    public var prompt: String { "Session cwd does not exist: \(sessionCwd)" }
    public var options: [String] {
        ["Continue in \(fallbackCwd) (asks again next time)",
         "Fork into \(fallbackCwd) (new session ID, original kept)", "Cancel"]
    }
}

public func getMissingSessionCwdIssue(_ manager: SessionManager, fallbackCwd: String) -> SessionCwdIssue? {
    guard let file = manager.getSessionFile() else { return nil }
    let cwd = manager.getCwd()
    guard !cwd.isEmpty, !FileManager.default.fileExists(atPath: cwd) else { return nil }
    return SessionCwdIssue(sessionFile: file, sessionCwd: cwd, fallbackCwd: fallbackCwd)
}

public let CURRENT_SESSION_VERSION = 3

public struct SessionHeader: Sendable {
    public var type: String = "session"
    public var version: Int?
    public var id: String
    public var timestamp: String
    public var cwd: String
    public var parentSession: String?
    public var metadata: [String: AnyCodable]?

    public init(
        type: String = "session",
        version: Int? = nil,
        id: String,
        timestamp: String,
        cwd: String,
        parentSession: String? = nil,
        metadata: [String: AnyCodable]? = nil
    ) {
        self.type = type
        self.version = version
        self.id = id
        self.timestamp = timestamp
        self.cwd = cwd
        self.parentSession = parentSession
        self.metadata = metadata
    }
}

public struct NewSessionOptions: Sendable {
    public var parentSession: String?
    public var id: String?
    public var metadata: [String: AnyCodable]?

    public init(parentSession: String? = nil, id: String? = nil, metadata: [String: AnyCodable]? = nil) {
        self.parentSession = parentSession
        self.id = id
        self.metadata = metadata
    }
}

public protocol SessionEntryBase: Sendable {
    var id: String { get set }
    var parentId: String? { get set }
    var timestamp: String { get set }
}

public struct SessionMessageEntry: SessionEntryBase, Sendable {
    public var type: String = "message"
    public var id: String
    public var parentId: String?
    public var timestamp: String
    public var message: AgentMessage

    public init(type: String = "message", id: String, parentId: String? = nil, timestamp: String, message: AgentMessage) {
        self.type = type
        self.id = id
        self.parentId = parentId
        self.timestamp = timestamp
        self.message = message
    }
}

public struct ThinkingLevelChangeEntry: SessionEntryBase, Sendable {
    public var type: String = "thinking_level_change"
    public var id: String
    public var parentId: String?
    public var timestamp: String
    public var thinkingLevel: String

    public init(type: String = "thinking_level_change", id: String, parentId: String? = nil, timestamp: String, thinkingLevel: String) {
        self.type = type
        self.id = id
        self.parentId = parentId
        self.timestamp = timestamp
        self.thinkingLevel = thinkingLevel
    }
}

public struct ModelChangeEntry: SessionEntryBase, Sendable {
    public var type: String = "model_change"
    public var id: String
    public var parentId: String?
    public var timestamp: String
    public var provider: String
    public var modelId: String

    public init(type: String = "model_change", id: String, parentId: String? = nil, timestamp: String, provider: String, modelId: String) {
        self.type = type
        self.id = id
        self.parentId = parentId
        self.timestamp = timestamp
        self.provider = provider
        self.modelId = modelId
    }
}

public struct CompactionEntry: SessionEntryBase, Sendable {
    public var type: String = "compaction"
    public var id: String
    public var parentId: String?
    public var timestamp: String
    public var summary: String
    public var firstKeptEntryId: String
    public var tokensBefore: Int
    public var details: AnyCodable?
    public var fromHook: Bool?
    public var usage: Usage?
    public var systemMessage: SystemMessage?

    public init(
        type: String = "compaction",
        id: String,
        parentId: String? = nil,
        timestamp: String,
        summary: String,
        firstKeptEntryId: String,
        tokensBefore: Int,
        details: AnyCodable? = nil,
        fromHook: Bool? = nil,
        usage: Usage? = nil,
        systemMessage: SystemMessage? = nil
    ) {
        self.type = type
        self.id = id
        self.parentId = parentId
        self.timestamp = timestamp
        self.summary = summary
        self.firstKeptEntryId = firstKeptEntryId
        self.tokensBefore = tokensBefore
        self.details = details
        self.fromHook = fromHook
        self.usage = usage
        self.systemMessage = systemMessage
    }
}

public struct UsageEntry: SessionEntryBase, Sendable {
    public var type: String = "usage"
    public var id: String
    public var parentId: String?
    public var timestamp: String
    public var kind: String
    public var provider: String
    public var model: String
    public var usage: Usage
    public var note: String?

    public init(id: String, parentId: String? = nil, timestamp: String, kind: String, provider: String, model: String, usage: Usage, note: String? = nil) {
        self.id = id; self.parentId = parentId; self.timestamp = timestamp
        self.kind = kind; self.provider = provider; self.model = model; self.usage = usage; self.note = note
    }
}

public struct ContextEditEntry: SessionEntryBase, Sendable {
    public var type: String = "context_edit"
    public var id: String
    public var parentId: String?
    public var timestamp: String
    public var targetId: String
    /// Nil encodes as JSON null and omits the target from model context.
    public var replacement: HookMessageContent?

    public init(id: String, parentId: String? = nil, timestamp: String, targetId: String, replacement: HookMessageContent?) {
        self.id = id; self.parentId = parentId; self.timestamp = timestamp
        self.targetId = targetId; self.replacement = replacement
    }
}

public struct BranchSummaryEntry: SessionEntryBase, Sendable {
    public var type: String = "branch_summary"
    public var id: String
    public var parentId: String?
    public var timestamp: String
    public var fromId: String
    public var summary: String
    public var details: AnyCodable?
    public var fromHook: Bool?
    public var usage: Usage?

    public init(
        type: String = "branch_summary",
        id: String,
        parentId: String? = nil,
        timestamp: String,
        fromId: String,
        summary: String,
        details: AnyCodable? = nil,
        fromHook: Bool? = nil,
        usage: Usage? = nil
    ) {
        self.type = type
        self.id = id
        self.parentId = parentId
        self.timestamp = timestamp
        self.fromId = fromId
        self.summary = summary
        self.details = details
        self.fromHook = fromHook
        self.usage = usage
    }
}

public struct CustomEntry: SessionEntryBase, Sendable {
    public var type: String = "custom"
    public var id: String
    public var parentId: String?
    public var timestamp: String
    public var customType: String
    public var data: AnyCodable?
}

public struct CustomMessageEntry: SessionEntryBase, Sendable {
    public var type: String = "custom_message"
    public var id: String
    public var parentId: String?
    public var timestamp: String
    public var customType: String
    public var content: HookMessageContent
    public var details: AnyCodable?
    public var display: Bool
}

public struct LabelEntry: SessionEntryBase, Sendable {
    public var type: String = "label"
    public var id: String
    public var parentId: String?
    public var timestamp: String
    public var targetId: String
    public var label: String?
}

public struct SessionInfoEntry: SessionEntryBase, Sendable {
    public var type: String = "session_info"
    public var id: String
    public var parentId: String?
    public var timestamp: String
    public var name: String?
}

public enum SessionEntry: Sendable {
    case message(SessionMessageEntry)
    case thinkingLevel(ThinkingLevelChangeEntry)
    case modelChange(ModelChangeEntry)
    case usage(UsageEntry)
    case compaction(CompactionEntry)
    case branchSummary(BranchSummaryEntry)
    case custom(CustomEntry)
    case customMessage(CustomMessageEntry)
    case contextEdit(ContextEditEntry)
    case label(LabelEntry)
    case sessionInfo(SessionInfoEntry)

    public var type: String {
        switch self {
        case .message: return "message"
        case .thinkingLevel: return "thinking_level_change"
        case .modelChange: return "model_change"
        case .usage: return "usage"
        case .compaction: return "compaction"
        case .branchSummary: return "branch_summary"
        case .custom: return "custom"
        case .customMessage: return "custom_message"
        case .contextEdit: return "context_edit"
        case .label: return "label"
        case .sessionInfo: return "session_info"
        }
    }

    public var id: String {
        get {
            switch self {
            case .message(let entry): return entry.id
            case .thinkingLevel(let entry): return entry.id
            case .modelChange(let entry): return entry.id
            case .usage(let entry): return entry.id
            case .compaction(let entry): return entry.id
            case .branchSummary(let entry): return entry.id
            case .custom(let entry): return entry.id
            case .customMessage(let entry): return entry.id
            case .contextEdit(let entry): return entry.id
            case .label(let entry): return entry.id
            case .sessionInfo(let entry): return entry.id
            }
        }
        set {
            switch self {
            case .message(var entry):
                entry.id = newValue
                self = .message(entry)
            case .thinkingLevel(var entry):
                entry.id = newValue
                self = .thinkingLevel(entry)
            case .modelChange(var entry):
                entry.id = newValue
                self = .modelChange(entry)
            case .usage(var entry):
                entry.id = newValue
                self = .usage(entry)
            case .compaction(var entry):
                entry.id = newValue
                self = .compaction(entry)
            case .branchSummary(var entry):
                entry.id = newValue
                self = .branchSummary(entry)
            case .custom(var entry):
                entry.id = newValue
                self = .custom(entry)
            case .customMessage(var entry):
                entry.id = newValue
                self = .customMessage(entry)
            case .contextEdit(var entry):
                entry.id = newValue
                self = .contextEdit(entry)
            case .label(var entry):
                entry.id = newValue
                self = .label(entry)
            case .sessionInfo(var entry):
                entry.id = newValue
                self = .sessionInfo(entry)
            }
        }
    }

    public var parentId: String? {
        get {
            switch self {
            case .message(let entry): return entry.parentId
            case .thinkingLevel(let entry): return entry.parentId
            case .modelChange(let entry): return entry.parentId
            case .usage(let entry): return entry.parentId
            case .compaction(let entry): return entry.parentId
            case .branchSummary(let entry): return entry.parentId
            case .custom(let entry): return entry.parentId
            case .customMessage(let entry): return entry.parentId
            case .contextEdit(let entry): return entry.parentId
            case .label(let entry): return entry.parentId
            case .sessionInfo(let entry): return entry.parentId
            }
        }
        set {
            switch self {
            case .message(var entry):
                entry.parentId = newValue
                self = .message(entry)
            case .thinkingLevel(var entry):
                entry.parentId = newValue
                self = .thinkingLevel(entry)
            case .modelChange(var entry):
                entry.parentId = newValue
                self = .modelChange(entry)
            case .usage(var entry):
                entry.parentId = newValue
                self = .usage(entry)
            case .compaction(var entry):
                entry.parentId = newValue
                self = .compaction(entry)
            case .branchSummary(var entry):
                entry.parentId = newValue
                self = .branchSummary(entry)
            case .custom(var entry):
                entry.parentId = newValue
                self = .custom(entry)
            case .customMessage(var entry):
                entry.parentId = newValue
                self = .customMessage(entry)
            case .contextEdit(var entry):
                entry.parentId = newValue
                self = .contextEdit(entry)
            case .label(var entry):
                entry.parentId = newValue
                self = .label(entry)
            case .sessionInfo(var entry):
                entry.parentId = newValue
                self = .sessionInfo(entry)
            }
        }
    }

    public var timestamp: String {
        switch self {
        case .message(let entry): return entry.timestamp
        case .thinkingLevel(let entry): return entry.timestamp
        case .modelChange(let entry): return entry.timestamp
        case .usage(let entry): return entry.timestamp
        case .compaction(let entry): return entry.timestamp
        case .branchSummary(let entry): return entry.timestamp
        case .custom(let entry): return entry.timestamp
        case .customMessage(let entry): return entry.timestamp
        case .contextEdit(let entry): return entry.timestamp
        case .label(let entry): return entry.timestamp
        case .sessionInfo(let entry): return entry.timestamp
        }
    }
}

public enum FileEntry: Sendable {
    case session(SessionHeader)
    case entry(SessionEntry)

    public var type: String {
        switch self {
        case .session: return "session"
        case .entry(let entry): return entry.type
        }
    }
}

public struct SessionTreeNode: Sendable {
    public var entry: SessionEntry
    public var children: [SessionTreeNode]
    public var label: String?
}

public struct SessionContext: Sendable {
    public var messages: [AgentMessage]
    public var thinkingLevel: String
    public var model: (provider: String, modelId: String)?
}

public struct ProjectedSessionEntry: Sendable {
    public var sourceEntry: SessionEntry
    public var messages: [AgentMessage]
}

public struct SessionProjection: Sendable {
    public var entries: [ProjectedSessionEntry]
    public var messages: [AgentMessage]
    public var thinkingLevel: String
    public var model: (provider: String, modelId: String)?
}

public struct SessionInfo: Sendable {
    public var path: String
    public var id: String
    public var cwd: String
    public var name: String?
    public var created: Date
    public var modified: Date
    public var messageCount: Int
    public var firstMessage: String
    public var allMessagesText: String
}

public func parseSessionEntries(_ content: String, cancellationAware: Bool = false) -> [FileEntry] {
    parseSessionEntries(content, cancellationAware: cancellationAware, orderedParser: { try OrderedJSON.parse($0, allowDuplicateKeys: true) })
}

// Injectable parser lets tests count selective second parses without global state.
func parseSessionEntries(_ content: String, cancellationAware: Bool = false, orderedParser: (String) throws -> OrderedJSON) -> [FileEntry] {
    let normalized = content.hasPrefix("\u{FEFF}") ? String(content.dropFirst()) : content
    let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
    var entries: [FileEntry] = []

    for line in lines {
        if cancellationAware && Task.isCancelled { return [] }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { continue }
        guard let data = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { continue }

        if type == "session" {
            if let header = decodeSessionHeader(json) {
                entries.append(.session(header))
            }
        } else if let entry = decodeSessionEntry(json, ordered: (isSystemMessageLine(json) || jsonObjectCarriesToolArguments(json)) ? try? orderedParser(trimmed) : nil) {
            entries.append(.entry(entry))
        }
    }

    if let first = entries.first {
        if case .session = first {
            return entries
        }
    }
    return []
}

@discardableResult
public func migrateSessionEntries(_ entries: inout [FileEntry]) -> Bool {
    guard let headerIndex = entries.firstIndex(where: { if case .session = $0 { return true } else { return false } }) else {
        return false
    }
    guard case .session(var header) = entries[headerIndex] else { return false }
    let version = header.version ?? 1
    if version >= CURRENT_SESSION_VERSION {
        return false
    }

    // v1 → v2: add id/parentId tree structure
    if version < 2 {
        var ids: Set<String> = Set()
        var prevId: String? = nil

        for i in 0..<entries.count {
            switch entries[i] {
            case .session:
                continue
            case .entry(var entry):
                if entry.id.isEmpty {
                    entry.id = generateId(existing: ids)
                }
                entry.parentId = prevId
                prevId = entry.id
                entries[i] = .entry(entry)
                ids.insert(entry.id)
            }
        }
    }

    // v2 → v3: rename hookMessage role to custom
    // Note: This is handled during decoding - hookMessage is decoded as custom role

    // Update header version
    header.version = CURRENT_SESSION_VERSION
    entries[headerIndex] = .session(header)
    return true
}

public func sessionEntryToContextMessages(_ entry: SessionEntry) -> [AgentMessage] {
    switch entry {
    case .message(let message):
        return [message.message]
    case .customMessage(let custom):
        let hook = HookMessage(customType: custom.customType, content: custom.content, display: custom.display,
                               details: custom.details, timestamp: parseTimestamp(custom.timestamp))
        return [makeHookAgentMessage(hook)]
    case .branchSummary(let summary):
        guard !summary.summary.isEmpty else { return [] }
        return [makeBranchSummaryAgentMessage(BranchSummaryMessage(summary: summary.summary,
                              fromId: summary.fromId, timestamp: parseTimestamp(summary.timestamp)))]
    case .compaction(let compaction):
        let summary = makeCompactionSummaryAgentMessage(CompactionSummaryMessage(summary: compaction.summary,
                              tokensBefore: compaction.tokensBefore, timestamp: parseTimestamp(compaction.timestamp)))
        return (compaction.systemMessage.map { [.system($0)] } ?? []) + [summary]
    default:
        return []
    }
}

private func sessionPath(_ entries: [SessionEntry], _ leafId: String?, _ byId: [String: SessionEntry]) -> [SessionEntry] {
    if leafId == "null" { return [] }
    guard let leaf = leafId.flatMap({ byId[$0] }) ?? (leafId == nil ? entries.last : nil) else { return [] }
    var path: [SessionEntry] = []
    var current: SessionEntry? = leaf
    var seen: Set<String> = []
    while let entry = current, seen.insert(entry.id).inserted {
        path.append(entry)
        current = entry.parentId.flatMap { byId[$0] }
    }
    return path.reversed()
}

public func buildContextEntries(_ entries: [SessionEntry], _ leafId: String? = nil,
                                _ byId: [String: SessionEntry]? = nil) -> [SessionEntry] {
    let index = byId ?? Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
    let path = sessionPath(entries, leafId, index)
    guard let compactionIndex = path.lastIndex(where: { if case .compaction = $0 { return true }; return false }),
          case .compaction(let compaction) = path[compactionIndex] else { return path }
    var result = [path[compactionIndex]]
    if compactionIndex > 0, let keptIndex = path[..<compactionIndex].firstIndex(where: { $0.id == compaction.firstKeptEntryId }) {
        for entry in path[keptIndex..<compactionIndex] {
            if case .message(let message) = entry, case .system = message.message { continue }
            result.append(entry)
        }
    }
    result.append(contentsOf: path.dropFirst(compactionIndex + 1))
    return result
}

public func projectContextEntry(_ entry: SessionEntry, _ edit: ContextEditEntry?) -> [AgentMessage] {
    let messages = sessionEntryToContextMessages(entry)
    guard let edit else { return messages }
    guard let replacement = edit.replacement else { return [] }
    return messages.map { message in
        switch message {
        case .user(var user):
            switch replacement {
            case .text(let text): user.content = .text(text)
            case .blocks(let blocks): user.content = .blocks(blocks)
            }
            return .user(user)
        case .assistant(var assistant):
            switch replacement {
            case .text(let text): assistant.content = [.text(TextContent(text: text))]
            case .blocks(let blocks): assistant.content = blocks
            }
            return .assistant(assistant)
        case .toolResult(var result):
            switch replacement {
            case .text(let text): result.content = [.text(TextContent(text: text))]
            case .blocks(let blocks): result.content = blocks
            }
            return .toolResult(result)
        case .custom(var custom):
            if var payload = custom.payload?.jsonValue as? [String: Any] {
                switch replacement {
                case .text(let text): payload["content"] = text
                case .blocks(let blocks): payload["content"] = blocks.map(contentBlockToDict)
                }
                custom.payload = AnyCodable(payload)
            }
            return .custom(custom)
        case .system:
            return message
        }
    }
}

public func buildSessionProjection(_ entries: [SessionEntry], _ leafId: String? = nil,
                                   _ byId: [String: SessionEntry]? = nil) -> SessionProjection {
    let index = byId ?? Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
    let path = sessionPath(entries, leafId, index)
    var thinkingLevel = "off"
    var model: (provider: String, modelId: String)?
    for entry in path {
        switch entry {
        case .thinkingLevel(let change): thinkingLevel = change.thinkingLevel
        case .modelChange(let change): model = (change.provider, change.modelId)
        case .message(let message):
            if case .assistant(let assistant) = message.message { model = (assistant.provider, assistant.model) }
        default: break
        }
    }
    let contextEntries = buildContextEntries(entries, leafId, index)
    var edits: [String: ContextEditEntry] = [:]
    for entry in contextEntries {
        if case .contextEdit(let edit) = entry { edits[edit.targetId] = edit }
    }
    let projected = contextEntries.enumerated().map { position, entry in
        let messages: [AgentMessage]
        if position > 0, case .compaction = entry { messages = [] }
        else { messages = projectContextEntry(entry, edits[entry.id]) }
        return ProjectedSessionEntry(sourceEntry: entry, messages: messages)
    }
    return SessionProjection(entries: projected, messages: projected.flatMap(\.messages),
                             thinkingLevel: thinkingLevel, model: model)
}

public func buildSessionContext(_ entries: [SessionEntry], _ leafId: String? = nil,
                                _ byId: [String: SessionEntry]? = nil) -> SessionContext {
    let projection = buildSessionProjection(entries, leafId, byId)
    return SessionContext(messages: projection.messages, thinkingLevel: projection.thinkingLevel, model: projection.model)
}

public func loadEntriesFromFile(_ filePath: String) -> [FileEntry] {
    guard FileManager.default.fileExists(atPath: filePath),
          let content = try? String(contentsOfFile: filePath, encoding: .utf8) else {
        return []
    }
    let entries = parseSessionEntries(content)
    guard let first = entries.first, case .session = first else {
        return []
    }
    // A later append must not join the last record or a torn fragment.
    // Do not change files that did not pass the header check above.
    if !content.isEmpty, !content.hasSuffix("\n"),
       let handle = FileHandle(forWritingAtPath: filePath) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data([0x0a]))
    }
    return entries
}

private func readSessionHeaderForDiscovery(
    _ filePath: String, onInvalidSession: (SessionManagerError) -> Void = { _ in }
) -> SessionHeader? {
    guard let handle = FileHandle(forReadingAtPath: filePath) else { return nil }
    defer { try? handle.close() }
    func candidate(_ line: Data) -> (parsed: Bool, header: SessionHeader?) {
        guard var text = String(data: line, encoding: .utf8) else { return (false, nil) }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (false, nil) }
        guard json["type"] as? String == "session" else { return (true, nil) }
        return (true, decodeSessionHeader(json))
    }
    var line = Data()
    var scanned = 0
    func finish(_ header: SessionHeader?) -> SessionHeader? {
        if header == nil && scanned > 0 {
            onInvalidSession(.invalidSessionFile(filePath))
        }
        return header
    }
    while scanned < 1_048_576 {
        let chunk: Data
        do {
            chunk = try handle.read(upToCount: min(4096, 1_048_576 - scanned)) ?? Data()
        } catch {
            return nil
        }
        if chunk.isEmpty { return finish(candidate(line).header) }
        scanned += chunk.count
        for byte in chunk {
            if byte == 0x0a {
                let result = candidate(line)
                if result.parsed { return finish(result.header) }
                line.removeAll(keepingCapacity: true)
            } else { line.append(byte) }
        }
    }
    // A header at the exact bound is valid only if the file ends there.
    do {
        if let extra = try handle.read(upToCount: 1), !extra.isEmpty { return nil }
    } catch { return nil }
    return finish(candidate(line).header)
}

public func isValidSessionFile(_ filePath: String) -> Bool { readSessionHeaderForDiscovery(filePath) != nil }

private func sessionFileModificationDate(_ path: String) -> Date {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
          let date = attributes[.modificationDate] as? Date else { return .distantPast }
    return date
}

private func sessionFiles(in directory: String) -> [String] {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return [] }
    let url = URL(fileURLWithPath: directory)
    return names.filter { $0.hasSuffix(".jsonl") }.map { url.appendingPathComponent($0).path }
}

private func newestSessionFiles(_ files: [String]) -> [String] {
    files.map { (modified: sessionFileModificationDate($0), path: $0) }
        .sorted { ($0.modified, $0.path) > ($1.modified, $1.path) }
        .map(\.path)
}

public func findMostRecentSession(_ dir: String, cwd: String? = nil) -> String? {
    let directories = cwd.map { SessionDirectories(cwd: $0, candidate: dir).read } ?? [dir]
    return findSession(in: directories, cwd: cwd)
}

private func findSession(
    in directories: [String], cwd: String?, id: String? = nil,
    onInvalidSession: (SessionManagerError) -> Void = { _ in }
) -> String? {
    let files = newestSessionFiles(directories.flatMap(sessionFiles(in:)))
    let resolvedCwd = cwd.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
    return files.first { path in
        guard let header = readSessionHeaderForDiscovery(path, onInvalidSession: onInvalidSession) else {
            return false
        }
        if let id, header.id != id { return false }
        guard let resolvedCwd else { return true }
        return !header.cwd.isEmpty && URL(fileURLWithPath: header.cwd).standardizedFileURL.path == resolvedCwd
    }
}

private func isMessageWithContent(_ message: AgentMessage) -> Bool {
    switch message {
    case .user, .assistant:
        return true
    default:
        return false
    }
}

private func extractTextContent(_ message: AgentMessage) -> String {
    switch message {
    case .user(let user):
        return extractUserContentText(user.content)
    case .assistant(let assistant):
        return assistant.content.compactMap { block -> String? in
            if case .text(let text) = block { return text.text }
            return nil
        }.joined(separator: " ")
    default:
        return ""
    }
}

private func extractUserContentText(_ content: UserContent) -> String {
    switch content {
    case .text(let text):
        return text
    case .blocks(let blocks):
        return blocks.compactMap { block -> String? in
            if case .text(let text) = block { return text.text }
            return nil
        }.joined(separator: " ")
    }
}

private func loadSessionEntriesForListing(_ filePath: String) -> [FileEntry] {
    guard let handle = FileHandle(forReadingAtPath: filePath) else { return [] }
    defer { try? handle.close() }
    var data = Data()
    while !Task.isCancelled {
        let chunk: Data
        do { chunk = try handle.read(upToCount: 64 * 1024) ?? Data() }
        catch { return [] }
        if chunk.isEmpty { break }
        data.append(chunk)
    }
    guard !Task.isCancelled, let content = String(data: data, encoding: .utf8) else { return [] }
    return parseSessionEntries(content, cancellationAware: true)
}

private func buildSessionInfo(_ filePath: String) -> SessionInfo? {
    if Task.isCancelled { return nil }
    let entries = loadSessionEntriesForListing(filePath)
    if Task.isCancelled { return nil }
    guard let first = entries.first, case .session(let header) = first else {
        return nil
    }

    let stats = (try? FileManager.default.attributesOfItem(atPath: filePath)) ?? [:]
    let modified = stats[.modificationDate] as? Date ?? Date()
    let created = ISO8601DateFormatter().date(from: header.timestamp) ?? modified

    var messageCount = 0
    var firstMessage = ""
    var allMessages: [String] = []
    var name: String?

    for entry in entries {
        if Task.isCancelled { return nil }
        guard case .entry(let sessionEntry) = entry else { continue }
        if case .sessionInfo(let info) = sessionEntry, let infoName = info.name?.trimmingCharacters(in: .whitespacesAndNewlines), !infoName.isEmpty {
            name = infoName
        }
        guard case .message(let messageEntry) = sessionEntry else { continue }
        messageCount += 1
        let message = messageEntry.message
        guard isMessageWithContent(message) else { continue }
        guard message.role == "user" || message.role == "assistant" else { continue }
        let textContent = extractTextContent(message)
        guard !textContent.isEmpty else { continue }
        allMessages.append(textContent)
        if firstMessage.isEmpty, message.role == "user" {
            firstMessage = textContent
        }
    }

    let cwd = header.cwd
    let resolvedFirstMessage = firstMessage.isEmpty ? "(no messages)" : firstMessage

    return SessionInfo(
        path: filePath,
        id: header.id,
        cwd: cwd,
        name: name,
        created: created,
        modified: modified,
        messageCount: messageCount,
        firstMessage: resolvedFirstMessage,
        allMessagesText: allMessages.joined(separator: " ")
    )
}

public typealias SessionListProgress = @Sendable (_ loaded: Int, _ total: Int) -> Void

/// Sorted snapshots are published after the first file, at periodic intervals, and at completion.
public typealias SessionListSnapshotProgress = @Sendable (_ loaded: Int, _ total: Int, _ sessions: [SessionInfo]) -> Void

private struct SessionDirectories: Sendable {
    let effective: String
    let custom: String?
    let read: [String]

    init(cwd: String, candidate: String?, persist: Bool = true, agentDir: String = getAgentDir()) {
        guard persist else {
            effective = ""
            custom = nil
            read = []
            return
        }
        let profile = profileSessionDirectories(cwd: cwd, agentDir: agentDir)
        if let candidate, !candidate.isEmpty {
            let path = normalizedSessionPath(candidate)
            if !profile.contains(where: { sessionPathsEqual($0, path) }) {
                custom = path
                effective = path
                read = [path]
                return
            }
        }
        effective = profile[0]
        custom = nil
        read = profile
    }

    static func forDiscovery(cwd: String, candidate: String?, agentDir: String = getAgentDir()) -> Self {
        let directories = Self(cwd: cwd, candidate: candidate, agentDir: agentDir)
        if candidate == nil || candidate == "" {
            try? FileManager.default.createDirectory(atPath: directories.effective, withIntermediateDirectories: true)
        }
        return directories
    }
}

public final class SessionManager: Sendable {
    private struct State: Sendable {
        var cwd: String
        var directories: SessionDirectories
        var sessionFile: String?
        var header: SessionHeader?
        var entries: [SessionEntry]
        var byId: [String: SessionEntry]
        var labelsById: [String: String]
        var leafId: String?
        var sessionGeneration: UInt64 = 0
        var sessionId: String {
            didSet { sessionGeneration &+= 1 }
        }
        var lastWriteError: String?
    }

    private let state: LockedState<State>
    private let persist: Bool

    private var cwd: String {
        get { state.withLock { $0.cwd } }
        set { state.withLock { $0.cwd = newValue } }
    }

    private var sessionDir: String { state.withLock { $0.directories.effective } }

    private var sessionFile: String? {
        get { state.withLock { $0.sessionFile } }
        set { state.withLock { $0.sessionFile = newValue } }
    }

    private var header: SessionHeader? {
        get { state.withLock { $0.header } }
        set { state.withLock { $0.header = newValue } }
    }

    private var entries: [SessionEntry] {
        get { state.withLock { $0.entries } }
        set { state.withLock { $0.entries = newValue } }
    }

    private var byId: [String: SessionEntry] {
        get { state.withLock { $0.byId } }
        set { state.withLock { $0.byId = newValue } }
    }

    private var labelsById: [String: String] {
        get { state.withLock { $0.labelsById } }
        set { state.withLock { $0.labelsById = newValue } }
    }

    private var leafId: String? {
        get { state.withLock { $0.leafId } }
        set { state.withLock { $0.leafId = newValue } }
    }

    private var sessionId: String {
        get { state.withLock { $0.sessionId } }
        set { state.withLock { $0.sessionId = newValue } }
    }

    private init(_ cwd: String, _ sessionDir: String?, _ sessionFile: String?, _ persist: Bool, _ sessionId: String? = nil,
                 entries: [FileEntry]? = nil) {
        let cwd = normalizedSessionPath(cwd)
        self.persist = persist
        self.state = LockedState(State(
            cwd: cwd,
            directories: SessionDirectories(cwd: cwd, candidate: sessionDir, persist: persist),
            sessionFile: sessionFile,
            header: nil,
            entries: [],
            byId: [:],
            labelsById: [:],
            leafId: nil,
            sessionId: sessionId ?? UUID().uuidString,
            lastWriteError: nil
        ))
        if let sessionFile {
            loadFromFile(sessionFile, entries: entries)
        }
    }

    private static let sessionIdPattern = #"^[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?\z"#

    public static func validateSessionId(_ id: String) throws {
        guard id.range(of: sessionIdPattern, options: .regularExpression) != nil else {
            throw SessionManagerError.invalidSessionId
        }
    }

    public static func create(_ cwd: String, _ sessionDir: String? = nil) -> SessionManager {
        SessionManager(cwd, sessionDir, nil, true)
    }

    public static func create(_ cwd: String, _ sessionDir: String? = nil, sessionId: String?) throws -> SessionManager {
        if let sessionId { try validateSessionId(sessionId) }
        return SessionManager(cwd, sessionDir, nil, true, sessionId)
    }

    /// Copy a complete session into a new session in `targetCwd`.
    /// The source stays unchanged. A failed write removes the provisional file.
    public static func forkFrom(
        _ sourcePath: String, _ targetCwd: String, _ sessionDir: String? = nil,
        options: NewSessionOptions? = nil
    ) throws -> SessionManager {
        if let id = options?.id { try validateSessionId(id) }
        let source = normalizedSessionPath(sourcePath)
        let target = normalizedSessionPath(targetCwd)
        let sourceEntries = loadEntriesFromFile(source)
        guard !sourceEntries.isEmpty else { throw SessionManagerError.invalidSessionFile(source) }
        guard sourceEntries.contains(where: { if case .session = $0 { return true }; return false }) else {
            throw SessionManagerError.invalidSessionFile(source)
        }
        let dir = SessionDirectories(cwd: target, candidate: sessionDir).effective
        let id = options?.id ?? UUID().uuidString
        let timestamp = isoNow()
        let path = try newSessionFilePath(in: dir, timestamp: timestamp, id: id)
        let header = SessionHeader(version: CURRENT_SESSION_VERSION, id: id, timestamp: timestamp,
                                   cwd: target, parentSession: source)
        var lines = [encodeSessionHeader(header)]
        // Preserve the source JSON text, including field order and fields not known to this
        // version of Swift. This also keeps model-visible content byte-for-byte intact.
        let knownEntries = sourceEntries.compactMap { entry -> SessionEntry? in
            if case .entry(let item) = entry { return item }
            return nil
        }
        let validIDs = Set(knownEntries.map(\.id))
        let rawLines = try String(contentsOfFile: source, encoding: .utf8).split(separator: "\n").compactMap { line -> String? in
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  object["type"] as? String != "session",
                  let id = object["id"] as? String, validIDs.contains(id) else { return nil }
            return String(line)
        }
        if rawLines.count == knownEntries.count {
            lines.append(contentsOf: rawLines)
        } else {
            lines.append(contentsOf: knownEntries.map(encodeSessionEntry))
        }
        try writeSessionLines(lines, to: path, createExclusive: true)
        return SessionManager(target, sessionDir, path, true)
    }

    /// Open a specific session file.
    /// - Parameters:
    ///   - path: Path to session file.
    ///   - sessionDir: Directory for new sessions and branches. The default belongs to the effective cwd.
    ///   - cwdOverride: Optional cwd override instead of the session header cwd.
    public static func open(_ path: String, _ sessionDir: String? = nil, _ cwdOverride: String? = nil) throws -> SessionManager {
        try openFile(path, sessionDir, cwdOverride)
    }

    private static func openFile(_ path: String, _ sessionDir: String?, _ cwdOverride: String?,
                                 persist: Bool = true) throws -> SessionManager {
        let path = normalizedSessionPath(path)
        let entries = loadEntriesFromFile(path)
        let cwd: String
        if let cwdOverride {
            cwd = cwdOverride
        } else if case .session(let header)? = entries.first {
            cwd = header.cwd
        } else {
            cwd = FileManager.default.currentDirectoryPath
        }

        var isDirectory: ObjCBool = false
        if entries.isEmpty, FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) {
            guard !isDirectory.boolValue else { throw SessionManagerError.invalidSessionFile(path) }
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            guard (attributes[.size] as? NSNumber)?.uint64Value == 0 else {
                throw SessionManagerError.invalidSessionFile(path)
            }
            let sm = SessionManager(cwd, sessionDir, path, persist, entries: entries)
            try sm.rewriteFile()
            return sm
        }

        return SessionManager(cwd, sessionDir, path, persist, entries: entries)
    }

    /// Open a session without changing a nonempty file that is not a session.
    public static func openValidated(
        _ path: String, _ sessionDir: String? = nil, _ cwdOverride: String? = nil
    ) throws -> SessionManager {
        try open(path, sessionDir, cwdOverride)
    }

    public static func continueRecent(_ cwd: String, _ sessionDir: String? = nil) -> SessionManager {
        (try? continueRecentChecked(cwd, sessionDir, onInvalidSession: { _ in })) ?? create(cwd, sessionDir)
    }

    /// Report damaged files skipped during discovery, then validate the file selected for use.
    public static func continueRecentChecked(
        _ cwd: String, _ sessionDir: String? = nil, onInvalidSession: (SessionManagerError) -> Void
    ) throws -> SessionManager {
        let directories = SessionDirectories.forDiscovery(cwd: cwd, candidate: sessionDir)
        guard let path = findSession(
            in: directories.read, cwd: directories.custom == nil ? nil : cwd, onInvalidSession: onInvalidSession
        ) else { return create(cwd, sessionDir) }
        return try open(path, sessionDir, cwd)
    }

    public static func findById(_ cwd: String, _ id: String, _ sessionDir: String? = nil) -> String? {
        findById(cwd, id, sessionDir, agentDir: getAgentDir())
    }

    public static func findById(
        _ cwd: String, _ id: String, _ sessionDir: String? = nil, agentDir: String
    ) -> String? {
        let directories = SessionDirectories.forDiscovery(cwd: cwd, candidate: sessionDir, agentDir: agentDir)
        return findSession(in: directories.read, cwd: directories.custom == nil ? nil : cwd, id: id)
    }

    public static func inMemory(
        _ cwd: String = FileManager.default.currentDirectoryPath,
        options: NewSessionOptions? = nil,
        entries: [FileEntry]? = nil
    ) -> SessionManager {
        let session = SessionManager(cwd, nil, nil, false, options?.id)
        session.loadEntries(entries ?? [], options: options)
        return session
    }

    private func loadEntries(_ entries: [FileEntry], options: NewSessionOptions? = nil) {
        var loaded = entries
        let hasHeader = loaded.contains { if case .session = $0 { return true }; return false }
        if hasHeader {
            _ = migrateSessionEntries(&loaded)
        } else {
            let header = SessionHeader(version: CURRENT_SESSION_VERSION, id: sessionId, timestamp: isoNow(),
                                       cwd: cwd, parentSession: options?.parentSession, metadata: options?.metadata)
            loaded.insert(.session(header), at: 0)
        }
        state.withLock { st in
            if let loadedHeader = loaded.compactMap({ entry -> SessionHeader? in
                if case .session(let header) = entry { return header }
                return nil
            }).first {
                st.header = loadedHeader
                st.sessionId = loadedHeader.id
            }
            st.entries = loaded.compactMap { if case .entry(let entry) = $0 { return entry }; return nil }
            rebuildIndexLocked(&st)
        }
    }

    private enum SessionListKey: Hashable {
        case session(cwd: String, id: String)
        case file(String)
    }

    private static func isNewer(_ lhs: SessionInfo, _ rhs: SessionInfo) -> Bool {
        (lhs.modified, lhs.path) > (rhs.modified, rhs.path)
    }

    private static func loadSessionCandidates(
        _ files: [String], interval: Int, prioritizeFirst: Bool, mergeProfileSessions: Bool,
        onProgress: SessionListProgress?, onPartial: SessionListSnapshotProgress?
    ) async throws -> [SessionInfo] {
        try Task.checkCancellation()
        let total = files.count
        if total == 0 { return [] }
        var loaded = 0
        var firstLoaded = !prioritizeFirst
        var partial: [SessionListKey: SessionInfo] = [:]
        let results = try await withThrowingTaskGroup(of: (Int, SessionInfo?).self, returning: [SessionInfo].self) { group in
            var next = 0
            let count = min(10, total)
            for _ in 0..<count {
                let index = next
                next += 1
                group.addTask {
                    try Task.checkCancellation()
                    let info = buildSessionInfo(files[index])
                    try Task.checkCancellation()
                    return (index, info)
                }
            }
            while let (index, info) = try await group.next() {
                try Task.checkCancellation()
                loaded += 1
                if index == 0 { firstLoaded = true }
                if let info {
                    let key = mergeProfileSessions ? SessionListKey.session(cwd: info.cwd, id: info.id) : .file(info.path)
                    if partial[key].map({ isNewer(info, $0) }) ?? true { partial[key] = info }
                }
                if next < total {
                    let pending = next
                    next += 1
                    group.addTask {
                        try Task.checkCancellation()
                        let info = buildSessionInfo(files[pending])
                        try Task.checkCancellation()
                        return (pending, info)
                    }
                }
                try Task.checkCancellation()
                onProgress?(loaded, total)
                let publish = firstLoaded && (index == 0 || loaded == 1 || loaded % interval == 0 || loaded == total)
                if publish {
                    try Task.checkCancellation()
                    onPartial?(loaded, total, partial.values.sorted(by: isNewer))
                }
                try Task.checkCancellation()
            }
            return partial.values.sorted(by: isNewer)
        }
        try Task.checkCancellation()
        return results
    }

    private static func listSessionFiles(
        in directories: [String], mergeProfileSessions: Bool, onProgress: SessionListProgress?,
        onPartial: @escaping SessionListSnapshotProgress
    ) async throws -> [SessionInfo] {
        try Task.checkCancellation()
        let files = directories.flatMap(sessionFiles(in:)).sorted(by: >)
        return try await loadSessionCandidates(files, interval: 10, prioritizeFirst: false,
                                               mergeProfileSessions: mergeProfileSessions,
                                               onProgress: onProgress, onPartial: onPartial)
    }

    /// List current-project sessions and publish partial sorted snapshots.
    /// Cancel the calling task to stop scheduling transcript reads. Cancellation throws.
    public static func list(
        _ cwd: String, _ sessionDir: String? = nil, _ onProgress: SessionListProgress? = nil,
        onPartial: @escaping SessionListSnapshotProgress
    ) async throws -> [SessionInfo] {
        try await list(cwd, sessionDir, onProgress, agentDir: getAgentDir(), onPartial: onPartial)
    }

    private static func list(
        _ cwd: String, _ sessionDir: String?, _ onProgress: SessionListProgress?, agentDir: String,
        onPartial: @escaping SessionListSnapshotProgress
    ) async throws -> [SessionInfo] {
        try Task.checkCancellation()
        let directories = SessionDirectories.forDiscovery(cwd: cwd, candidate: sessionDir, agentDir: agentDir)
        let filterCwd = directories.custom != nil
        let resolvedCwd = URL(fileURLWithPath: cwd).standardizedFileURL.path
        let include: @Sendable (SessionInfo) -> Bool = { info in
            !filterCwd || URL(fileURLWithPath: info.cwd).standardizedFileURL.path == resolvedCwd
        }
        return try await listSessionFiles(in: directories.read, mergeProfileSessions: !filterCwd, onProgress: onProgress) { loaded, total, partial in
            onPartial(loaded, total, partial.filter(include))
        }.filter(include)
    }

    public static func list(
        _ cwd: String, _ sessionDir: String? = nil, _ onProgress: SessionListProgress? = nil
    ) async -> [SessionInfo] {
        await list(cwd, sessionDir, onProgress, agentDir: getAgentDir())
    }

    public static func list(
        _ cwd: String, _ sessionDir: String? = nil, _ onProgress: SessionListProgress? = nil, agentDir: String
    ) async -> [SessionInfo] {
        (try? await list(cwd, sessionDir, onProgress, agentDir: agentDir, onPartial: { _, _, _ in })) ?? []
    }

    public static func listAll(
        _ onProgress: SessionListProgress? = nil,
        onPartial: @escaping SessionListSnapshotProgress
    ) async throws -> [SessionInfo] {
        try await listAll(customSessionDir: getSessionDirEnvironmentOverride(), onProgress, onPartial: onPartial)
    }

    /// List every cwd in a flat custom directory, or every cwd folder in the active profile.
    /// Cancel the calling task to stop the scan.
    public static func listAll(
        customSessionDir: String?, _ onProgress: SessionListProgress? = nil,
        onPartial: @escaping SessionListSnapshotProgress
    ) async throws -> [SessionInfo] {
        if let customSessionDir, !customSessionDir.isEmpty {
            return try await listSessionFiles(in: [normalizedSessionPath(customSessionDir)], mergeProfileSessions: false,
                                              onProgress: onProgress, onPartial: onPartial)
        }
        return try await listAll(inAgentDir: getAgentDir(), onProgress, onPartial: onPartial)
    }

    public static func listAll(_ onProgress: SessionListProgress? = nil) async -> [SessionInfo] {
        (try? await listAll(onProgress, onPartial: { _, _, _ in })) ?? []
    }

    public static func listAll(
        customSessionDir: String?, _ onProgress: SessionListProgress? = nil
    ) async -> [SessionInfo] {
        (try? await listAll(customSessionDir: customSessionDir, onProgress, onPartial: { _, _, _ in })) ?? []
    }

    /// List all project folders. Files are scheduled by modification time, newest first.
    public static func listAll(
        inAgentDir agentDir: String, _ onProgress: SessionListProgress? = nil,
        onPartial: @escaping SessionListSnapshotProgress
    ) async throws -> [SessionInfo] {
        try Task.checkCancellation()
        let sessionsDir = URL(fileURLWithPath: agentDir).appendingPathComponent("sessions")
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: sessionsDir, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []
        ) else { return [] }
        var files: [String] = []
        for entry in entries {
            try Task.checkCancellation()
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true || values?.isSymbolicLink == true else { continue }
            files += sessionFiles(in: entry.path)
        }
        return try await loadSessionCandidates(newestSessionFiles(files), interval: 100, prioritizeFirst: true,
                                               mergeProfileSessions: true, onProgress: onProgress, onPartial: onPartial)
    }

    public static func listAll(
        inAgentDir agentDir: String, _ onProgress: SessionListProgress? = nil
    ) async -> [SessionInfo] {
        (try? await listAll(inAgentDir: agentDir, onProgress, onPartial: { _, _, _ in })) ?? []
    }

    public func getCwd() -> String { cwd }
    public func isPersisted() -> Bool { persist }
    public func getSessionDir() -> String { sessionDir }
    /// The supplied directory when it differs from the default for the effective cwd.
    public func getCustomSessionDir() -> String? { state.withLock { $0.directories.custom } }
    /// True when this session uses the profile's normal directory for its working directory.
    public func usesDefaultSessionDir() -> Bool { getCustomSessionDir() == nil }
    public func getSessionId() -> String { sessionId }
    var sessionGeneration: UInt64 { state.withLock { $0.sessionGeneration } }
    public func getSessionFile() -> String? { sessionFile }
    /// Return the ID for a file in the effective directory, or the full path for an external file.
    /// A session without a file on disk has no resume target.
    public func getResumeTarget() -> String? {
        state.withLock { st in
            guard persist, let file = st.sessionFile, FileManager.default.fileExists(atPath: file) else { return nil }
            let parent = URL(fileURLWithPath: file).deletingLastPathComponent().path
            return st.directories.read.contains(where: { sessionPathsEqual(parent, $0) }) ? st.sessionId : file
        }
    }

    /// The latest disk write error from a source-compatible append method. Cleared by a successful append.
    public func getLastWriteError() -> String? { state.withLock { $0.lastWriteError } }
    public func getEntryCount() -> Int { state.withLock { $0.byId.count } }
    public func getLeafId() -> String? { leafId }

    public func getLeafEntry() -> SessionEntry? {
        guard let leafId else { return nil }
        return byId[leafId]
    }

    public func getEntry(_ id: String) -> SessionEntry? {
        byId[id]
    }

    public func getLabel(_ targetId: String) -> String? {
        labelsById[targetId]
    }

    public func getHeader() -> SessionHeader? {
        header
    }

    public func getEntries() -> [SessionEntry] {
        entries
    }

    public func setSessionFile(_ path: String, cwdOverride: String? = nil) {
        do {
            let opened = try Self.openFile(path, getCustomSessionDir(), cwdOverride, persist: persist)
            var replacement = opened.state.withLock { $0 }
            state.withLock { st in
                // Whole-struct assignment does not run sessionId's didSet; keep the generation increasing.
                replacement.sessionGeneration = st.sessionGeneration &+ 1
                st = replacement
            }
        } catch {
            state.withLock { $0.lastWriteError = String(describing: error) }
        }
    }

    public func getBranch(_ leafId: String? = nil) -> [SessionEntry] {
        guard let targetId = leafId ?? self.leafId else { return [] }
        guard let leaf = byId[targetId] else { return [] }
        // Collected leaf-first and reversed once: inserting at the front made this
        // quadratic, and hosts call it on every turn boundary.
        var path: [SessionEntry] = []
        var current: SessionEntry? = leaf
        while let entry = current {
            path.append(entry)
            if let parentId = entry.parentId {
                current = byId[parentId]
            } else {
                current = nil
            }
        }
        return Array(path.reversed())
    }

    public func getTree() -> [SessionTreeNode] {
        let entries = getEntries()
        let entryMap = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        var childrenByParent: [String: [SessionEntry]] = [:]
        var roots: [SessionEntry] = []

        for entry in entries {
            if let parentId = entry.parentId, parentId != entry.id, entryMap[parentId] != nil {
                childrenByParent[parentId, default: []].append(entry)
            } else {
                roots.append(entry)
            }
        }

        func buildNode(_ entry: SessionEntry) -> SessionTreeNode {
            let children = childrenByParent[entry.id] ?? []
            let sortedChildren = children.sorted {
                parseTimestamp($0.timestamp) < parseTimestamp($1.timestamp)
            }
            let childNodes = sortedChildren.map { buildNode($0) }
            return SessionTreeNode(entry: entry, children: childNodes, label: labelsById[entry.id])
        }

        return roots.map { buildNode($0) }
    }

    public func getChildren(_ parentId: String) -> [SessionEntry] {
        entries.filter { $0.parentId == parentId }
    }

    public func buildSessionContext() -> SessionContext {
        let projection = buildSessionProjection()
        return SessionContext(messages: projection.messages, thinkingLevel: projection.thinkingLevel, model: projection.model)
    }

    public func buildContextEntries() -> [SessionEntry] {
        state.withLock { st in
            PiSwiftCodingAgent.buildContextEntries(st.entries, st.leafId ?? "null", st.byId)
        }
    }

    public func buildSessionProjection() -> SessionProjection {
        state.withLock { st in
            PiSwiftCodingAgent.buildSessionProjection(st.entries, st.leafId ?? "null", st.byId)
        }
    }

    /// If the ID is invalid, keep the current session, set the last write error, and return nil.
    @discardableResult
    public func newSession(_ options: NewSessionOptions? = nil) -> String? {
        try? newSessionChecked(options)
    }

    /// Start a session, or throw if the ID is invalid or the header cannot be written.
    @discardableResult
    public func newSessionChecked(_ options: NewSessionOptions? = nil) throws -> String? {
        try state.withLock { st in
            do {
                if let id = options?.id { try Self.validateSessionId(id) }
                let id = options?.id ?? UUID().uuidString
                let timestamp = isoNow()
                let header = SessionHeader(version: CURRENT_SESSION_VERSION, id: id, timestamp: timestamp,
                                           cwd: st.cwd, parentSession: options?.parentSession, metadata: options?.metadata)
                var file: String?
                if persist {
                    let path = try newSessionFilePath(in: st.directories.effective, timestamp: timestamp, id: id)
                    try writeSessionLines([encodeSessionHeader(header)], to: path, createExclusive: true)
                    file = path
                }
                st.sessionId = id
                st.sessionFile = file
                st.header = header
                st.entries = []
                st.byId = [:]
                st.labelsById = [:]
                st.leafId = nil
                st.lastWriteError = nil
                return file
            } catch {
                st.lastWriteError = String(describing: error)
                throw error
            }
        }
    }

    public func startSession(_ initialState: AgentState) {
        state.withLock { st in
            if st.header != nil { return }
            let previous = st
            let timestamp = isoNow()
            let header = SessionHeader(type: "session", version: CURRENT_SESSION_VERSION, id: st.sessionId, timestamp: timestamp, cwd: st.cwd, parentSession: nil)
            st.header = header
            if persist {
                do {
                    try ensureSessionFileLocked(&st)
                    if let file = st.sessionFile {
                        try writeSessionLines([encodeSessionHeader(header)], to: file,
                                              createExclusive: !FileManager.default.fileExists(atPath: file))
                        st.lastWriteError = nil
                    }
                } catch {
                    st = previous
                    st.lastWriteError = String(describing: error)
                }
            }
        }
    }

    public func shouldInitializeSession(_ messages: [AgentMessage]) -> Bool {
        header == nil && !messages.isEmpty
    }

    @discardableResult
    public func appendMessage(_ message: AgentMessage) -> String {
        commitEntry(.message(SessionMessageEntry(id: "", timestamp: isoNow(), message: message)))
    }

    /// Throw on a failed write while leaving the current branch unchanged.
    @discardableResult
    public func appendMessageChecked(_ message: AgentMessage) throws -> String {
        try commitEntryChecked(.message(SessionMessageEntry(id: "", timestamp: isoNow(), message: message)))
    }

    @discardableResult
    public func appendThinkingLevelChange(_ level: String) -> String {
        commitEntry(.thinkingLevel(ThinkingLevelChangeEntry(id: "", timestamp: isoNow(), thinkingLevel: level)))
    }

    @discardableResult
    public func appendModelChange(_ provider: String, _ modelId: String) -> String {
        commitEntry(.modelChange(ModelChangeEntry(id: "", timestamp: isoNow(), provider: provider, modelId: modelId)))
    }

    @discardableResult
    public func appendCompaction(_ summary: String, _ firstKeptEntryId: String?, _ tokensBefore: Int, details: AnyCodable? = nil, fromHook: Bool? = nil, usage: Usage? = nil) -> String {
        state.withLock { st in
            let timestamp = isoNow()
            let projected = PiSwiftCodingAgent.buildSessionProjection(st.entries, st.leafId ?? "null", st.byId)
            var systemMessage = getCurrentSystemMessage(projected.messages)
            systemMessage?.timestamp = sessionTimestampMilliseconds(timestamp) ?? 0
            return (try? commitEntryLocked(&st, .compaction(CompactionEntry(
                id: "", timestamp: timestamp, summary: summary, firstKeptEntryId: firstKeptEntryId ?? "",
                tokensBefore: tokensBefore, details: details, fromHook: fromHook, usage: usage,
                systemMessage: systemMessage
            )), parent: .leaf).id) ?? ""
        }
    }

    @discardableResult
    public func appendUsage(_ kind: String, _ provider: String, _ model: String, _ usage: Usage, note: String? = nil) -> String {
        commitEntry(.usage(UsageEntry(id: "", timestamp: isoNow(), kind: kind, provider: provider, model: model, usage: usage, note: note)))
    }

    /// A cache replay can finish after the manager starts another session with the same ID.
    func appendUsage(_ record: UsageRecord, forSessionGeneration generation: UInt64) throws -> UsageEntry? {
        try state.withLock { st in
            guard st.sessionGeneration == generation else { return nil }
            let committed = try commitUsageLocked(&st, record)
            guard case .usage(let usage) = committed else { return nil }
            return usage
        }
    }

    @discardableResult
    public func appendUsage(_ record: UsageRecord) throws -> SessionEntry {
        try state.withLock { try commitUsageLocked(&$0, record) }
    }

    private func commitUsageLocked(_ st: inout State, _ record: UsageRecord) throws -> SessionEntry {
        guard JSONSerialization.isValidJSONObject(usageToJSONObject(record.usage)) else {
            throw EncodingError.invalidValue(record.usage, .init(codingPath: [],
                debugDescription: "Session usage must contain finite costs."))
        }
        let entry = UsageEntry(id: "", timestamp: isoNow(), kind: record.kind, provider: record.provider,
                               model: record.model, usage: record.usage, note: record.note == "" ? nil : record.note)
        return try commitEntryLocked(&st, .usage(entry), parent: .leaf)
    }

    @discardableResult
    public func appendContextEdit(_ targetId: String, _ replacement: HookMessageContent?) throws -> String {
        try state.withLock { st in
            guard let target = st.byId[targetId] else { throw SessionManagerError.entryNotFound(targetId) }
            let branch = sessionPath(st.entries, st.leafId ?? "null", st.byId)
            guard branch.contains(where: { $0.id == targetId }) else {
                throw SessionManagerError.invalidContextEdit("Entry \(targetId) is not on the active branch")
            }
            let editable: Bool
            switch target {
            case .customMessage: editable = true
            case .message(let message):
                switch message.message {
                case .user, .assistant, .toolResult: editable = true
                default: editable = false
                }
            default: editable = false
            }
            guard editable else {
                throw SessionManagerError.invalidContextEdit("Entry \(targetId) does not contribute editable model content")
            }
            let normalized: HookMessageContent?
            if case .message(let message) = target, case .text(let text) = replacement {
                switch message.message {
                case .assistant, .toolResult: normalized = .blocks([.text(TextContent(text: text))])
                default: normalized = replacement
                }
            } else { normalized = replacement }
            return try commitEntryLocked(&st, .contextEdit(ContextEditEntry(id: "", timestamp: isoNow(),
                                                                         targetId: targetId, replacement: normalized)), parent: .leaf).id
        }
    }

    @discardableResult
    public func appendBranchSummary(_ fromId: String, _ summary: String, details: AnyCodable? = nil, fromHook: Bool? = nil, usage: Usage? = nil) -> String {
        commitEntry(.branchSummary(BranchSummaryEntry(id: "", timestamp: isoNow(), fromId: fromId, summary: summary, details: details, fromHook: fromHook, usage: usage)))
    }

    @discardableResult
    public func appendCustomEntry(_ customType: String, _ data: [String: Any]) -> String {
        commitEntry(.custom(CustomEntry(id: "", timestamp: isoNow(), customType: customType, data: AnyCodable(data))))
    }

    @discardableResult
    public func appendCustomMessage(_ customType: String, _ content: HookMessageContent, _ display: Bool, details: AnyCodable? = nil) -> String {
        commitEntry(.customMessage(CustomMessageEntry(id: "", timestamp: isoNow(), customType: customType, content: content, details: details, display: display)))
    }

    @discardableResult
    public func appendSessionInfo(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return commitEntry(.sessionInfo(SessionInfoEntry(id: "", timestamp: isoNow(), name: trimmed.isEmpty ? nil : trimmed)))
    }

    public func getSessionName() -> String? {
        let entries = getEntries()
        for entry in entries.reversed() {
            if case .sessionInfo(let info) = entry, let name = info.name, !name.isEmpty {
                return name
            }
        }
        return nil
    }

    @discardableResult
    public func appendLabelChange(_ targetId: String, _ label: String?) throws -> String {
        try state.withLock { st in
            guard st.byId[targetId] != nil else {
                throw SessionManagerError.entryNotFound(targetId)
            }
            return try commitEntryLocked(
                &st,
                .label(LabelEntry(id: "", timestamp: isoNow(), targetId: targetId, label: label)),
                parent: .leaf
            ).id
        }
    }

    public func branch(_ branchFromId: String) throws {
        try state.withLock { st in
            guard st.byId[branchFromId] != nil else {
                throw SessionManagerError.entryNotFound(branchFromId)
            }
            st.leafId = branchFromId
        }
    }

    public func resetLeaf() {
        leafId = nil
    }

    public func branchWithSummary(_ branchFromId: String?, _ summary: String, details: AnyCodable? = nil, fromHook: Bool? = nil, usage: Usage? = nil) throws -> String {
        try state.withLock { st in
            if let branchFromId, st.byId[branchFromId] == nil {
                throw SessionManagerError.entryNotFound(branchFromId)
            }
            let fromId = st.leafId ?? "root"
            let previousLeafId = st.leafId
            st.leafId = branchFromId
            do {
                return try commitEntryLocked(
                    &st,
                    .branchSummary(BranchSummaryEntry(id: "", timestamp: isoNow(), fromId: fromId, summary: summary, details: details, fromHook: fromHook, usage: usage)),
                    parent: .explicit(branchFromId)
                ).id
            } catch {
                st.leafId = previousLeafId
                throw error
            }
        }
    }

    public func createBranchedSession(_ leafId: String) -> String? {
        let path = getBranch(leafId)
        if path.isEmpty {
            return nil
        }

        var pathWithoutLabels: [SessionEntry] = []
        var replacementByLabelId: [String: String] = [:]
        var pendingLabelIds: [String] = []
        var pathParentId: String?
        for var entry in path {
            if entry.type == "label" {
                pendingLabelIds.append(entry.id)
                continue
            }
            for id in pendingLabelIds { replacementByLabelId[id] = entry.id }
            pendingLabelIds.removeAll()
            entry.parentId = pathParentId
            if case .compaction(var compaction) = entry {
                if compaction.firstKeptEntryId != compaction.id {
                    compaction.firstKeptEntryId = replacementByLabelId[compaction.firstKeptEntryId] ?? compaction.firstKeptEntryId
                }
                entry = .compaction(compaction)
            }
            pathWithoutLabels.append(entry)
            pathParentId = entry.id
        }
        let labelsToWrite = labelsById.filter { id, _ in pathWithoutLabels.contains(where: { $0.id == id }) }

        if persist {
            let newSessionId = UUID().uuidString
            let timestamp = isoNow()
            let fileTimestamp = timestamp.replacingOccurrences(of: ":", with: "-").replacingOccurrences(of: ".", with: "-")
            let newSessionFile = URL(fileURLWithPath: sessionDir).appendingPathComponent("\(fileTimestamp)_\(newSessionId).jsonl").path

            let header = SessionHeader(
                type: "session",
                version: CURRENT_SESSION_VERSION,
                id: newSessionId,
                timestamp: timestamp,
                cwd: cwd,
                parentSession: sessionFile,
                metadata: self.header?.metadata
            )
            var lines = [encodeSessionHeader(header)]
            for entry in pathWithoutLabels {
                lines.append(encodeSessionEntry(entry))
            }

            var parentId = pathWithoutLabels.last?.id
            for (targetId, label) in labelsToWrite {
                let labelEntry = LabelEntry(id: generateId(existing: Set(byId.keys)), parentId: parentId, timestamp: isoNow(), targetId: targetId, label: label)
                lines.append(encodeSessionEntry(.label(labelEntry)))
                parentId = labelEntry.id
            }

            do {
                try writeSessionLines(lines, to: newSessionFile, createExclusive: true)
            } catch {
                state.withLock { $0.lastWriteError = String(describing: error) }
                return nil
            }

            loadFromFile(newSessionFile)
            return newSessionFile
        }

        var newEntries: [SessionEntry] = pathWithoutLabels
        var parentId = pathWithoutLabels.last?.id
        for (targetId, label) in labelsToWrite {
            let labelEntry = LabelEntry(id: generateId(existing: Set(byId.keys)), parentId: parentId, timestamp: isoNow(), targetId: targetId, label: label)
            newEntries.append(.label(labelEntry))
            parentId = labelEntry.id
        }
        state.withLock { st in
            st.entries = newEntries
            rebuildIndexLocked(&st)
            // v1.5.2 A-THRh: a fork is a new session even without a file.
            // Keep its branch, but give provider session resources a fresh key.
            let newId = UUID().uuidString
            st.sessionId = newId
            st.header = SessionHeader(type: "session", version: CURRENT_SESSION_VERSION,
                id: newId, timestamp: isoNow(), cwd: st.cwd,
                parentSession: nil, metadata: st.header?.metadata)
        }
        // An in-memory branch has no file path. Return a success marker so callers
        // can distinguish it from an unknown leaf ID.
        return ""
    }

    /// How a committed entry's `parentId` is resolved inside the lock.
    private enum ParentResolution: Sendable {
        /// Chain onto the current leaf (the common case).
        case leaf
        /// Use an explicit parent id (branch operations).
        case explicit(String?)
    }

    /// Commit an entry as a single atomic transaction.
    ///
    /// Id generation, parent linking, in-memory index updates, and the disk append all happen
    /// under one lock. Doing this piecewise (the previous per-property-accessor approach) let
    /// two concurrent callers — e.g. the agent-event callback persisting a message while the
    /// user changes model/thinking level or a hook posts a message — read the same `leafId` and
    /// commit siblings instead of a chain, silently dropping a branch from the resumed context.
    @discardableResult
    private func commitEntry(_ entry: SessionEntry, parent: ParentResolution = .leaf) -> String {
        (try? commitEntryChecked(entry, parent: parent)) ?? ""
    }

    @discardableResult
    private func commitEntryChecked(_ entry: SessionEntry, parent: ParentResolution = .leaf) throws -> String {
        try state.withLock { try commitEntryLocked(&$0, entry, parent: parent).id }
    }

    /// Locked core of `commitEntry`. Caller must already hold the state lock.
    @discardableResult
    private func commitEntryLocked(_ st: inout State, _ entry: SessionEntry, parent: ParentResolution) throws -> SessionEntry {
        let previous = st

        var committed = entry
        committed.id = generateId(existing: Set(st.byId.keys))
        if case .compaction(var compaction) = committed, compaction.firstKeptEntryId.isEmpty {
            compaction.firstKeptEntryId = committed.id
            committed = .compaction(compaction)
        }
        switch parent {
        case .leaf:
            committed.parentId = st.leafId
        case .explicit(let parentId):
            committed.parentId = parentId
        }

        st.entries.append(committed)
        st.byId[committed.id] = committed
        st.leafId = committed.id
        if case .label(let labelEntry) = committed {
            st.labelsById[labelEntry.targetId] = labelEntry.label
        }

        do {
            try ensureSessionFileLocked(&st)
            if persist, let sessionFile = st.sessionFile {
                try writeEntryLocked(&st, committed, sessionFile)
            }
            st.lastWriteError = nil
        } catch {
            st = previous
            st.lastWriteError = String(describing: error)
            throw error
        }
        return committed
    }

    /// Persist a freshly-committed entry. Caller must already hold the state lock.
    private func writeEntryLocked(_ st: inout State, _ entry: SessionEntry, _ sessionFile: String) throws {
        // C46: the first user or assistant message starts the file. Setup entries, and usage records
        // (v1.8.0 session-manager.ts:1204), stay buffered until then.
        let hasConversation: Bool
        if case .message(let msg) = entry {
            switch msg.message {
            case .user, .assistant: hasConversation = true
            default: hasConversation = false
            }
        } else {
            hasConversation = false
        }
        if hasConversation && !FileManager.default.fileExists(atPath: sessionFile) {
            // First conversation message: flush the header and all buffered entries.
            var lines: [String] = []
            if let header = st.header { lines.append(encodeSessionHeader(header)) }
            for buffered in st.entries {
                lines.append(encodeSessionEntry(buffered))
            }
            try writeSessionLines(lines, to: sessionFile, createExclusive: true)
        } else if FileManager.default.fileExists(atPath: sessionFile) {
            try writeSessionLines([encodeSessionEntry(entry)], to: sessionFile, createExclusive: false)
        }
    }

    /// Assign a deferred session file (not yet written to disk). Caller holds the state lock.
    private func ensureSessionFileLocked(_ st: inout State) throws {
        guard persist else { return }
        if st.sessionFile == nil {
            let timestamp = isoNow()
            st.sessionFile = try newSessionFilePath(in: st.directories.effective, timestamp: timestamp, id: st.sessionId)
            st.header = SessionHeader(type: "session", version: CURRENT_SESSION_VERSION, id: st.sessionId, timestamp: timestamp, cwd: st.cwd, parentSession: nil)
            // The first user or assistant message flushes the buffered entries.
        }
    }

    private func rewriteFile() throws {
        guard persist else { return }
        // Snapshot header + entries atomically, then write outside the lock (atomic replace).
        let snapshot: (file: String, header: SessionHeader?, entries: [SessionEntry])? = state.withLock { st in
            guard let file = st.sessionFile else { return nil }
            return (file, st.header, st.entries)
        }
        guard let snapshot else { return }
        var lines: [String] = []
        if let header = snapshot.header {
            lines.append(encodeSessionHeader(header))
        }
        for entry in snapshot.entries {
            lines.append(encodeSessionEntry(entry))
        }
        let content = lines.joined(separator: "\n") + "\n"
        try createSessionFileParent(snapshot.file)
        try content.write(toFile: snapshot.file, atomically: true, encoding: .utf8)
    }

    private func loadFromFile(_ path: String, entries: [FileEntry]? = nil) {
        var fileEntries = entries ?? loadEntriesFromFile(path)
        let migrated = migrateSessionEntries(&fileEntries)
        state.withLock { st in
            let header: SessionHeader?
            if case .session(let stored)? = fileEntries.first {
                header = stored
            } else {
                header = nil
            }
            st.entries = fileEntries.compactMap { entry -> SessionEntry? in
                if case .entry(let entry) = entry { return entry }
                return nil
            }
            let loadedHeader = header ?? SessionHeader(version: CURRENT_SESSION_VERSION, id: UUID().uuidString,
                                                       timestamp: isoNow(), cwd: st.cwd)
            st.header = loadedHeader
            st.sessionId = loadedHeader.id
            st.sessionFile = path
            rebuildIndexLocked(&st)
        }
        if migrated {
            do {
                try rewriteFile()
            } catch {
                state.withLock { $0.lastWriteError = String(describing: error) }
            }
        }
    }

    private func rebuildIndex() {
        state.withLock { rebuildIndexLocked(&$0) }
    }

    /// Rebuild `byId` / `labelsById` / `leafId` from `entries`. Caller holds the state lock.
    private func rebuildIndexLocked(_ st: inout State) {
        st.byId = Dictionary(uniqueKeysWithValues: st.entries.map { ($0.id, $0) })
        st.labelsById = [:]
        for entry in st.entries {
            if case .label(let label) = entry {
                st.labelsById[label.targetId] = label.label
            }
        }
        st.leafId = st.entries.last?.id
    }
}

private func isoNow() -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: Date())
}

/// Read both upstream millisecond timestamps and older Swift second timestamps.
func sessionTimestampMilliseconds(_ value: String) -> Int64? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let date = formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    return date.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
}

private func parseTimestamp(_ value: String) -> Int64 {
    sessionTimestampMilliseconds(value) ?? Int64(Date().timeIntervalSince1970 * 1000)
}

private func generateId(existing: Set<String>) -> String {
    for _ in 0..<100 {
        // UUIDv7 starts with a timestamp, so a short ID must use its random tail.
        let id = String(uuidV7().uuidString.replacingOccurrences(of: "-", with: "").suffix(8))
        if !existing.contains(id) {
            return id
        }
    }
    return uuidV7().uuidString
}

private func uuidV7() -> UUID {
    // These existing nonthrowing storage APIs must still allocate IDs if the
    // ordered generator rejects the clock or exhausts its sequence. UUIDv4
    // preserves identity uniqueness in that exceptional case, without claiming order.
    if let value = try? PiSwiftAI.uuidv7(), let uuid = UUID(uuidString: value) {
        return uuid
    }
    return UUID()
}

public func getSessionDirEnvironmentOverride(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
    guard let value = environment[ENV_CODING_AGENT_SESSION_DIR], !value.isEmpty else { return nil }
    return (value as NSString).expandingTildeInPath
}

private func normalizedSessionPath(_ path: String) -> String {
    if path.isEmpty { return FileManager.default.currentDirectoryPath }
    if path.hasPrefix("file://"), let url = URL(string: path), url.isFileURL {
        return url.standardized.path
    }
    let expanded = (path as NSString).expandingTildeInPath
    return URL(fileURLWithPath: expanded).standardized.path
}

private func sessionPathsEqual(_ lhs: String, _ rhs: String) -> Bool {
    if lhs == rhs { return true }
    // The cwd directory can still be absent under a symlink to the profile.
    func resolvedPath(_ path: String) -> String {
        var url = URL(fileURLWithPath: path).standardized
        var suffix: [String] = []
        while url.path != "/", !FileManager.default.fileExists(atPath: url.path) {
            suffix.append(url.lastPathComponent)
            url.deleteLastPathComponent()
        }
        url = url.resolvingSymlinksInPath()
        for component in suffix.reversed() { url.appendPathComponent(component) }
        return url.path
    }
    return resolvedPath(lhs) == resolvedPath(rhs)
}

public func getDefaultSessionDir(cwd: String, sessionDir: String? = nil, agentDir: String? = nil) -> String {
    let agentDir = agentDir ?? getAgentDir()
    let explicit = sessionDir.flatMap { $0.isEmpty ? nil : $0 } ?? getSessionDirEnvironmentOverride()
    if let explicit, !isProfileSessionDir(explicit, cwd: cwd, agentDir: agentDir) {
        let expanded = (explicit as NSString).expandingTildeInPath
        try? FileManager.default.createDirectory(atPath: expanded, withIntermediateDirectories: true)
        return expanded
    }
    return getProfileSessionDir(cwd: cwd, agentDir: agentDir)
}

func sessionFolderName(forCwd cwd: String) -> String {
    let scalars = cwd.unicodeScalars
    if scalars.first == "/" || scalars.first == "\\" {
        return legacySessionFolderName(forCwd: String(scalars.dropFirst()))
    }
    return legacySessionFolderName(forCwd: cwd)
}

func legacySessionFolderName(forCwd cwd: String) -> String {
    var name = "--"
    for scalar in cwd.unicodeScalars {
        switch scalar {
        case "/", "\\", ":": name.append("-")
        default: name.unicodeScalars.append(scalar)
        }
    }
    return name + "--"
}

/// The first directory receives new files. All directories can contain existing files.
private func profileSessionDirectories(cwd: String, agentDir: String) -> [String] {
    let root = URL(fileURLWithPath: normalizedSessionPath(agentDir)).appendingPathComponent("sessions")
    let cwd = normalizedSessionPath(cwd)
    let resolved = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
    var paths: [String] = []
    for spelling in resolved == cwd ? [cwd] : [cwd, resolved] {
        for name in [sessionFolderName(forCwd: spelling), legacySessionFolderName(forCwd: spelling)] {
            let path = root.appendingPathComponent(name).path
            if !paths.contains(path) { paths.append(path) }
        }
    }
    return paths
}

/// True when `directory` is the cwd's folder in the given agent profile (ignores the environment override).
/// The folder does not have to exist yet. The folder name encodes the cwd text, so a cwd under a symlink
/// (for example `/var` and `/private/var`) matches the folder of either spelling.
public func isProfileSessionDir(_ directory: String, cwd: String, agentDir: String) -> Bool {
    let candidate = normalizedSessionPath(directory)
    return profileSessionDirectories(cwd: cwd, agentDir: agentDir).contains { sessionPathsEqual(candidate, $0) }
}

func getProfileSessionDir(cwd: String, agentDir: String) -> String {
    let dir = profileSessionDirectories(cwd: cwd, agentDir: agentDir)[0]
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}

private func createSessionFileParent(_ path: String) throws {
    let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
}

private func newSessionFilePath(in directory: String, timestamp: String, id: String) throws -> String {
    try SessionManager.validateSessionId(id)
    let fileTimestamp = timestamp.replacingOccurrences(of: ":", with: "-").replacingOccurrences(of: ".", with: "-")
    return URL(fileURLWithPath: directory).appendingPathComponent("\(fileTimestamp)_\(id).jsonl").path
}

/// Write through one descriptor. If an append fails after a partial write, trim back to the
/// previous byte offset before the next entry can be committed.
private func writeSessionLines(_ lines: [String], to path: String, createExclusive: Bool) throws {
    if createExclusive { try createSessionFileParent(path) }
    let data = Data((lines.joined(separator: "\n") + "\n").utf8)
    let flags: Int32 = createExclusive ? (O_WRONLY | O_CREAT | O_EXCL) : O_WRONLY
    let descriptor = Darwin.open(path, flags, 0o600)
    guard descriptor >= 0 else { throw SessionManagerError.writeFailed(path, errno) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    var originalSize: UInt64?
    do {
        originalSize = createExclusive ? 0 : try handle.seekToEnd()
        try handle.write(contentsOf: data)
    } catch {
        if createExclusive {
            try? FileManager.default.removeItem(atPath: path)
        } else if let originalSize {
            // `truncate` works even when the file position moved during a failed write.
            _ = try? handle.truncate(atOffset: originalSize)
        }
        throw error
    }
}

func encodeSessionHeader(_ header: SessionHeader) -> String {
    var dict: [String: Any] = [
        "type": "session",
        "id": header.id,
        "timestamp": header.timestamp,
        "cwd": header.cwd,
    ]
    if let version = header.version { dict["version"] = version }
    if let parentSession = header.parentSession { dict["parentSession"] = parentSession }
    if let metadata = header.metadata {
        dict["metadata"] = metadata.mapValues(\.jsonValue)
    }
    let data = try? JSONSerialization.data(withJSONObject: dict, options: [])
    return String(data: data ?? Data(), encoding: .utf8) ?? ""
}

/// System sections and tool arguments need the second, order-preserving parse.
private func isSystemMessageLine(_ json: [String: Any]) -> Bool {
    if json["type"] as? String == "message" {
        return (json["message"] as? [String: Any])?["role"] as? String == "system"
    }
    if json["type"] as? String == "compaction" {
        return (json["systemMessage"] as? [String: Any])?["role"] as? String == "system"
    }
    return false
}

func encodeSessionEntry(_ entry: SessionEntry) -> String {
    if case .message(let messageEntry) = entry, case .system = messageEntry.message {
        let dict = codingAgentSessionEntryJSONObject(entry)
        var pairs = dict.keys.filter { $0 != "message" }.sorted().map { ($0, OrderedJSON.fromFoundation(dict[$0]!)) }
        pairs.append(("message", encodeAgentMessageJSON(messageEntry.message)))
        return OrderedJSON.object(pairs).serialized()
    }
    if case .compaction(let compaction) = entry, let system = compaction.systemMessage {
        let dict = codingAgentSessionEntryJSONObject(entry)
        var pairs = dict.keys.filter { $0 != "systemMessage" }.sorted().map { ($0, OrderedJSON.fromFoundation(dict[$0]!)) }
        pairs.append(("systemMessage", encodeAgentMessageJSON(.system(system))))
        return OrderedJSON.object(pairs).serialized()
    }
    let dict = codingAgentSessionEntryJSONObject(entry)
    let data = try? JSONSerialization.data(withJSONObject: dict, options: [])
    let text = String(data: data ?? Data(), encoding: .utf8) ?? ""
    guard jsonObjectCarriesToolArguments(dict), let base = try? OrderedJSON.parse(text) else { return text }
    switch entry {
    case .message(let message):
        return replacingToolArgumentObjects(base, using: replacingJSONMembers(base, with: ["message": encodeAgentMessageJSON(message.message)])).serialized()
    case .customMessage(let message):
        if case .blocks(let blocks) = message.content {
            return replacingToolArgumentObjects(base, using: replacingJSONMembers(base, with: ["content": .array(blocks.map(contentBlockToOrderedJSON))])).serialized()
        }
    case .contextEdit(let edit):
        if case .blocks(let blocks) = edit.replacement, let replacement = base["replacement"] {
            return replacingToolArgumentObjects(base, using: replacingJSONMembers(base, with: ["replacement": replacingJSONMembers(replacement,
                with: ["content": .array(blocks.map(contentBlockToOrderedJSON))])])).serialized()
        }
    default: break
    }
    return text
}

private func decodeSessionHeader(_ dict: [String: Any]) -> SessionHeader? {
    guard let id = dict["id"] as? String,
          let timestamp = dict["timestamp"] as? String else {
        return nil
    }
    let cwd = dict["cwd"] as? String ?? ""
    let version = dict["version"] as? Int
    let parentSession = dict["parentSession"] as? String
    let metadata = (dict["metadata"] as? [String: Any]).map { $0.mapValues(AnyCodable.init) }
    return SessionHeader(
        type: "session",
        version: version,
        id: id,
        timestamp: timestamp,
        cwd: cwd,
        parentSession: parentSession,
        metadata: metadata
    )
}

private func decodeSessionEntry(_ dict: [String: Any], ordered: OrderedJSON? = nil) -> SessionEntry? {
    guard let type = dict["type"] as? String else { return nil }
    let id = dict["id"] as? String ?? ""
    let parentId = dict["parentId"] as? String
    let timestamp = dict["timestamp"] as? String ?? isoNow()

    switch type {
    case "message":
        guard let messageDict = dict["message"] as? [String: Any],
              let message = decodeAgentMessage(messageDict, ordered: ordered?["message"]) else { return nil }
        let entry = SessionMessageEntry(id: id, parentId: parentId, timestamp: timestamp, message: message)
        return .message(entry)
    case "thinking_level_change":
        let level = dict["thinkingLevel"] as? String ?? "off"
        return .thinkingLevel(ThinkingLevelChangeEntry(id: id, parentId: parentId, timestamp: timestamp, thinkingLevel: level))
    case "model_change":
        let provider = dict["provider"] as? String ?? ""
        let modelId = dict["modelId"] as? String ?? ""
        return .modelChange(ModelChangeEntry(id: id, parentId: parentId, timestamp: timestamp, provider: provider, modelId: modelId))
    case "usage":
        guard let kind = dict["kind"] as? String, let provider = dict["provider"] as? String,
              let model = dict["model"] as? String, let usage = dict["usage"] as? [String: Any] else { return nil }
        return .usage(UsageEntry(id: id, parentId: parentId, timestamp: timestamp, kind: kind,
                                 provider: provider, model: model, usage: usageFromJSONObject(usage), note: dict["note"] as? String))
    case "compaction":
        let summary = dict["summary"] as? String ?? ""
        let firstKeptEntryId = dict["firstKeptEntryId"] as? String ?? ""
        let tokensBefore = dict["tokensBefore"] as? Int ?? 0
        let details = dict["details"].map { AnyCodable($0) }
        let fromHook = jsonBoolean(dict["fromHook"])
        let systemMessage: SystemMessage?
        if let systemDict = dict["systemMessage"] as? [String: Any],
           case .system(let system) = decodeAgentMessage(systemDict, ordered: ordered?["systemMessage"]) {
            systemMessage = system
        } else { systemMessage = nil }
        return .compaction(CompactionEntry(id: id, parentId: parentId, timestamp: timestamp, summary: summary, firstKeptEntryId: firstKeptEntryId, tokensBefore: tokensBefore, details: details, fromHook: fromHook, usage: (dict["usage"] as? [String: Any]).map(usageFromJSONObject), systemMessage: systemMessage))
    case "context_edit":
        guard let targetId = dict["targetId"] as? String else { return nil }
        let replacement: HookMessageContent?
        if let value = dict["replacement"] as? [String: Any] {
            if let text = value["content"] as? String { replacement = .text(text) }
            else if let blocks = value["content"] as? [[String: Any]] {
                replacement = .blocks(blocks.enumerated().compactMap { index, block in
                    contentBlockFromJSONObject(block, ordered: ordered?["replacement"]?["content"]?[index])
                })
            } else { return nil }
        } else if dict["replacement"] is NSNull { replacement = nil }
        else { return nil }
        return .contextEdit(ContextEditEntry(id: id, parentId: parentId, timestamp: timestamp,
                                             targetId: targetId, replacement: replacement))
    case "branch_summary":
        let summary = dict["summary"] as? String ?? ""
        let fromId = dict["fromId"] as? String ?? ""
        let details = dict["details"].map { AnyCodable($0) }
        let fromHook = jsonBoolean(dict["fromHook"])
        return .branchSummary(BranchSummaryEntry(id: id, parentId: parentId, timestamp: timestamp, fromId: fromId, summary: summary, details: details, fromHook: fromHook, usage: (dict["usage"] as? [String: Any]).map(usageFromJSONObject)))
    case "custom":
        let customType = dict["customType"] as? String ?? ""
        let data = dict["data"].map { AnyCodable($0) }
        return .custom(CustomEntry(id: id, parentId: parentId, timestamp: timestamp, customType: customType, data: data))
    case "custom_message":
        let customType = dict["customType"] as? String ?? ""
        let display = jsonBoolean(dict["display"]) ?? true
        let details = dict["details"].map { AnyCodable($0) }
        let contentValue = dict["content"]
        let content: HookMessageContent
        if let text = contentValue as? String {
            content = .text(text)
        } else if let blocks = contentValue as? [Any] {
            let contentBlocks = blocks.enumerated().compactMap { index, block -> ContentBlock? in
                guard let dict = block as? [String: Any] else { return nil }
                return contentBlockFromJSONObject(dict, ordered: ordered?["content"]?[index])
            }
            content = .blocks(contentBlocks)
        } else {
            content = .text("")
        }
        return .customMessage(CustomMessageEntry(id: id, parentId: parentId, timestamp: timestamp, customType: customType, content: content, details: details, display: display))
    case "label":
        let targetId = dict["targetId"] as? String ?? ""
        let label = dict["label"] as? String
        return .label(LabelEntry(id: id, parentId: parentId, timestamp: timestamp, targetId: targetId, label: label))
    case "session_info":
        let name = (dict["name"] as? String).map { stripControlCharacters($0) }
        return .sessionInfo(SessionInfoEntry(id: id, parentId: parentId, timestamp: timestamp, name: name))
    default:
        return nil
    }
}

private func decodeAgentMessage(_ dict: [String: Any], ordered: OrderedJSON? = nil) -> AgentMessage? {
    guard let role = dict["role"] as? String else { return nil }
    switch role {
    case "system", "user", "assistant", "toolResult":
        return messageFromJSONObject(dict, ordered: ordered).map(AgentMessage.init)
    case "bashExecution", "hookMessage", "branchSummary", "compactionSummary":
        let payload = dict
        let timestamp = (dict["timestamp"] as? Int64) ?? Int64(Date().timeIntervalSince1970 * 1000)
        return .custom(AgentCustomMessage(role: role, payload: AnyCodable(payload), timestamp: timestamp))
    default:
        return nil
    }
}

private func decodeUsage(_ dict: [String: Any]) -> Usage {
    usageFromJSONObject(dict)
}

func codingAgentSessionEntryJSONObject(_ entry: SessionEntry) -> [String: Any] {
    var dict: [String: Any] = [
        "type": entry.type,
        "id": entry.id,
        "parentId": entry.parentId as Any,
        "timestamp": entry.timestamp,
    ]

    switch entry {
    case .message(let message):
        dict["message"] = agentMessageToDict(message.message)
    case .thinkingLevel(let entry):
        dict["thinkingLevel"] = entry.thinkingLevel
    case .modelChange(let entry):
        dict["provider"] = entry.provider
        dict["modelId"] = entry.modelId
    case .usage(let entry):
        dict["kind"] = entry.kind
        dict["provider"] = entry.provider
        dict["model"] = entry.model
        dict["usage"] = usageToJSONObject(entry.usage)
        if let note = entry.note { dict["note"] = note }
    case .compaction(let entry):
        dict["summary"] = entry.summary
        dict["firstKeptEntryId"] = entry.firstKeptEntryId
        dict["tokensBefore"] = entry.tokensBefore
        if let details = entry.details?.jsonValue {
            dict["details"] = details
        }
        if let fromHook = entry.fromHook {
            dict["fromHook"] = fromHook
        }
        if let usage = entry.usage { dict["usage"] = usageToJSONObject(usage) }
        if let systemMessage = entry.systemMessage { dict["systemMessage"] = encodeAgentMessageDict(.system(systemMessage)) }
    case .branchSummary(let entry):
        dict["fromId"] = entry.fromId
        dict["summary"] = entry.summary
        if let details = entry.details?.jsonValue {
            dict["details"] = details
        }
        if let fromHook = entry.fromHook {
            dict["fromHook"] = fromHook
        }
        if let usage = entry.usage { dict["usage"] = usageToJSONObject(usage) }
    case .custom(let entry):
        dict["customType"] = entry.customType
        if let data = entry.data?.jsonValue {
            dict["data"] = data
        }
    case .customMessage(let entry):
        dict["customType"] = entry.customType
        dict["display"] = entry.display
        switch entry.content {
        case .text(let text):
            dict["content"] = text
        case .blocks(let blocks):
            dict["content"] = blocks.map { contentBlockToDict($0) }
        }
        if let details = entry.details?.jsonValue {
            dict["details"] = details
        }
    case .contextEdit(let entry):
        dict["targetId"] = entry.targetId
        if let replacement = entry.replacement {
            switch replacement {
            case .text(let text): dict["replacement"] = ["content": text]
            case .blocks(let blocks): dict["replacement"] = ["content": blocks.map(contentBlockToDict)]
            }
        } else { dict["replacement"] = NSNull() }
    case .label(let entry):
        dict["targetId"] = entry.targetId
        dict["label"] = entry.label as Any
    case .sessionInfo(let entry):
        dict["name"] = entry.name as Any
    }

    return dict
}

// AgentMessage → dict serialization has a single source of truth in `encodeAgentMessageDict`
// (AgentMessageEncoding.swift). Delegate so the session-file and session-event encoders can't drift.
private func agentMessageToDict(_ message: AgentMessage) -> [String: Any] {
    encodeAgentMessageDict(message)
}
