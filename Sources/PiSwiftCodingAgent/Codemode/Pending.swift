import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodemodeDiscovery

/// A script keeps its original entries even if the extension replaces them.
struct ScriptPending: Sendable {
    let entries: [PendingNamespace]
    let timeout: Duration

    var names: [String] { entries.map(\.namespace.name) }
    var stillPending: [PendingNamespace] { entries.filter { $0.completion.result == nil } }

    func named(_ names: [String]) -> [PendingNamespace] {
        entries.filter { entry in names.contains { $0.utf8.elementsEqual(entry.namespace.name.utf8) } }
    }

    func toolsUnder(_ namespace: String, in context: CustomToolContext) -> [AgentTool] {
        let prefix = (namespace + "__").utf8
        return getCodemodeCallableTools(context.liveTools?() ?? context.tools).filter {
            $0.name.utf8.starts(with: prefix) ||
                context.mcpUnshortenedName?($0.name)?.utf8.starts(with: prefix) == true
        }
    }

    func resolve(_ name: String, tools: [AgentTool], in context: CustomToolContext) -> AgentTool? {
        if let tool = findToolNamed(tools, name: name, by: \.name) { return tool }
        guard let originalName = context.mcpUnshortenedName else { return nil }
        let originals = tools.compactMap { tool in originalName(tool.name).map { (name: $0, tool: tool) } }
        return findToolNamed(originals, name: name, by: \.name)?.tool
    }

    func unavailable(_ name: String, entry: PendingNamespace, tools: [AgentTool]) -> String {
        let namespace = entry.namespace.name
        let prefix = "Tool \"\(name)\" is not available: \(namespace)"
        switch entry.completion.result {
        case nil:
            return "\(prefix) is still connecting after a minute"
        case .failure(let error):
            let reason = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            return "\(prefix) failed to connect: \(reason)"
        case .success:
            guard !tools.isEmpty else { return "\(prefix) has no tools" }
            let listed = tools.prefix(10).map(\.name).joined(separator: ", ") + (tools.count > 10 ? ", ..." : "")
            return "\(prefix) has no such tool. Its tools: \(listed)"
        }
    }

    /// All named groups share one deadline. A timeout or rejection still permits
    /// a live lookup. Only cancellation stops the call here.
    func waitFor(_ wanted: [PendingNamespace], signal: CancellationToken) async throws {
        guard !wanted.isEmpty else { return }
        let id = UUID()
        let (events, observer) = AsyncStream<Void>.makeStream()
        let removeAbort = signal.onCancel { observer.finish() }
        let timer = Task {
            try await Task.sleep(for: timeout)
            observer.finish()
        }
        defer {
            timer.cancel()
            removeAbort()
            for entry in wanted { entry.completion.remove(id) }
            observer.finish()
        }
        for entry in wanted { entry.completion.observe(id, observer) }
        var iterator = events.makeAsyncIterator()
        for _ in wanted {
            if await iterator.next() == nil { break }
        }
        if signal.isCancelled { throw CancellationError() }
        try Task.checkCancellation()
    }
}
