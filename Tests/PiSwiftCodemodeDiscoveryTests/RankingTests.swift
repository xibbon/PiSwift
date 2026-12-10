import PiSwiftAI
@testable import PiSwiftCodemodeDiscovery
import Testing

@Suite struct RankingTests {
    private func doc(_ name: String, _ text: String, _ namespaceText: String = "") -> SearchDocument {
        SearchDocument(name: name, text: text, namespaceText: namespaceText)
    }

    private func rankDocuments(_ query: String, _ documents: [SearchDocument], _ limit: Int) -> [String] {
        Bm25Ranker().rank(query, documents: documents, limit: limit).map(\.name)
    }

    private var documents: [SearchDocument] {
        [
            doc("mcp__github__list_issues", "List issues in a repository. state open or closed"),
            doc("mcp__github__create_pull_request", "Open a pull request."),
            doc("mcp__linear__search_issues", "Search Linear issues by text."),
            doc("mcp__docs__search", "Search the documentation."),
        ]
    }

    @Test("splits camelCase and snake_case, drops stop words, and folds plurals")
    func asciiTokens() {
        #expect(tokenize("listIssues for the GitHub_repo") == ["list", "issue", "git", "hub", "repo"])
        #expect(tokenize("searches queries HTTPServer") == ["search", "query", "http", "server"])
        #expect(tokenize("repo.issues/search:queries") == ["repo", "issue", "search", "query"])
    }

    @Test("segments Unicode words in %s", arguments: [
        ("搜索仓库问题", ["搜索", "仓库", "问题"]),
        ("文書を検索", ["文書", "を", "検索"]),
        ("문서 검색", ["문서", "검색"]),
        ("ค้นหาเอกสาร", ["ค้นหา", "เอกสาร"]),
        ("Поиск документов", ["поиск", "документов"]),
        ("البحث عن الملفات", ["البحث", "عن", "الملفات"]),
        ("फ़ाइल खोजें", ["फ़ाइल", "खोजें"]),
        ("Éléments cafés", ["éléments", "cafés"]),
    ])
    func unicodeTokens(text: String, expected: [String]) {
        #expect(tokenize(text) == expected)
    }

    @Test("preserves non-ASCII words and splits mixed-language identifiers")
    func mixedIdentifiers() {
        #expect(tokenize("搜索GitHub_repoIssues résumé cafés") == ["搜索", "git", "hub", "repo", "issue", "résumé", "cafés"])
    }

    @Test("normalizes canonically equivalent Unicode text")
    func canonicalText() {
        #expect(tokenize("CAFÉ cafe\u{0301}") == ["café", "café"])
    }

    @Test("ignores whitespace, punctuation, and emoji")
    func punctuation() {
        #expect(tokenize(" \t，。!? 😀 ") == [])
    }

    @Test("ranks by term relevance and respects the limit")
    func relevanceAndLimit() {
        #expect(rankDocuments("issue", documents, 8) == ["mcp__linear__search_issues", "mcp__github__list_issues"])
        #expect(rankDocuments("pull requests", documents, 8).first == "mcp__github__create_pull_request")
        #expect(rankDocuments("search", documents, 1).count == 1)
        #expect(rankDocuments("closed", documents, 8) == ["mcp__github__list_issues"])
    }

    @Test("matches Unicode queries against %s", arguments: [
        ("搜索仓库问题", "问题"),
        ("文書を検索", "検索"),
        ("문서 검색", "검색"),
        ("ค้นหาเอกสาร", "เอกสาร"),
        ("Поиск документов", "документов"),
        ("البحث عن الملفات", "الملفات"),
        ("फ़ाइल खोजें", "खोजें"),
        ("Rechercher un café", "cafe\u{0301}"),
    ])
    func localizedQuery(text: String, query: String) {
        #expect(rankDocuments(query, documents + [doc("localized", text)], 8) == ["localized"])
    }

    @Test("returns nothing for unknown or empty queries")
    func emptyMatches() {
        #expect(rankDocuments("kubernetes", documents, 8) == [])
        #expect(rankDocuments("the", documents, 8) == [])
        #expect(rankDocuments("未知", documents, 8) == [])
    }

    @Test("searches the namespace text")
    func namespaceText() {
        let namespaced = [doc("mcp__x__run", "Run it.", "mcp__x Kubernetes cluster tools")]
        #expect(rankDocuments("kubernetes", namespaced, 8) == ["mcp__x__run"])
    }

    @Test("ranks a tool first when the query is its name")
    func exactName() {
        let named = [
            doc("mcp__app__queue_read", "Read a queued message of this thread."),
            doc(
                "mcp__dev-app__thread_read",
                "Read durable state and a paginated timeline from any thread. The default view returns user messages, assistant messages and plans. Continue with afterPosition until hasMore is false."
            ),
        ]
        for query in ["thread_read", "dev_app__thread_read", "mcp__dev-app__thread_read", "Thread_Read"] {
            #expect(rankDocuments(query, named, 1) == ["mcp__dev-app__thread_read"])
        }
        // Partial names still rank by BM25.
        #expect(rankDocuments("read", named, 1) == ["mcp__app__queue_read"])
    }

    @Test("ranks a name match above mentions in descriptions")
    func nameWeight() {
        let ci = [
            doc("mcp__ci__status", "Deploy status: last deploy, deploy log, deploy errors."),
            doc(
                "mcp__ci__deploy_release",
                "Start a release of the current branch to an environment, run the migrations, switch traffic over, and wait until the new version is live and healthy."
            ),
        ]
        #expect(rankDocuments("deploy", ci, 1) == ["mcp__ci__deploy_release"])
    }

    @Test("ranks a tool first when the query contains its whole name")
    func wholeName() {
        let peekaboo = "mcp__peekaboo Peekaboo controls macOS apps by app name."
        let named = [
            doc("mcp__peekaboo__see", "Capture the app window of the peekaboo app and describe the app.", peekaboo),
            doc("mcp__peekaboo__menu", "Click a menu item of an app.", peekaboo),
            doc(
                "mcp__peekaboo__app",
                "Launch, quit, relaunch, focus, hide, or switch applications. Targets an application by name, bundle identifier, or process ID, and can wait until it is ready.",
                peekaboo
            ),
            doc("mcp__app__queue_read", "Read a queued message of this thread."),
            doc(
                "mcp__dev-app__thread_read",
                "Read durable state and a paginated timeline from any thread. The default view returns user messages, assistant messages and plans."
            ),
        ]
        #expect(rankDocuments("peekaboo app", named, 1) == ["mcp__peekaboo__app"])
        #expect(rankDocuments("open the peekaboo app tool", named, 1) == ["mcp__peekaboo__app"])
        #expect(rankDocuments("read thread_read state", named, 1) == ["mcp__dev-app__thread_read"])
        // Without the whole name, mentions in descriptions decide.
        #expect(rankDocuments("describe window", named, 1) == ["mcp__peekaboo__see"])
    }

    @Test("ranks a tool matching more query terms first, whatever the scores")
    func termCoverage() {
        let peekaboo = [
            doc("mcp__peekaboo__app", "Launch, quit, focus, or switch applications by name or bundle identifier."),
            doc("mcp__peekaboo__see", "Capture the app window and describe the UI elements of the app."),
            doc("mcp__peekaboo__window", "Move, resize, or close a window of an app."),
            doc("mcp__peekaboo__image", "Take a screenshot of the screen, an app, or a window."),
        ]
        // `window` and `app` are whole names, but each covers one of the two terms.
        #expect(rankDocuments("screenshot window", peekaboo, 1) == ["mcp__peekaboo__image"])
        #expect(rankDocuments("describe app", peekaboo, 1) == ["mcp__peekaboo__see"])
        // An exact name still ranks first.
        #expect(rankDocuments("window", peekaboo, 1) == ["mcp__peekaboo__window"])
    }

    private func searchText(_ input: String) throws -> String {
        let schema = try OrderedJSON.parse(input)
        return toolSearchText(DiscoveryTool(name: "inspect", description: "Inspect records", inputSchema: schema))
    }

    @Test("reads names and descriptions behind local references")
    func referencedParameters() throws {
        let text = try searchText("""
        {
            "type": "object",
            "properties": { "options": { "$ref": "#/$defs/options" } },
            "$defs": { "options": { "type": "object", "properties": {
                "mode": { "type": "string", "description": "reconciliation" }
            } } }
        }
        """)
        #expect(text == "Inspect records options mode reconciliation")
    }

    @Test("follows escaped pointer segments")
    func escapedReferences() throws {
        let text = try searchText("""
        {
            "type": "object",
            "properties": { "range": { "$ref": "#/$defs/date~1range" } },
            "$defs": { "date/range": { "description": "fiscal period" } }
        }
        """)
        #expect(text == "Inspect records range fiscal period")
    }

    @Test("reads recursive and shared definitions once")
    func sharedReferences() throws {
        let text = try searchText("""
        {
            "type": "object",
            "properties": {
                "root": { "$ref": "#/$defs/node" },
                "other": { "$ref": "#/$defs/node" },
                "self": { "$ref": "#" }
            },
            "$defs": { "node": {
                "description": "tree node",
                "properties": { "children": { "type": "array", "items": { "$ref": "#/$defs/node" } } }
            } }
        }
        """)
        #expect(text == "Inspect records root tree node children other self")
    }

    @Test("leaves out unreferenced definitions and remote or missing references")
    func unresolvedReferences() throws {
        let text = try searchText("""
        {
            "type": "object",
            "properties": {
                "remote": { "$ref": "https://example.com/schema.json#/$defs/x" },
                "missing": { "$ref": "#/$defs/missing" },
                "malformed": { "$ref": "#/$defs/%E0%A4%A" }
            },
            "$defs": { "unused": { "description": "reconciliation" } }
        }
        """)
        #expect(text == "Inspect records remote missing malformed")
    }
}
