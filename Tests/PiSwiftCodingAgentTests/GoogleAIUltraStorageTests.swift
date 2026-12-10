import Foundation
import Testing
@testable import PiSwiftAI
@testable import PiSwiftCodingAgent

private let desktopClient = GoogleAIUltraClient(clientId: "test-client.apps.googleusercontent.com", clientSecret: "test-secret")
private let account = OAuthProvider.googleAIUltra.rawValue

private func storedUltraAuth(_ store: AuthStorage, signal: CancellationToken? = nil) async -> StoredRequestAuth? {
    await store.getStoredAuth(account, requiring: .oauth, minimumOAuthValidityMs: nil, signal: signal,
                              includeFallback: false, env: nil)
}

private func storedEntries(_ url: URL) throws -> [String: [String: Any]] {
    try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [String: Any]])
}

private func tempAuthFile() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pi-ultra-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appendingPathComponent("auth.json")
}

private func configure(_ store: AuthStorage, send: @escaping @Sendable (URLRequest, CancellationToken?, Int) async throws -> OAuthNetworkResponse) {
    store.setGoogleAIUltraClient(desktopClient, makeProvider: { client in
        GoogleAIUltraProvider(token: GoogleAIUltraToken(client: client, send: send))
    })
}

@Test func ultraStoreLoginRequiresHostClient() async {
    let store = AuthStorage.inMemory()
    do {
        try await store.login(.googleAIUltra, callbacks: OAuthLoginCallbacks(
            onAuth: { _ in Issue.record("Unexpected browser request") },
            onPrompt: { _ in throw CancellationError() }
        ))
        Issue.record("Expected the missing-client error")
    } catch OAuthError.googleAIUltraClientRequired {
        #expect(!store.has(account))
    } catch {
        Issue.record("Unexpected login error")
    }
}

@Test func ultraTagCredentialSurvivesLoadAndFailedRefresh() async throws {
    let file = try tempAuthFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let fixture = try #require(Bundle.module.url(forResource: "google-ai-ultra-auth", withExtension: "json", subdirectory: "fixtures"))
    try FileManager.default.copyItem(at: fixture, to: file)
    let store = AuthStorage(file.path)
    guard case .oauth(let stored) = store.get(account) else {
        Issue.record("Missing tag-format credential")
        return
    }
    #expect(stored.type == "oauth")
    #expect(stored.dpopNonce == "fixture-nonce")
    #expect(stored.dpopKey?.count == 5)
    #expect(await storedUltraAuth(store) == nil)
    let count = LockedState(0)
    configure(store) { request, _, _ in
        count.withLock { $0 += 1 }
        let proof = try #require(request.value(forHTTPHeaderField: "DPoP"))
        let claims = try #require(oauthBase64UrlDecode(String(proof.split(separator: ".")[1])))
        let json = try #require(JSONSerialization.jsonObject(with: claims) as? [String: Any])
        #expect(json["nonce"] as? String == "fixture-nonce")
        return OAuthNetworkResponse(data: Data(#"{"error":"invalid_grant"}"#.utf8), status: 400)
    }
    #expect(await storedUltraAuth(store) == nil)
    #expect(count.withLock { $0 } == 1)
    #expect(try Data(contentsOf: file) == Data(contentsOf: fixture))
    var soon = stored
    soon.expires = Date().timeIntervalSince1970 * 1000 + 60_000
    store.set(account, credential: .oauth(soon))
    let beforeFailure = try Data(contentsOf: file)
    let resolution = await store.getStoredAuth(account, requiring: nil, minimumOAuthValidityMs: nil,
                                              signal: nil, includeFallback: false, env: nil)
    #expect(resolution == nil)
    #expect(try Data(contentsOf: file) == beforeFailure)
    store.setGoogleAIUltraClient(nil)
    #expect(await storedUltraAuth(store) == nil)
    #expect(count.withLock { $0 } == 2)
}

@Test func ultraInferenceAcceptsShortGrantAndExportChecksItsMinimum() async throws {
    let fixture = try #require(Bundle.module.url(forResource: "google-ai-ultra-auth", withExtension: "json", subdirectory: "fixtures"))
    let store = AuthStorage(storage: InMemoryAuthStorageBackend(try String(contentsOf: fixture, encoding: .utf8)))
    let requests = LockedState(0)
    configure(store) { _, _, _ in
        requests.withLock { $0 += 1 }
        return OAuthNetworkResponse(data: Data(#"{"access_token":"two-minute-token","expires_in":120}"#.utf8),
                                    status: 200)
    }
    let registry = ModelRegistry(store, modelsStore: InMemoryCodingAgentModelsStore(), networkEnabled: false)
    let model = try #require(registry.find(account, "gemini-4-hydrogen"))
    let auth = await registry.getApiKeyAndHeaders(model)
    #expect(auth.ok && auth.apiKey == nil)
    #expect(auth.canAuthenticateRequest)
    #expect(auth.headers == ["Authorization": "Bearer two-minute-token"])
    #expect(await registry.credential(for: model, type: .oauth, minimumOAuthValidityMs: 600_000) == nil)
    #expect(requests.withLock { $0 } == 2)
}

@Test(arguments: ["invalid_grant", "transport", "response", "unparsed", "cancelled"])
func ultraRegistryReportsSafeRefreshErrors(failure: String) async throws {
    let file = try tempAuthFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let fixture = try #require(Bundle.module.url(forResource: "google-ai-ultra-auth", withExtension: "json", subdirectory: "fixtures"))
    try FileManager.default.copyItem(at: fixture, to: file)
    let store = AuthStorage(file.path)
    guard case .oauth(let saved) = store.get(account) else {
        Issue.record("Missing OAuth credential")
        return
    }
    let refresh = try #require(saved.refresh)
    let scalar = try #require(saved.dpopKey?["d"]?.value as? String)
    configure(store) { request, _, _ in
        let proof = try #require(request.value(forHTTPHeaderField: "DPoP"))
        switch failure {
        case "invalid_grant":
            return OAuthNetworkResponse(data: Data(#"{"error":"invalid_grant"}"#.utf8), status: 400)
        case "transport":
            let message = "Network unavailable\n\(saved.access) \(refresh) \(scalar) \(desktopClient.clientSecret) \(proof)"
            throw URLError(.notConnectedToInternet, userInfo: [NSLocalizedDescriptionKey: message])
        case "response":
            let body = [
                "error": "server_error",
                "error_description": "Service unavailable. Reply token response-token. api_key=other-test-value",
                "access_token": "response-token",
            ]
            return OAuthNetworkResponse(data: try JSONSerialization.data(withJSONObject: body), status: 503)
        case "unparsed":
            return OAuthNetworkResponse(data: Data("unstructured-response-token".utf8), status: 503)
        default:
            throw OAuthError.cancelled
        }
    }
    let registry = ModelRegistry(store, modelsStore: InMemoryCodingAgentModelsStore(), networkEnabled: false)
    let model = try #require(registry.find(account, "gemini-4-hydrogen"))
    let auth = await registry.getApiKeyAndHeaders(model)
    #expect(!auth.ok && auth.apiKey == nil && auth.headers == nil)
    let message = try #require(auth.error)
    switch failure {
    case "invalid_grant":
        #expect(message.contains("Run /login"))
    case "transport":
        #expect(message == "Network unavailable [redacted] [redacted] [redacted] [redacted] [redacted]")
    case "response":
        #expect(message.contains("503 server_error Service unavailable"))
        #expect(!message.contains("response-token") && !message.contains("other-test-value"))
    case "unparsed":
        #expect(message.contains("503") && !message.contains("unstructured-response-token"))
    default:
        #expect(message == "Authentication cancelled")
    }
    #expect(try Data(contentsOf: file) == Data(contentsOf: fixture))
}

#if os(macOS)
import Darwin

@MainActor
private final class UltraStoreInteraction {
    var events: [String] = []
    var authURL: URLComponents?

    var callbacks: OAuthLoginCallbacks {
        OAuthLoginCallbacks(onAuth: { info in
            self.authURL = URLComponents(string: info.url)
            self.events.append("url")
        }, onPrompt: { prompt in
            self.events.append("prompt")
            #expect(prompt.placeholder == self.query("redirect_uri"))
            return try self.pastedURL()
        }, onProgress: { self.events.append($0) }, onInfo: { message, links in
            self.events.append("terms")
            #expect(message.contains("Google may log and review prompts and responses"))
            #expect(links.first?.label == "Unpaid Services terms")
            #expect(links.first?.url == "https://ai.google.dev/gemini-api/terms#unpaid-services")
        })
    }

    func query(_ name: String) -> String? {
        authURL?.queryItems?.first { $0.name == name }?.value
    }

    func pastedURL() throws -> String {
        let state = try #require(query("state"))
        let redirect = try #require(query("redirect_uri"))
        return "\(redirect)?code=test-code&state=\(state)"
    }
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
@MainActor func ultraStorePrefersManualCodeCallback(returnsCode: Bool) async {
    let store = AuthStorage.inMemory()
    let ui = UltraStoreInteraction()
    var callbacks = ui.callbacks
    callbacks.onManualCodeInput = {
        ui.events.append("manual")
        return try returnsCode ? ui.pastedURL() : nil
    }
    configure(store) { request, _, _ in
        #expect(returnsCode)
        #expect(request.httpBody.map { String(decoding: $0, as: UTF8.self) }?.contains("code=test-code") == true)
        return OAuthNetworkResponse(data: Data(#"{"error":"test_rejection"}"#.utf8), status: 400)
    }
    do {
        try await store.login(.googleAIUltra, callbacks: callbacks)
        Issue.record("Expected login to fail")
    } catch {
        if returnsCode {
            #expect(error.localizedDescription.contains("test_rejection"))
        } else {
            #expect((error as? URLError)?.code == .badURL)
        }
    }
    #expect(ui.events == (returnsCode ? ["url", "terms", "manual", "Finishing sign-in..."] : ["url", "terms", "manual"]))
    #expect(!store.has(account))
}

private let childAuthPath = "PI_TEST_ULTRA_REFRESH_PATH"
private final class UltraStoreTestBundle: NSObject {}

private func waitForMarker(_ marker: URL) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while !FileManager.default.fileExists(atPath: marker.path) {
        guard ContinuousClock.now < deadline else {
            throw OAuthError.refreshFailed("Timed out waiting for \(marker.lastPathComponent)")
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

/// Start the built Swift Testing runner directly. The child loads the expired credential
/// before the parent starts its refresh. Each process has its own store and token client.
private func startRefreshChild(_ file: URL) throws -> Process {
    let process = Process()
    let runner = URL(fileURLWithPath: CommandLine.arguments[0])
    let filter = ["--filter", "PiSwiftCodingAgentTests.ultraStoreRefreshChild", "--testing-library", "swift-testing"]
    process.executableURL = runner
    if runner.lastPathComponent == "swiftpm-testing-helper" {
        let bundle = try #require(Bundle(for: UltraStoreTestBundle.self).executableURL)
        process.arguments = ["--test-bundle-path", bundle.path] + filter
    } else {
        try #require(runner.path.contains(".xctest/Contents/MacOS/"))
        process.arguments = filter
    }
    process.environment = ProcessInfo.processInfo.environment.merging([childAuthPath: file.path]) { _, child in child }
    let log = file.deletingLastPathComponent().appendingPathComponent("child.log")
    try Data().write(to: log)
    let handle = try FileHandle(forWritingTo: log)
    defer { try? handle.close() }
    process.standardOutput = handle
    process.standardError = handle
    try process.run()
    return process
}

@Test(.enabled(if: ProcessInfo.processInfo.environment[childAuthPath] != nil), .timeLimit(.minutes(1)))
func ultraStoreRefreshChild() async throws {
    let path = try #require(ProcessInfo.processInfo.environment[childAuthPath])
    let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
    let store = AuthStorage(path)
    configure(store) { _, _, _ in
        Issue.record("The second process repeated the token request")
        throw OAuthError.refreshFailed("Duplicate token request")
    }
    guard case .oauth(let stale) = store.get(account) else {
        Issue.record("The child could not read the expired credential")
        return
    }
    #expect(stale.access == "first-access")
    try Data().write(to: directory.appendingPathComponent("child-ready"))
    try await waitForMarker(directory.appendingPathComponent("refresh-started"))
    // Verify that the parent holds the kernel lock across the token request.
    let fd = open(path, O_RDONLY)
    try #require(fd >= 0)
    let status = flock(fd, LOCK_EX | LOCK_NB)
    let lockError = errno
    close(fd)
    #expect(status == -1 && lockError == EWOULDBLOCK)
    try Data().write(to: directory.appendingPathComponent("child-contending"))
    let auth = try #require(await storedUltraAuth(store))
    #expect(auth.apiKey == nil && auth.headers == ["Authorization": "Bearer fresh-access"])
    guard case .oauth(let fresh) = store.get(account) else {
        Issue.record("The child could not read the committed credential")
        return
    }
    #expect(fresh.dpopNonce == "fresh-nonce")
    try Data().write(to: directory.appendingPathComponent("child-finished"))
}

@Test(.timeLimit(.minutes(1))) @MainActor func ultraStoreLoginRestartAndConcurrentRefresh() async throws {
    let file = try tempAuthFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AuthStorage(file.path)
    let ui = UltraStoreInteraction()
    configure(store) { request, _, _ in
        #expect(request.url?.absoluteString == "https://oauth2.googleapis.com/token")
        #expect(request.value(forHTTPHeaderField: "DPoP") != nil)
        let nonce = try #require(await ui.query("nonce"))
        let claims: [String: Any] = ["iss": "accounts.google.com", "aud": desktopClient.clientId,
                                     "nonce": nonce, "exp": Date().timeIntervalSince1970 + 300]
        let token = "e30." + base64UrlEncode(try JSONSerialization.data(withJSONObject: claims)) + ".unused"
        let body: [String: Any] = ["access_token": "first-access", "refresh_token": "first-refresh", "expires_in": 0,
                                   "id_token": token, "scope": GoogleAIUltraToken.quotaScope]
        return OAuthNetworkResponse(data: try JSONSerialization.data(withJSONObject: body), status: 200,
                                    headers: ["DPoP-Nonce": "exchange-only"])
    }
    try await store.login(.googleAIUltra, callbacks: ui.callbacks)
    #expect(ui.events == ["url", "terms", "prompt", "Finishing sign-in..."])
    let signedIn = try #require(storedEntries(file)[account])
    #expect(Set(signedIn.keys) == ["type", "access", "refresh", "expires", "dpopKey"])
    #expect(signedIn["type"] as? String == "oauth")
    let key = try #require(signedIn["dpopKey"] as? [String: String])
    #expect(Set(key.keys) == ["kty", "crv", "x", "y", "d"])
    store.set("google", credential: .apiKey(ApiKeyCredential(key: "ordinary-api-key")))
    let afterWrite = try storedEntries(file)
    #expect(afterWrite[account]?["dpopKey"] as? [String: String] == key)
    #expect(afterWrite["google"] as? [String: String] == ["type": "api_key", "key": "ordinary-api-key"])

    let restarted = AuthStorage(file.path)
    restarted.reload()
    guard case .oauth(let restored) = restarted.get(account) else {
        Issue.record("Missing Ultra credential after restart")
        return
    }
    #expect(restored.dpopKey?.compactMapValues { $0.value as? String } == key)
    let otherStore = AuthStorage(file.path)
    let requestCount = LockedState(0)
    let directory = file.deletingLastPathComponent()
    let child = try startRefreshChild(file)
    defer {
        if child.isRunning { _ = kill(child.processIdentifier, SIGKILL) }
        child.waitUntilExit()
    }
    try await waitForMarker(directory.appendingPathComponent("child-ready"))
    let callerSignal = CancellationToken()
    for reader in [restarted, otherStore] {
        configure(reader) { request, signal, _ in
            requestCount.withLock { $0 += 1 }
            #expect(request.url?.absoluteString == "https://oauth2.googleapis.com/token")
            #expect(request.value(forHTTPHeaderField: "DPoP") != nil)
            #expect(signal != nil && signal !== callerSignal)
            try Data().write(to: directory.appendingPathComponent("refresh-started"))
            try await waitForMarker(directory.appendingPathComponent("child-contending"))
            return OAuthNetworkResponse(data: Data(#"{"access_token":"fresh-access","expires_in":3600}"#.utf8),
                                        status: 200, headers: ["DPoP-Nonce": "fresh-nonce"])
        }
    }
    async let first = storedUltraAuth(restarted, signal: callerSignal)
    async let second = storedUltraAuth(restarted)
    async let third = storedUltraAuth(otherStore)
    let resolved = await [first, second, third]
    for result in resolved {
        let auth = try #require(result)
        #expect(auth.apiKey == nil && auth.headers == ["Authorization": "Bearer fresh-access"])
    }
    #expect(requestCount.withLock { $0 } == 1)
    try await waitForMarker(directory.appendingPathComponent("child-finished"))
    child.waitUntilExit()
    let childLog = try String(contentsOf: directory.appendingPathComponent("child.log"), encoding: .utf8)
    #expect(child.terminationReason == .exit && child.terminationStatus == 0, "\(childLog)")
    #expect(await restarted.getApiKey(account) == nil)
    restarted.set("google", credential: .apiKey(ApiKeyCredential(key: "second-key")))
    let fresh = try #require(storedEntries(file)[account])
    #expect(fresh["dpopNonce"] as? String == "fresh-nonce")
    #expect(fresh["dpopKey"] as? [String: String] == key)
    #expect(fresh["access"] as? String == "fresh-access")
}
#else
@Test func configuredUltraLoginRequiresDesktop() async {
    let store = AuthStorage.inMemory()
    store.setGoogleAIUltraClient(desktopClient)
    do {
        try await store.login(.googleAIUltra, callbacks: OAuthLoginCallbacks(
            onAuth: { _ in Issue.record("Unexpected browser request") },
            onPrompt: { _ in throw CancellationError() }
        ))
        Issue.record("Expected a Desktop login error")
    } catch OAuthError.unsupportedPlatform {
    } catch {
        Issue.record("Unexpected login error")
    }
}
#endif
