import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodemodeDiscovery
import PiSwiftCodemodeRuntime

/// The catalog, classifier, and image operations scripts can use.
public protocol CodemodeModelRuntime: Sendable {
    func getModelsOfType(_ type: ModelType, provider: String?) -> [AnyModel]
    func getAvailableOfType(_ type: ModelType, provider: String?) async -> [AnyModel]
    func getModelOfType(_ type: ModelType, provider: String, modelId: String) -> AnyModel?
    func generateImages(_ model: ImageModel, context: ImagesContext, options: ImagesOptions?) async -> AssistantImages
    func classify(_ model: ClassifierModel, context: ClassifierContext, options: ClassifierOptions?) async -> ClassifierResult
}

// Keep classifier-only host implementations source compatible.
public extension CodemodeModelRuntime {
    func generateImages(_ model: ImageModel, context: ImagesContext, options: ImagesOptions?) async -> AssistantImages {
        AssistantImages(api: model.api, provider: model.provider, model: model.id,
                        stopReason: .error, errorMessage: "Image generation is unavailable")
    }
}

extension ModelRegistry: CodemodeModelRuntime {}

private enum CodemodeBridgeError: Error, LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let text) = self { return text }
        return nil
    }
}

private func parseJSON(_ text: String) throws -> AnyCodable {
    try JSONDecoder().decode(AnyCodable.self, from: Data(text.utf8))
}

private func jsonText(_ value: AnyCodable) throws -> String {
    let data = try JSONEncoder().encode(value)
    return String(data: data, encoding: .utf8) ?? "null"
}

private func previewJSON(_ text: String) -> String {
    CodemodeNestedCall.preview(text, limit: 200)
}

private func textOf(_ result: AgentToolResult) -> String {
    result.content.compactMap { block -> String? in
        if case .text(let item) = block { return item.text }
        return nil
    }.joined(separator: "\n")
}

private func modelInfo(_ model: AnyModel) throws -> AnyCodable {
    let data = try JSONEncoder().encode(model)
    guard var fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw CodemodeBridgeError.message("Could not encode model")
    }
    fields.removeValue(forKey: "headers")
    return AnyCodable(fields)
}

private func modelType(_ value: Any?) throws -> ModelType {
    if let raw = value as? String, let type = ModelType(rawValue: raw) { return type }
    let shown = value.map { (try? jsonText(AnyCodable($0))) ?? "undefined" } ?? "undefined"
    throw CodemodeBridgeError.message("Unknown model type \(shown). Use \"chat\", \"image\", or \"classifier\".")
}

private func provider(_ value: Any?) throws -> String? {
    guard let value, !(value is NSNull) else { return nil }
    guard let string = value as? String else { throw CodemodeBridgeError.message("provider must be a string") }
    return string
}

private func arguments(_ text: String) throws -> [AnyCodable] {
    guard let values = try parseJSON(text).value as? [Any] else {
        throw CodemodeBridgeError.message("Invalid global arguments")
    }
    return values.map(AnyCodable.init)
}

private func describeValue(_ value: OrderedJSON?) -> String {
    guard let value else { return "undefined" }
    switch value {
    case .null: return "null"
    case .array(let items): return items.isEmpty ? "an empty array" : "an array"
    case .object(let items):
        let keys = items.map { $0.0 }
        return keys.isEmpty ? "{}" : "{ \(keys.prefix(6).joined(separator: ", "))\(keys.count > 6 ? ", ..." : "") }"
    case .string: return "a string"
    case .bool: return "a boolean"
    default: return "a number"
    }
}

private let classifierContextShape = #"{ state: { ... }, images?: [{ type: "image", data: <base64>, mimeType }], questions: { <id>: { type: "choice", instructions, criteria: { <label>: <meaning> } } | { type: "score", instructions, criteria: [<lowest level>, ..., <highest level>] } | { type: "bool", instructions, criteria: { true: <meaning>, false: <meaning> } } } }"#

private func classifierContext(_ ordered: OrderedJSON?) throws -> ClassifierContext {
    func fail(_ problem: String) -> CodemodeBridgeError {
        .message("models.classify() \(problem). Expected context: \(classifierContextShape). See \"Classify\" in \(CODEMODE_DOCS_PATH).")
    }
    guard let ordered, ordered.objectEntries != nil else {
        throw fail("expects a context object as its second argument, got \(describeValue(ordered))")
    }
    guard let state = ordered["state"], state.objectEntries != nil else {
        throw fail("context.state must be an object, got \(describeValue(ordered["state"]))")
    }
    var images: [ImageContent]?
    if let value = ordered["images"] {
        guard case .array(let blocks) = value else {
            throw fail("context.images must be an array, got \(describeValue(value))")
        }
        images = try blocks.enumerated().map { index, block in
            guard block.objectEntries != nil, block["type"]?.stringValue == "image",
                  let data = block["data"]?.stringValue, let mimeType = block["mimeType"]?.stringValue else {
                throw fail("context.images[\(index)] must be an image block, got \(describeValue(block))")
            }
            return ImageContent(data: data, mimeType: mimeType)
        }
    }
    guard let questions = ordered["questions"]?.objectEntries, !questions.isEmpty else {
        throw fail("context.questions must map question IDs to questions, got \(describeValue(ordered["questions"]))")
    }
    let stateValue = try parseJSON(state.serialized())
    let stateFields = (stateValue.value as? [String: Any] ?? [:]).mapValues(AnyCodable.init)
    var parsedQuestions: [(String, ClassifierQuestion)] = []
    for (name, question) in questions {
        let at = "context.questions.\(name)"
        guard question.objectEntries != nil else { throw fail("\(at) must be a question object, got \(describeValue(question))") }
        guard let instructions = question["instructions"]?.stringValue else { throw fail("\(at).instructions must be a string") }
        switch question["type"]?.stringValue {
        case "choice":
            guard let criteria = question["criteria"]?.objectEntries, !criteria.isEmpty,
                  criteria.allSatisfy({ $0.1.stringValue != nil }) else {
                throw fail("\(at) is a \"choice\" question, so criteria must map each label to its meaning")
            }
            parsedQuestions.append((name, .choice(instructions: instructions,
                criteria: ClassifierChoiceCriteria(criteria.map { ($0.0, $0.1.stringValue!) }))))
        case "score":
            guard case .array(let criteria)? = question["criteria"], !criteria.isEmpty,
                  criteria.allSatisfy({ $0.stringValue != nil }) else {
                throw fail("\(at) is a \"score\" question, so criteria must list the levels as strings, lowest first")
            }
            parsedQuestions.append((name, .score(instructions: instructions, criteria: criteria.compactMap(\.stringValue))))
        case "bool":
            guard let yes = question["criteria"]?["true"]?.stringValue,
                  let no = question["criteria"]?["false"]?.stringValue else {
                throw fail("\(at) is a \"bool\" question, so criteria must be { true: string, false: string }")
            }
            parsedQuestions.append((name, .bool(instructions: instructions, trueCriterion: yes, falseCriterion: no)))
        default:
            throw fail("\(at).type must be \"choice\", \"score\", or \"bool\", got \(question["type"]?.serialized() ?? "undefined")")
        }
    }
    return ClassifierContext(state: stateFields, questions: ClassifierQuestions(parsedQuestions), images: images)
}

private func imagesContext(_ context: OrderedJSON?) throws -> ImagesContext {
    func fail(_ problem: String) -> CodemodeBridgeError {
        .message("models.generateImages() \(problem). Expected context: { input: [{ type: \"text\", text: <prompt> }, ...optional { type: \"image\", data: <base64>, mimeType } references] }. See \"Generate images\" in \(CODEMODE_DOCS_PATH).")
    }
    guard let context, context.objectEntries != nil else {
        throw fail("expects a context object as its second argument, got \(describeValue(context))")
    }
    guard case .array(let input)? = context["input"], !input.isEmpty else {
        throw fail("context.input must be a non-empty array of blocks, got \(describeValue(context["input"]))")
    }
    let blocks = try input.enumerated().map { index, block -> ContentBlock in
        if block["type"]?.stringValue == "text", let text = block["text"]?.stringValue {
            return .text(TextContent(text: text))
        }
        if block["type"]?.stringValue == "image", let data = block["data"]?.stringValue,
           let mime = block["mimeType"]?.stringValue { return .image(ImageContent(data: data, mimeType: mime)) }
        throw fail("context.input[\(index)] must be a text or image block, got \(describeValue(block))")
    }
    return ImagesContext(input: blocks)
}

// ECMAScript String.trim whitespace, including FEFF but excluding NEL (0085).
private let scriptWhitespace = CharacterSet(charactersIn:
    "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D}\u{0020}\u{00A0}\u{1680}" +
    "\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}" +
    "\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}")

private func imagesOptions(_ options: OrderedJSON?) throws -> (aspectRatio: String?, size: String?) {
    guard let options else { return (nil, nil) }
    if case .null = options { return (nil, nil) }
    func fail(_ problem: String) -> CodemodeBridgeError {
        .message("models.generateImages() \(problem). Expected options: { aspectRatio?, size? }. See \"Generate images\" in \(CODEMODE_DOCS_PATH).")
    }
    guard let entries = options.objectEntries else {
        throw fail("expects an options object as its third argument, got \(describeValue(options))")
    }
    if let unknown = entries.first(where: { $0.0 != "aspectRatio" && $0.0 != "size" }) {
        throw fail("does not accept options.\(unknown.0)")
    }
    func checked(_ key: String) throws -> String? {
        guard let value = options[key] else { return nil }
        guard let string = value.stringValue, !string.trimmingCharacters(in: scriptWhitespace).isEmpty else {
            throw fail("options.\(key) must be a non-empty string, got \(describeValue(value))")
        }
        return string.trimmingCharacters(in: scriptWhitespace)
    }
    return (try checked("aspectRatio"), try checked("size"))
}

private func imagesResult(_ result: AssistantImages) -> AnyCodable {
    var fields: [String: Any] = ["api": result.api.rawValue, "provider": result.provider,
        "model": result.model, "stopReason": result.stopReason.rawValue, "timestamp": result.timestamp,
        "output": result.output.map { block -> [String: Any] in
            switch block {
            case .text(let text): return ["type": "text", "text": text.text]
            case .image(let image): return ["type": "image", "data": image.data, "mimeType": image.mimeType]
            default: return [:]
            }
        }]
    if let id = result.responseId { fields["responseId"] = id }
    if let error = result.errorMessage { fields["errorMessage"] = error }
    if let usage = result.usage { fields["usage"] = usageInfo(usage) }
    return AnyCodable(fields)
}

private func usageInfo(_ usage: Usage) -> [String: Any] {
    var cost: [String: Any] = ["input": usage.cost.input, "output": usage.cost.output,
        "cacheRead": usage.cost.cacheRead, "cacheWrite": usage.cost.cacheWrite,
        "total": usage.cost.total]
    if let value = usage.cost.totalFromProvider { cost["totalFromProvider"] = value }
    var reported: [String: Any] = [
        "input": usage.input, "output": usage.output,
        "cacheRead": usage.cacheRead, "cacheWrite": usage.cacheWrite,
        "totalTokens": usage.totalTokens,
        "cost": cost
    ]
    if let value = usage.cacheWrite1h { reported["cacheWrite1h"] = value }
    if let value = usage.reasoning { reported["reasoning"] = value }
    if let value = usage.imageOutput { reported["imageOutput"] = value }
    return reported
}

private func classifierResult(_ result: ClassifierResult) -> AnyCodable {
    let answers: [String: Any] = result.answers.mapValues { answer in
        switch answer {
        case .choice(let choice, let probabilities, let confidence):
            return ["type": "choice", "choice": choice, "probabilities": probabilities, "confidence": confidence]
        case .score(let score, let confidence):
            return ["type": "score", "score": score, "confidence": confidence]
        case .bool(let probability):
            return ["type": "bool", "probability": probability]
        }
    }
    var fields: [String: Any] = [
        "api": result.api.rawValue, "provider": result.provider, "model": result.model,
        "answers": answers, "stopReason": result.stopReason.rawValue, "timestamp": result.timestamp
    ]
    if let message = result.errorMessage { fields["errorMessage"] = message }
    if let id = result.responseId { fields["responseId"] = id }
    if let usage = result.usage {
        fields["usage"] = usageInfo(usage)
    }
    return AnyCodable(fields)
}

private actor ClassifyLimit {
    private var active = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if active >= 4 {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            active += 1
        }
    }

    func release() {
        if !waiting.isEmpty { waiting.removeFirst().resume() }
        else { active -= 1 }
    }
}

private actor CodemodeCallState {
    private var calls: [CodemodeNestedCall] = []
    private var usage: Usage?
    private var modelCallCount = 0
    private var generatedImages = 0
    private var closed = false
    private var rejectedIDs: Set<String> = []
    private var nativeCallIndexes: Set<Int> = []
    private var rowByCallID: [Int: Int] = [:]
    private var nextCallID = 1
    private var waitingStarts: [Int: CheckedContinuation<Void, Never>] = [:]
    private var notStartedCallIDs: Set<Int> = []
    private var lateRecordCount = 0
    private let recordLateCall: (@Sendable (String, CodemodeNestedCall) -> Void)?
    private let toolCallId: String
    private let onUpdate: AgentToolUpdateCallback?

    init(toolCallId: String, onUpdate: AgentToolUpdateCallback?,
         recordLateCall: (@Sendable (String, CodemodeNestedCall) -> Void)?) {
        self.toolCallId = toolCallId
        self.onUpdate = onUpdate
        self.recordLateCall = recordLateCall
    }

    private func recordAfterEnd(_ call: CodemodeNestedCall) {
        guard closed, lateRecordCount < 128 else {
            return
        }
        lateRecordCount += 1
        var bounded = call
        bounded.name = CodemodeNestedCall.preview(call.name, limit: 200)
        recordLateCall?(toolCallId, bounded)
    }

    func publish() {
        let rows = calls.map { row -> [String: Any] in
            var fields: [String: Any] = ["id": row.id, "name": row.name, "args": row.args,
                                         "status": row.status.rawValue]
            if let duration = row.durationMs { fields["durationMs"] = duration }
            if let error = row.error { fields["error"] = error }
            if let cost = row.cost { fields["cost"] = cost }
            return fields
        }
        onUpdate?(AgentToolResult(content: [], details: AnyCodable(["calls": rows])))
    }

    func start(id: String, name: String, args: String) -> Int {
        guard !closed else { return -1 }
        calls.append(CodemodeNestedCall(id: id, name: name, args: previewJSON(args), status: .running))
        publish()
        return calls.count - 1
    }

    /// The bridge numbers tool and global calls together. Its callback tasks
    /// can arrive out of order. Publish rows in script order before a later
    /// tool can release an earlier wait. Execution itself stays concurrent.
    func startCall(_ call: CodemodeRuntimeCall, ordered: Bool) async -> Int {
        if ordered && !closed {
            if call.id > nextCallID {
                await withCheckedContinuation { waitingStarts[call.id] = $0 }
            }
            nextCallID += 1
            waitingStarts.removeValue(forKey: nextCallID)?.resume()
        }
        guard call.target == .tool else { return -1 }
        let index = start(id: "\(toolCallId)/?", name: call.name, args: call.argsJSON ?? "")
        if index >= 0 {
            rowByCallID[call.id] = index
        }
        return index
    }

    func renameTool(index: Int, name: String) {
        guard !closed, !calls[index].name.utf8.elementsEqual(name.utf8) else { return }
        calls[index].name = name
        publish()
    }

    /// Marks the row as dispatched to a native tool or model. A row that was never dispatched
    /// cannot have an unknown outcome.
    func beginNativeCall(index: Int, signal: CancellationToken,
                         notStartedMessage: String = codemodeNotStartedMessage) -> Bool {
        guard calls.indices.contains(index), !closed else {
            return false
        }
        guard !signal.isCancelled else {
            cancelBeforeDispatch(index: index, error: notStartedMessage)
            return false
        }
        nativeCallIndexes.insert(index)
        return true
    }

    func cancelBeforeDispatch(index: Int, error: String = codemodeNotStartedMessage) {
        guard calls.indices.contains(index), !closed, calls[index].status == .running else {
            return
        }
        calls[index].status = .cancelled
        calls[index].error = error
        publish()
    }

    /// A call the script made before it ended can start after the result is complete.
    /// `complete(rejected:unfinished:)` usually recorded it already.
    func recordNotStarted(callID: Int, name: String, args: String) {
        guard closed, notStartedCallIDs.insert(callID).inserted else {
            return
        }
        appendNotStarted(name: name, args: args)
        if let call = calls.last {
            recordAfterEnd(call)
        }
        publish()
    }

    private func appendNotStarted(name: String, args: String) {
        calls.append(CodemodeNestedCall(id: "\(toolCallId)/?", name: name, args: previewJSON(args),
                                        status: .cancelled, error: codemodeNotStartedMessage))
    }

    func nextModelCallID(_ name: String) -> String {
        modelCallCount += 1
        return "\(toolCallId)/\(name)/\(modelCallCount)"
    }

    func addGeneratedImages(_ count: Int) { if !closed { generatedImages += count } }

    func finish(index: Int, id: String? = nil, status: CodemodeNestedCallStatus,
                durationMs: Double, error: String? = nil, cost: Double? = nil, usage newUsage: Usage? = nil) {
        guard calls.indices.contains(index) else {
            return
        }
        if let id { calls[index].id = id }
        calls[index].status = status
        calls[index].durationMs = durationMs
        calls[index].error = error
        calls[index].cost = cost
        if let newUsage { usage = usage.map { combineUsage($0, newUsage) } ?? newUsage }
        recordAfterEnd(calls[index])
        publish()
    }

    func recordRejected(_ call: CodemodeRuntimeCall) {
        guard appendRejected(call) else {
            return
        }
        if let call = calls.last {
            recordAfterEnd(call)
        }
        publish()
    }

    /// Adds one row per rejected call ID. The runtime and its callback can report the same call.
    private func appendRejected(_ call: CodemodeRuntimeCall) -> Bool {
        let id = "\(toolCallId)/rejected/\(call.id)"
        guard rejectedIDs.count < 128, rejectedIDs.insert(id).inserted else {
            return false
        }
        calls.append(CodemodeNestedCall(id: id, name: call.name, args: call.argsJSON ?? "",
                                        status: .rejectedAfterEnd, error: "Execution ended before dispatch"))
        return true
    }

    /// - Parameter unfinished: Tool calls that the script made before it ended and that have no reply.
    func complete(rejected: [CodemodeRuntimeCall], unfinished: [CodemodeRuntimeCall])
        -> (calls: [CodemodeNestedCall], usage: Usage?, generatedImages: Int) {
        for call in unfinished where rowByCallID[call.id] == nil && notStartedCallIDs.insert(call.id).inserted {
            appendNotStarted(name: call.name, args: call.argsJSON ?? "")
        }
        for call in rejected {
            _ = appendRejected(call)
        }
        closed = true
        for waiter in waitingStarts.values { waiter.resume() }
        waitingStarts.removeAll()
        for index in calls.indices where calls[index].status == .running {
            if nativeCallIndexes.contains(index) {
                calls[index].status = .outcomeUnknown
                calls[index].error = "outcome_unknown: the native operation may still be running"
            } else {
                // The script ended while the call was still in preparation or validation,
                // before dispatch: it never started.
                calls[index].status = .cancelled
                calls[index].error = calls[index].error ?? codemodeNotStartedMessage
            }
        }
        publish()
        return (calls, usage, generatedImages)
    }
}

/// Replay writes from the active branch, from root to leaf.
public func readCodemodeStore(_ branch: [SessionEntry]) -> [String: AnyCodable] {
    var store: [String: AnyCodable] = [:]
    for entry in branch {
        guard case .custom(let custom) = entry,
              custom.customType == CODEMODE_STORE_ENTRY_TYPE,
              let data = custom.data?.value as? [String: Any],
              let set = data["set"] as? [String: Any],
              let deleted = data["delete"] as? [String] else { continue }
        for key in deleted { store.removeValue(forKey: key) }
        for (key, value) in set { store[key] = AnyCodable(value) }
    }
    return store
}

private func success(_ value: AnyCodable?) -> CodemodeRuntimeReply {
    CodemodeRuntimeReply(ok: true, payloadJSON: value.flatMap { try? jsonText($0) })
}

private func failure(_ message: String) -> CodemodeRuntimeReply {
    CodemodeRuntimeReply(ok: false, payloadJSON: message)
}

private let codemodeNotStartedMessage = "Execution ended before the tool call started"

private func handleTool(_ call: CodemodeRuntimeCall, declared: AgentTool?, pending: ScriptPending,
                        context: CustomToolContext?,
                        state: CodemodeCallState, options: CodemodeToolOptions) async -> CodemodeRuntimeReply {
    guard let context else { return failure("Tool calls need a session") }
    let entry = call.pendingNamespace.flatMap { pending.named([$0]).first }
    let started = Date()
    let argsJSON = call.argsJSON ?? "{}"
    let index = await state.startCall(call, ordered: !pending.entries.isEmpty)
    guard index >= 0 else {
        await state.recordNotStarted(callID: call.id, name: call.name, args: call.argsJSON ?? "")
        return failure(codemodeNotStartedMessage)
    }
    guard !call.signal.isCancelled else {
        await state.cancelBeforeDispatch(index: index)
        return failure(codemodeNotStartedMessage)
    }
    do {
        let tool: AgentTool
        if let entry {
            do {
                try await pending.waitFor([entry], signal: call.signal)
            } catch {
                await state.cancelBeforeDispatch(index: index)
                return failure(codemodeNotStartedMessage)
            }
            let tools = pending.toolsUnder(entry.namespace.name, in: context)
            guard let resolved = pending.resolve(call.name, tools: tools, in: context) else {
                throw CodemodeBridgeError.message(pending.unavailable(call.name, entry: entry, tools: tools))
            }
            tool = resolved
            await state.renameTool(index: index, name: tool.name)
        } else if let declared {
            tool = declared
        } else {
            throw CodemodeBridgeError.message("Tool calls need a session")
        }
        // Prepare and validate once here, so every host sees schema failures before dispatch.
        let args: [String: AnyCodable]
        do {
            guard let object = try parseJSON(argsJSON).value as? [String: Any] else {
                throw CodemodeBridgeError.message("Tool arguments must be an object")
            }
            var prepared = object.mapValues(AnyCodable.init)
            if let prepare = tool.prepareArguments, let rewritten = try await prepare(prepared) {
                prepared = rewritten
            }
            let source = parseToolArgumentsSource(argsJSON)
            args = try validateToolArguments(tool: tool.aiTool,
                toolCall: ToolCall(id: "\(call.id)", name: tool.name,
                                   arguments: toolArgumentsWithOrder(prepared, argumentsJSON: source),
                                   argumentsJSON: source))
        } catch {
            throw CodemodeBridgeError.message((options.validationErrorPrefix ?? "") + error.localizedDescription)
        }
        guard await state.beginNativeCall(index: index, signal: call.signal) else {
            return failure(codemodeNotStartedMessage)
        }
        let outcome = await context.executeTool(name: tool.name, args: args,
                                                 options: ExecuteToolOptions(signal: call.signal,
                                                     argumentsJSON: parseToolArgumentsSource(argsJSON),
                                                     argumentsPrepared: true))
        let body = textOf(outcome.result)
        let unknown = (outcome.result.details?.value as? [String: Any])?["outcome"] as? String == "unknown"
        let message = unknown && body.isEmpty ? "outcome_unknown: the native operation may still be running" : body
        let status: CodemodeNestedCallStatus = unknown ? .outcomeUnknown : outcome.isError ? (call.signal.isCancelled ? .cancelled : .error) : .ok
        await state.finish(index: index, id: outcome.toolCall.id, status: status,
                           durationMs: Date().timeIntervalSince(started) * 1000,
                           error: unknown || outcome.isError ? (message.isEmpty ? "Tool \"\(tool.name)\" failed" : message) : nil)
        if unknown {
            return failure(message)
        }
        if let structured = outcome.result.structuredContent, tool.outputSchema != nil {
            return success(structured)
        }
        if outcome.isError { return failure(body.isEmpty ? "Tool \"\(tool.name)\" failed" : body) }
        return success(AnyCodable(body))
    } catch {
        let message = error.localizedDescription
        await state.finish(index: index, status: call.signal.isCancelled ? .cancelled : .error,
                           durationMs: Date().timeIntervalSince(started) * 1000, error: message)
        return failure(message)
    }
}

/// Keep discovery summaries small. The full description and schema stay in `samples`.
private func toolSearchSummaryDescription(_ description: String) -> String {
    let paragraph = description.components(separatedBy: "\n").first ?? ""
    var summary = paragraph.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    if let sentenceEnd = summary.range(of: ". ") {
        summary = String(summary[...sentenceEnd.lowerBound])
    }
    guard summary.count > 160 else {
        return summary
    }
    let prefix = String(summary.prefix(159))
    if let wordEnd = prefix.lastIndex(of: " ") {
        return String(prefix[..<wordEnd]) + "…"
    }
    return prefix + "…"
}

/// Each execution has its own namespace records and immutable discovery catalog.
private struct ExecutionCatalog: Sendable {
    let catalog: DiscoveryCatalog
    let versions: [Data: String]
    let summaries: [Data: String]?

    init(_ tools: [ToolInfo], pending: [PendingNamespace], detail: CodemodeSearchResultDetail) {
        if detail == .summary {
            summaries = Dictionary(tools.map { (Data($0.name.utf8), toolSearchSummaryDescription($0.description)) },
                                   uniquingKeysWith: { _, last in last })
        } else {
            summaries = nil
        }
        let namespaces = codemodeNamespaces(tools, pending: pending, keepFirst: true)
        var versions: [Data: String] = [:]
        var seen = Set<Data>()
        for namespace in tools.compactMap(\.namespace) + pending.map(\.namespace) {
            let key = Data(namespace.name.utf8)
            if seen.insert(key).inserted {
                versions[key] = namespace.version
            }
        }
        catalog = DiscoveryCatalog(tools: tools.map { codemodeDiscoveryTool($0) }, namespaces: namespaces)
        self.versions = versions
    }

    func reply(to global: DiscoveryGlobal, args: [OrderedJSON]) throws -> CodemodeRuntimeReply {
        let result: OrderedJSON?
        if global == .searchTools, let summaries {
            result = try PiSwiftCodemodeDiscovery.discover(catalog, global: global, args: args) { tool in
                .object([("name", .string(toCodemodeIdentifier(tool.name))),
                         ("namespace", tool.namespace.map(OrderedJSON.string) ?? .null),
                         ("description", .string(summaries[Data(tool.name.utf8)] ?? ""))])
            }
        } else {
            result = try PiSwiftCodemodeDiscovery.discover(catalog, global: global, args: args)
        }
        if global == .describeNamespace, case .object(let fields) = result,
           let name = result?["name"]?.stringValue, let version = versions[Data(name.utf8)] {
            let namespace = OrderedJSON.object(fields + [("version", .string(version))])
            return CodemodeRuntimeReply(ok: true, payloadJSON: namespace.serialized())
        }
        return CodemodeRuntimeReply(ok: true, payloadJSON: result?.serialized())
    }
}

private func handleGlobal(_ call: CodemodeRuntimeCall, discovery: @Sendable () -> ExecutionCatalog,
                          pending: ScriptPending, options: CodemodeToolOptions,
                          modelRuntime: (any CodemodeModelRuntime)?, sessionId: String?, state: CodemodeCallState,
                          limit: ClassifyLimit, clientIdentityProvider: ClientIdentityProvider? = nil) async -> CodemodeRuntimeReply {
    do {
        if let global = DiscoveryGlobal(rawValue: call.name) {
            options.recordDiscoveryCall?(call.name)
            guard case .array(let values) = try OrderedJSON.parse(call.argsJSON ?? "[]") else {
                return failure("Invalid global arguments")
            }
            let named = namedNamespaces(discovery().catalog, global: global, args: values)
                .filter(\.pending).map(\.name)
            try await pending.waitFor(pending.named(named), signal: call.signal)
            return try discovery().reply(to: global, args: values)
        }
        let args = try arguments(call.argsJSON ?? "[]")
        let raw = args.map { $0.value }
        switch call.name {
        case "models.getModelsOfType", "models.getAvailableOfType", "models.getModelOfType", "models.classify", "models.generateImages":
            guard let models = modelRuntime else { throw CodemodeBridgeError.message("Model API is unavailable") }
            switch call.name {
            case "models.getModelsOfType":
                return success(AnyCodable(try models.getModelsOfType(modelType(raw.first), provider: try provider(raw.dropFirst().first)).map { try modelInfo($0).value }))
            case "models.getAvailableOfType":
                let found = await models.getAvailableOfType(try modelType(raw.first), provider: try provider(raw.dropFirst().first))
                return success(AnyCodable(try found.map { try modelInfo($0).value }))
            case "models.getModelOfType":
                guard raw.count >= 3, let providerName = raw[1] as? String,
                      let id = raw[2] as? String else {
                    let ordered = try OrderedJSON.parse(call.argsJSON ?? "[]")
                    guard case .array(let values) = ordered else { return failure("Invalid global arguments") }
                    throw CodemodeBridgeError.message("models.getModelOfType(type, provider, id) expects three strings, got (\(values.map { describeValue($0) }.joined(separator: ", "))). The provider and the id are separate arguments, for example models.getModelOfType(\"classifier\", \"typesafe\", \"jev-latest\").")
                }
                guard let found = models.getModelOfType(try modelType(raw.first), provider: providerName, modelId: id) else {
                    return success(nil)
                }
                return success(try modelInfo(found))
            default:
                let type: ModelType = call.name == "models.classify" ? .classifier : .image
                let article = type == .image ? "an image" : "a classifier"
                let listHint = "List the \(type.rawValue) models you can use with models.getAvailableOfType(\"\(type.rawValue)\")."
                guard case .array(let ordered) = try OrderedJSON.parse(call.argsJSON ?? "[]") else { return failure("Invalid global arguments") }
                guard let reference = raw.first as? [String: Any],
                      let providerName = reference["provider"] as? String,
                      let id = reference["id"] as? String else {
                    let missing = raw.isEmpty || raw[0] is NSNull
                    let hint = missing ? " models.getModelOfType() returns undefined for an unknown provider or id." : ""
                    throw CodemodeBridgeError.message("\(call.name)() expects \(article) model as its first argument, got \(describeValue(ordered.first)).\(hint) \(listHint)")
                }
                guard let resolved = models.getModelOfType(type, provider: providerName, modelId: id) else {
                    let actual = [ModelType.chat, .image, .classifier].first { $0 != type && models.getModelOfType($0, provider: providerName, modelId: id) != nil }
                    if let actual {
                        let actualArticle = actual == .image ? "an image" : "a \(actual.rawValue)"
                        throw CodemodeBridgeError.message("\"\(providerName)/\(id)\" is \(actualArticle) model, not \(article) model. \(listHint)")
                    }
                    throw CodemodeBridgeError.message("Unknown \(type.rawValue) model \"\(providerName)/\(id)\". \(listHint)")
                }
                let contextValue = ordered.count > 1 ? ordered[1] : nil
                let classifier = type == .classifier ? try classifierContext(contextValue) : nil
                let images = type == .image ? try imagesContext(contextValue) : nil
                let imageOptions = type == .image ? try imagesOptions(ordered.count > 2 ? ordered[2] : nil) : (nil, nil)
                let rowID = await state.nextModelCallID(call.name)
                let index = await state.start(id: rowID, name: call.name,
                                              args: "\(providerName)/\(id)")
                let started = Date()
                await limit.acquire()
                let notStarted = "Execution ended before the model call started"
                guard await state.beginNativeCall(index: index, signal: call.signal,
                                                  notStartedMessage: notStarted) else {
                    await limit.release()
                    return failure(notStarted)
                }
                let reply: AnyCodable
                let stopReason: String
                let errorMessage: String?
                let usage: Usage?
                switch resolved {
                case .classifier(let model):
                    let result = await models.classify(model, context: classifier!, options: ClassifierOptions(
                        signal: call.signal, identity: clientIdentityProvider?(), sessionId: sessionId))
                    reply = classifierResult(result)
                    stopReason = result.stopReason.rawValue
                    errorMessage = result.errorMessage
                    usage = result.usage
                case .image(let model):
                    let result = await models.generateImages(model, context: images!, options: ImagesOptions(
                        aspectRatio: imageOptions.0, size: imageOptions.1, sessionId: sessionId,
                        signal: call.signal, identity: clientIdentityProvider?()))
                    await state.addGeneratedImages(result.output.filter { if case .image = $0 { return true }; return false }.count)
                    reply = imagesResult(result)
                    stopReason = result.stopReason.rawValue
                    errorMessage = result.errorMessage
                    usage = result.usage
                case .chat:
                    await limit.release()
                    throw CodemodeBridgeError.message("Invalid model type")
                }
                await limit.release()
                let status: CodemodeNestedCallStatus = stopReason == "stop" ? .ok : stopReason == "aborted" ? .cancelled : .error
                await state.finish(index: index, status: status,
                                   durationMs: Date().timeIntervalSince(started) * 1000,
                                   error: errorMessage, cost: usage?.cost.total, usage: usage)
                return success(reply)
            }
        default:
            throw CodemodeBridgeError.message("Unknown global \(call.name)")
        }
    } catch {
        return failure(error.localizedDescription)
    }
}

/// Execute one script and format its output for the model.
public func executeCodemode(toolCallId: String, params: [String: AnyCodable],
                            signal: CancellationToken? = nil, onUpdate: AgentToolUpdateCallback? = nil,
                            context: CustomToolContext? = nil,
                            options: CodemodeToolOptions = .init(),
                            forceWatchdog: Bool = false) async throws -> AgentToolResult {
    let started = Date()
    guard let code = params["code"]?.value as? String else {
        throw CodemodeSourceError((options.validationErrorPrefix ?? "") + "codemode expects a code string")
    }
    let parsed: ParsedCodemodeSource
    let timeoutMs: Int?
    do {
        parsed = try parseCodemodeSource(code)
        let defaultTimeout = options.defaultTimeoutMs ?? options.getDefaultTimeoutMs?()
        let maximum = options.maxTimeoutMs ?? options.getMaxTimeoutMs?()
        for value in [defaultTimeout, maximum].compactMap({ $0 }) {
            guard value > 0, value <= 2_147_483_647 else {
                throw CodemodeSourceError("Host timeout must be a positive integer up to 2147483647")
            }
        }
        if let requested = parsed.options.timeoutMs, let maximum, requested > maximum {
            throw CodemodeSourceError("Script timeout must not exceed \(maximum) ms")
        }
        // The host maximum also limits a script that requests no timeout.
        timeoutMs = parsed.options.timeoutMs ?? [defaultTimeout, maximum].compactMap { $0 }.min()
    } catch {
        throw CodemodeSourceError((options.validationErrorPrefix ?? "") + error.localizedDescription)
    }
    // A concurrent registration publishes its tool before readiness settles.
    // Capture pending first so the tool is in at least one of these snapshots.
    let pending = ScriptPending(entries: context == nil ? [] : options.getPendingNamespaces?() ?? [],
                                timeout: options.pendingWait)
    let callable = context.map { getCodemodeCallableTools($0.liveTools?() ?? $0.tools) } ?? []
    // This check covers the sandbox identifiers, so the sandbox does not do it again.
    if options.collisionPolicy == .reject, let collision = codemodeToolIdentifierCollision(callable.map(\.name)) {
        throw CodemodeSourceError((options.validationErrorPrefix ?? "") + collision)
    }
    let runtimeTools = codemodeCallableInfo(callable, options: options, includeNamespaces: false).map { tool in
        CodemodeRuntimeTool(name: tool.name, description: PiSwiftCodemodeDiscovery.renderToolSample(codemodeDiscoveryTool(tool)))
    }
    let cached = LockedState<(remaining: Int, catalog: ExecutionCatalog)?>(nil)
    let discovery: @Sendable () -> ExecutionCatalog = {
        cached.withLock { current in
            let remaining = pending.stillPending
            if let current, current.remaining == remaining.count { return current.catalog }
            var available = callable
            if let context, !pending.entries.isEmpty {
                let known = Set(callable.map { Data($0.name.utf8) })
                for name in pending.names {
                    available += pending.toolsUnder(name, in: context).filter { !known.contains(Data($0.name.utf8)) }
                }
            }
            let tools = codemodeCallableInfo(available, options: options, includeNamespaces: true)
            let catalog = ExecutionCatalog(tools, pending: remaining, detail: options.searchResultDetail)
            current = (remaining.count, catalog)
            return catalog
        }
    }
    let modelRuntime = options.modelRuntime ?? context?.modelRegistry
    let sessionId = context.map { $0.sessionManager.getSessionId() }.flatMap { $0.isEmpty ? nil : $0 }
    var globals = DiscoveryGlobal.allCases.map { CodemodeRuntimeGlobal(name: $0.rawValue, spread: true) }
    if options.models && modelRuntime != nil {
        globals += ["models.getModelsOfType", "models.getAvailableOfType", "models.getModelOfType", "models.classify", "models.generateImages"]
            .map { CodemodeRuntimeGlobal(name: $0, spread: true) }
    }
    let state = CodemodeCallState(toolCallId: toolCallId, onUpdate: onUpdate,
                                  recordLateCall: options.recordLateCall)
    // Start progress before the sandbox can execute its first statement.
    await state.publish()
    let limit = ClassifyLimit()
    let byName = Dictionary(callable.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    let result = await JSCCodemodeEngine.execute(
        code: parsed.code, tools: runtimeTools, globals: globals,
        pendingNamespaces: pending.names,
        store: context.map { readCodemodeStore($0.sessionManager.getBranch()) } ?? [:],
        timeoutMs: timeoutMs, signal: signal, forceWatchdog: forceWatchdog,
        // An abandoned JavaScriptCore thread retains this closure. It must not retain the call state.
        onRejectedCall: { [weak state] call in
            guard let state else {
                return
            }
            Task {
                await state.recordRejected(call)
            }
        },
        onCall: { call in
            switch call.target {
            case .tool:
                return await handleTool(call, declared: byName[call.name], pending: pending,
                                        context: context, state: state, options: options)
            case .global:
                if !pending.entries.isEmpty { _ = await state.startCall(call, ordered: true) }
                return await handleGlobal(call, discovery: discovery, pending: pending, options: options,
                                          modelRuntime: modelRuntime, sessionId: sessionId, state: state, limit: limit,
                                          clientIdentityProvider: context?.clientIdentityProvider)
            }
        })
    let unfinishedTools = context == nil ? [] : result.unfinishedCalls.filter {
        $0.target == .tool && (byName[$0.name] != nil || $0.pendingNamespace != nil)
    }
    let final = await state.complete(rejected: result.rejectedCalls, unfinished: unfinishedTools)
    if result.usedWatchdog {
        // The thread can still try calls. Keep their records for a limited time only.
        Task { [state] in
            try? await Task.sleep(for: options.lateCallWindow)
            withExtendedLifetime(state) {}
        }
    }
    if result.execution.failure == nil,
       !result.storeWrites.set.isEmpty || !result.storeWrites.delete.isEmpty {
        options.appendEntry?(CODEMODE_STORE_ENTRY_TYPE, CodemodeStoreEntryData(
            set: result.storeWrites.set, delete: result.storeWrites.delete))
    }
    var execution = result.execution
    if result.usedWatchdog, var issue = execution.failure,
       issue.kind == .timeout || issue.kind == .aborted {
        issue.message += ". JavaScriptCore could not stop the sandbox thread; it may continue running"
        execution.failure = issue
    }
    let hasImage = execution.output.contains { if case .image = $0 { return true }; return false }
    let note = final.generatedImages > 0 && !hasImage
        ? "Note: models.generateImages() returned \(final.generatedImages) image\(final.generatedImages == 1 ? "" : "s") that the script did not show. Show each image block of result.output with image(block)." : nil
    return try formatCodemodeResultForExecution(execution, calls: final.calls,
                                wallTimeSeconds: Date().timeIntervalSince(started),
                                maxOutputTokens: parsed.options.maxOutputTokens ?? 10_000,
                                usage: final.usage, outputNote: note)
}
