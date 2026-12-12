import Foundation
import PiSwiftAI
import PiSwiftAgent
@testable import PiSwiftCodingAgent
import Testing

private let ultraRouteURL = "https://cc1b-route.invalid/v1beta"
private let ultraRouteRequests = LockedState<[URLRequest]>([])

private final class UltraRouteProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "cc1b-route.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        ultraRouteRequests.withLock { $0.append(request) }
        let body = """
        data: {"event_type":"step.start","index":0,"step":{"type":"model_output"}}

        data: {"event_type":"step.delta","index":0,"delta":{"type":"text","text":"Test summary"}}

        data: {"event_type":"step.stop","index":0}

        data: {"event_type":"interaction.completed","interaction":{"status":"completed"}}

        """
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private struct UltraRouteFixture {
    let directory: URL
    let auth: AuthStorage
    let registry: ModelRegistry
    let model: Model
    let settings: SettingsManager

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let agents = directory.appendingPathComponent("agents")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        try "---\nname: worker\ndescription: test\n---\nTest worker.\n".write(
            to: agents.appendingPathComponent("worker.md"), atomically: true, encoding: .utf8)
        let json = """
        {"providers":{"google-ai-ultra":{"baseUrl":"\(ultraRouteURL)",
        "modelOverrides":{"gemini-4-hydrogen":{"promptCache":{"short":11}}}},
        "github-copilot":{"baseUrl":"https://example.invalid"}}}
        """
        try Data(json.utf8).write(to: directory.appendingPathComponent("models.json"))
        auth = .inMemory()
        auth.setGoogleAIUltraClient(.init(clientId: "test-client.apps.googleusercontent.com", clientSecret: "test-secret"))
        auth.set("google-ai-ultra", credential: Self.credential("test-plan-access"))
        let registry = ModelRegistry(auth, directory.path, modelsStore: InMemoryCodingAgentModelsStore(), networkEnabled: false)
        self.registry = registry
        let model = try #require(registry.find("google-ai-ultra", "gemini-4-hydrogen"))
        self.model = model
        try #require(model.baseUrl == ultraRouteURL)
        var values = Settings()
        values.cacheWarming = .off
        values.compaction = CompactionSettingsOverrides(keepRecentTokens: 1)
        settings = .inMemory(values)
    }

    static func credential(_ access: String) -> AuthCredential {
        .oauth(OAuthCredential(access: access, refresh: "test-refresh",
                               expires: Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000))
    }

    func session(hooks: [HookDefinition] = []) async throws -> AgentSession {
        try await createAgentSession(CreateAgentSessionOptions(
            cwd: directory.path, agentDir: directory.path, authStorage: auth, modelRegistry: registry,
            model: model, offline: true, noTools: .all, resourceLoader: TestResourceLoader(), hooks: hooks,
            noExtensions: true, sessionManager: .inMemory(), settingsManager: settings)).session
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

private func ultraRequestBody(_ request: URLRequest) -> String {
    if let data = request.httpBody { return String(decoding: data, as: UTF8.self) }
    guard let stream = request.httpBodyStream else { return "" }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        data.append(buffer, count: count)
    }
    return String(decoding: data, as: UTF8.self)
}

private func observeUltraRoute(_ operation: () async throws -> Void) async throws {
    ultraRouteRequests.withLock { $0.removeAll() }
    try #require(URLProtocol.registerClass(UltraRouteProtocol.self))
    defer { URLProtocol.unregisterClass(UltraRouteProtocol.self) }
    try await operation()
}

private func checkUltraRequests(access: String = "test-plan-access", sourceLocation: SourceLocation = #_sourceLocation) throws {
    let requests = ultraRouteRequests.withLock { requests in
        defer { requests.removeAll() }
        return requests
    }
    try #require(!requests.isEmpty, sourceLocation: sourceLocation)
    for request in requests {
        #expect(request.url?.absoluteString == ultraRouteURL + "/interactions:createPerUserQuota", sourceLocation: sourceLocation)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(access)", sourceLocation: sourceLocation)
        #expect(request.value(forHTTPHeaderField: "DPoP") == nil, sourceLocation: sourceLocation)
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == nil, sourceLocation: sourceLocation)
    }
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct GoogleAIUltraRouteTests {
    @Test func registryStreamsUseOnlyBearerAuth() async throws {
        try await observeUltraRoute {
            let f = try UltraRouteFixture()
            defer { f.remove() }
            let context = Context(messages: [.user(UserMessage(content: .text("hello")))])
            let full = await f.registry.stream(model: f.model, context: context).result()
            #expect(full.stopReason == .stop)
            try checkUltraRequests()
            let simple = await f.registry.streamSimple(model: f.model, context: context).result()
            #expect(simple.stopReason == .stop)
            try checkUltraRequests()
        }
    }

    @Test func sdkPromptCompactionAndBranchSummaryUseOnlyBearerAuth() async throws {
        try await observeUltraRoute {
            let f = try UltraRouteFixture()
            defer { f.remove() }
            let session = try await f.session()
            defer { session.dispose() }
            try await session.prompt("First user message")
            try checkUltraRequests()
            let target = try #require(session.sessionManager.getBranch().first { entry in
                if case .message(let message) = entry { return message.message.role == "user" }
                return false
            })
            try await session.prompt("Second user message")
            try checkUltraRequests()
            _ = try await session.compact()
            try checkUltraRequests()
            let result = try await session.navigateTreeChecked(target.id, summarize: true)
            #expect(result.summaryEntry?.summary == "Test summary")
            try checkUltraRequests()
        }
    }

    @Test func subagentAcceptsPlanCredential() async throws {
        try await observeUltraRoute {
            let f = try UltraRouteFixture()
            defer { f.remove() }
            let context = SubagentToolContext()
            context.update(SubagentToolDependencies(cwd: f.directory.path, agentDir: f.directory.path,
                modelRegistry: f.registry, settingsManager: f.settings, defaultModel: f.model, defaultThinkingLevel: .off))
            let result = try await createSubagentTool(context).execute("call",
                ["agent": AnyCodable("worker"), "task": AnyCodable("reply")], nil, nil)
            #expect(result.content.contains { block in
                if case .text(let content) = block { return content.text.contains("Test summary") }
                return false
            })
            // v1.9.1 W6: the child prompt names the child's model.
            let bodies = ultraRouteRequests.withLock { $0 }.map(ultraRequestBody)
            let expected = f.model.name == f.model.id
                ? "You are powered by the model \(f.model.id) (provider: \(f.model.provider))."
                : "You are powered by the model \(f.model.name) (id: \(f.model.id), provider: \(f.model.provider))."
            #expect(!bodies.isEmpty && bodies.allSatisfy { $0.contains(expected) })
            try checkUltraRequests()
        }
    }

    @Test(arguments: [nil, "Bearer static-header", "Bearer test-plan-access"] as [String?])
    func staticHeaderOverrideReplacesCredentialHeader(replacement: String?) async throws {
        let f = try UltraRouteFixture()
        defer { f.remove() }
        f.registry.registerProvider(HookProviderConfig(provider: f.model.provider, api: f.model.api,
            baseUrl: f.model.baseUrl, headers: ["aUtHoRiZaTiOn": replacement],
            models: [HookProviderModel(id: f.model.id)]), sourceId: "test-headers")

        let auth = await f.registry.getApiKeyAndHeaders(f.model)
        #expect(auth.ok && auth.hasResolvedAuth && auth.apiKey == nil)
        #expect(providerHeaderValue(auth.headers, name: "Authorization") == replacement)
        #expect(!auth.canAuthenticateRequest)
    }

    @Test(.enabled(if: getEnvApiKey(provider: "github-copilot") == nil))
    func staticHeadersLetSummaryRequestsStart() async throws {
        try await observeUltraRoute {
            let f = try UltraRouteFixture()
            defer { f.remove() }
            let session = try await f.session()
            defer { session.dispose() }
            try await session.prompt("First user message")
            try await session.prompt("Second user message")
            try checkUltraRequests()

            // Compaction and branch summaries accept any request header, as the tag does
            // (`apiKey || headers`). Only the subagent start uses the strict rule.
            let copilot = try #require(f.registry.find("github-copilot", "gpt-6.1-sol"))
            let auth = await f.registry.getApiKeyAndHeaders(copilot)
            #expect(auth.ok && auth.apiKey == nil)
            #expect(providerHeadersToRecord(auth.headers) != nil)
            #expect(auth.canStartSummaryRequest)
            #expect(!auth.canAuthenticateRequest)
            session.agent.model = copilot
            let started = LockedState(false)
            session.agent.streamFn = { _, _, _ in
                started.withLock { $0 = true }
                throw CancellationError()
            }
            do {
                _ = try await session.compact()
            } catch AgentSessionError.missingApiKey {
                Issue.record("Compaction must not stop on a missing key when the request has headers")
            } catch {}
            #expect(started.withLock { $0 })
        }
    }

    @Test(.enabled(if: getEnvApiKey(provider: "github-copilot") == nil))
    func copilotStaticHeadersDoNotSupplyCredentialsForSubagent() async throws {
        let f = try UltraRouteFixture()
        defer { f.remove() }
        let copilot = try #require(f.registry.find("github-copilot", "gpt-6.1-sol"))
        let context = SubagentToolContext()
        context.update(SubagentToolDependencies(cwd: f.directory.path, agentDir: f.directory.path,
            modelRegistry: f.registry, settingsManager: f.settings, defaultModel: copilot, defaultThinkingLevel: .off))
        let result = try await createSubagentTool(context).execute("call",
            ["agent": AnyCodable("worker"), "task": AnyCodable("reply")], nil, nil)
        #expect(result.content.contains { block in
            if case .text(let content) = block { return content.text.contains("No API key found for github-copilot.") }
            return false
        })
    }

    @Test func cacheReplayUsesCurrentPlanCredential() async throws {
        try await observeUltraRoute {
            let f = try UltraRouteFixture()
            defer { f.remove() }
            let session = try await f.session(hooks: [HookDefinition { api in
                api.on("cache_warming_decision") { (_: CacheWarmingDecisionEvent, _: HookContext) in
                    CacheWarmingDecisionEventResult(action: .warm)
                }
            }])
            defer { session.dispose() }
            f.settings.setCacheWarmingMode(.streaming)
            let resolved = await f.registry.resolveModelRequest(f.model)
            let opts = SimpleStreamOptions(sessionId: session.sessionManager.getSessionId(), headers: resolved.auth.headers)
            let context = normalizeContext(Context(messages: [.user(UserMessage(content: .text("warm")))]))
            _ = try await session.agent.streamFn(f.model, context, opts).result()
            try checkUltraRequests()
            f.auth.set("google-ai-ultra", credential: UltraRouteFixture.credential("new-plan-access"))
            let deadline = ContinuousClock.now + .seconds(5)
            while ultraRouteRequests.withLock({ $0.isEmpty }), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            await session.cacheWarmer?.cancel()
            try checkUltraRequests(access: "new-plan-access")
        }
    }
}
