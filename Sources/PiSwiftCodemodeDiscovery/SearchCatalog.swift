/// Rank callable tools. A scoped search uses only tool names, descriptions, and input schemas.
public func searchCatalog(_ catalog: DiscoveryCatalog, query: String, limit: Int,
                          within: [DiscoveryNamespace]? = nil) -> [DiscoveryTool] {
    let namespaces = Dictionary(catalog.namespaces.map { (Array($0.name.utf8), $0) }, uniquingKeysWith: { _, last in last })
    let selected = within.map { Set($0.map { Array($0.name.utf8) }) }
    let pool = catalog.tools.filter { tool in
        guard let selected else { return true }
        return tool.namespace.map { selected.contains(Array($0.utf8)) } == true
    }
    let documents = pool.map { tool in
        let namespace = within == nil ? tool.namespace.flatMap { namespaces[Array($0.utf8)] } : nil
        let metadata = namespace.map { [$0.name, $0.description ?? "", $0.instructions ?? ""].joined(separator: " ") }
        return SearchDocument(name: tool.name, text: toolSearchText(tool), namespaceText: metadata ?? "")
    }
    // A repeated tool name refers to the first tool with that name in this pool.
    let tools = Dictionary(pool.map { (Array($0.name.utf8), $0) }, uniquingKeysWith: { first, _ in first })
    return Bm25Ranker().rank(query, documents: documents, limit: limit).compactMap { tools[Array($0.name.utf8)] }
}
