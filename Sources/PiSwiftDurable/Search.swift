import PiSwiftCodemodeDiscovery

/// A named document for tool discovery.
public struct SearchDocument: Sendable, Equatable {
    public let name: String
    public let text: String
    /// Name, description, and instructions of its namespace.
    public let namespaceText: String
    public init(name: String, text: String, namespaceText: String = "") {
        self.name = name; self.text = text; self.namespaceText = namespaceText
    }
}

/// Segment Unicode words and split ASCII identifier boundaries.
public func tokenize(_ text: String) -> [String] {
    PiSwiftCodemodeDiscovery.tokenize(text)
}

/// Returns ranked matching names. Exact names and term coverage take priority.
public func rankDocuments(_ query: String, documents: [SearchDocument], limit: Int) -> [String] {
    let shared = documents.map {
        PiSwiftCodemodeDiscovery.SearchDocument(name: $0.name, text: $0.text, namespaceText: $0.namespaceText)
    }
    return PiSwiftCodemodeDiscovery.Bm25Ranker().rank(query, documents: shared, limit: limit).map(\.name)
}
