import Foundation
import Testing
@testable import PiSwiftAI

@Test func copilotCatalogSelectsOnlyAccountPolicies() throws {
    let ids = getModels(provider: .githubCopilot).map(\.id).sorted()
    #expect(ids.count >= 3)
    let catalog = try parseGitHubCopilotModelCatalog(["data": [
        ["id": ids[0], "model_picker_enabled": true, "policy": ["state": "enabled"]],
        ["id": ids[1], "model_picker_enabled": true, "policy": ["state": "unconfigured"]],
        ["id": "remote-only", "model_picker_enabled": true, "policy": ["state": "unconfigured"]],
        ["id": ids[2], "model_picker_enabled": true, "policy": ["state": "unconfigured"], "capabilities": ["supports": ["tool_calls": false]]],
        ["id": "disabled", "model_picker_enabled": true, "policy": ["state": "disabled"]],
    ]], allowPolicyFallback: true)
    #expect(catalog.availableModelIds == [ids[0], ids[1], "remote-only"])
    #expect(catalog.policyModelIds == [ids[1]])
}

@Test(arguments: [true, false])
func copilotCatalogFallbackIsIndividualOnly(_ individual: Bool) throws {
    let known = try #require(getModels(provider: .githubCopilot).first?.id)
    let catalog = try parseGitHubCopilotModelCatalog(["data": [
        ["id": "enabled", "model_picker_enabled": false, "policy": ["state": "enabled"]],
        ["id": known, "model_picker_enabled": false, "policy": ["state": "unconfigured"]],
    ]], allowPolicyFallback: individual)
    #expect(catalog.availableModelIds == (individual ? ["enabled"] : []))
    #expect(catalog.policyModelIds == (individual ? [known] : []))
}

@Suite(.serialized, .timeLimit(.minutes(1))) struct CopilotOAuthCatalogV170Tests {
    // github-copilot-oauth.test.ts:180, with separate coverage for the login path.
    @Test(arguments: [false, true])
    func copilotOAuthRecordsDecisionModelsFromAccountCatalog(login: Bool) async throws {
        try await codexRequestLock.withLock {
            let token = "tid=test;exp=9999999999;proxy-ep=proxy.business.githubcopilot.com;"
            let urls = LockedState<[String]>([])
            MockURLProtocol.allowedHosts.withLock { $0 = ["github.com", "api.github.com", "api.business.githubcopilot.com"] }
            MockURLProtocol.requestHandler.withLock { $0 = { request in
                guard let url = request.url else { throw URLError(.badURL) }
                urls.withLock { $0.append(url.absoluteString) }
                let body: String
                switch (url.host, url.path) {
                case ("github.com", "/login/device/code"):
                    #expect(login)
                    body = #"{"device_code":"device","user_code":"code","verification_uri":"https://github.com/login/device","interval":1,"expires_in":60}"#
                case ("github.com", "/login/oauth/access_token"):
                    #expect(login)
                    body = #"{"access_token":"refresh"}"#
                case ("api.github.com", "/copilot_internal/v2/token"):
                    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer refresh")
                    body = #"{"token":"\#(token)","expires_at":2000000000}"#
                case ("api.business.githubcopilot.com", "/models"):
                    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(token)")
                    body = """
                        {"data":[
                            {"id":"gpt-6-luna","model_picker_enabled":true,"capabilities":{"type":"chat","supports":{"tool_calls":true}}},
                            {"id":"gpt-6-luna-decisions","model_picker_enabled":false,"capabilities":{"type":"decisions","supports":{}}},
                            {"id":"disabled-decisions","model_picker_enabled":false,"policy":{"state":"disabled"},"capabilities":{"type":"decisions","supports":{}}}
                        ]}
                        """
                default:
                    throw URLError(.badURL)
                }
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            } }
            URLProtocol.registerClass(MockURLProtocol.self)
            defer {
                URLProtocol.unregisterClass(MockURLProtocol.self)
                MockURLProtocol.allowedHosts.withLock { $0 = [] }
                MockURLProtocol.requestHandler.withLock { $0 = nil }
            }

            let credentials: OAuthCredentials
            if login {
                credentials = try await loginGitHubCopilot(OAuthLoginCallbacks(onAuth: { _ in }, onPrompt: { _ in "" }))
            } else {
                credentials = try await refreshGitHubCopilotToken("refresh", enterpriseDomain: nil)
            }
            #expect(credentials.availableModelIds == ["gpt-6-luna"])
            #expect(credentials.availableClassifierModelIds == ["gpt-6-luna-decisions"])
            let loginURLs = login ? ["https://github.com/login/device/code", "https://github.com/login/oauth/access_token"] : []
            #expect(urls.withLock { $0 } == loginURLs + [
                "https://api.github.com/copilot_internal/v2/token", "https://api.business.githubcopilot.com/models"
            ])
        }
    }
}

@Test func copilotOAuthCredentialsDecodeOldAndNewCatalogs() throws {
    let old = Data(#"{"refresh":"r","access":"a","expires":1234,"availableModelIds":["gpt-6-luna"]}"#.utf8)
    var credentials = try JSONDecoder().decode(OAuthCredentials.self, from: old)
    #expect(credentials.availableModelIds == ["gpt-6-luna"])
    #expect(credentials.availableClassifierModelIds == nil)
    credentials.availableClassifierModelIds = ["gpt-6-luna-decisions"]
    let current = try JSONEncoder().encode(credentials)
    let json = try #require(JSONSerialization.jsonObject(with: current) as? [String: Any])
    #expect(json["availableClassifierModelIds"] as? [String] == ["gpt-6-luna-decisions"])
    #expect(try JSONDecoder().decode(OAuthCredentials.self, from: current).availableClassifierModelIds == ["gpt-6-luna-decisions"])
}

private actor CopilotRetryState {
    var attempts = 0
    var delays: [Double] = []
    var timeouts: [Int] = []
    var modelIds: [String] = []
    func response(timeout: Int, successAfter: Int, retryAfter: String? = nil, status: Int = 429) -> OAuthNetworkResponse {
        attempts += 1
        timeouts.append(timeout)
        return OAuthNetworkResponse(data: Data(), status: attempts >= successAfter ? 200 : status,
            headers: retryAfter.map { ["Retry-After": $0] } ?? [:])
    }
    func sleep(_ delay: Double) { delays.append(delay) }
    func enable(_ id: String, throwsOn: String? = nil, failsOn: String? = nil) throws -> Bool {
        modelIds.append(id)
        if id == throwsOn { throw OAuthError.refreshFailed("429") }
        return id != failsOn
    }
}

@Test(.timeLimit(.minutes(1))) func copilotRefreshDoesNotRetryCatalogThrottle() async throws {
    let state = CopilotRetryState()
    let response = try await copilotRateLimitRetry(signal: nil, maxRetries: 0, maxElapsedMs: 0,
        sleep: { delay, _ in await state.sleep(delay) },
        request: { await state.response(timeout: $0, successAfter: 99, retryAfter: "0") })
    #expect(response.status == 429)
    #expect(await state.attempts == 1)
    #expect(await state.delays == [])
    #expect(await state.timeouts == [5000])
}

@Test(.timeLimit(.minutes(1))) func copilotPolicyRetriesAfterServerDelay() async throws {
    let state = CopilotRetryState()
    let response = try await copilotRateLimitRetry(signal: nil, maxRetries: 2, maxElapsedMs: 5000,
        now: { 0 }, sleep: { delay, _ in await state.sleep(delay) },
        request: { await state.response(timeout: $0, successAfter: 2, retryAfter: "1") })
    #expect(response.status == 200)
    #expect(await state.attempts == 2)
    #expect(await state.delays == [1000])
}

@Test(.timeLimit(.minutes(1))) func copilotStopsWhenRetryExceedsBudget() async throws {
    let state = CopilotRetryState()
    let response = try await copilotRateLimitRetry(signal: nil, maxRetries: 2, maxElapsedMs: 5000,
        now: { 0 }, sleep: { delay, _ in await state.sleep(delay) },
        request: { await state.response(timeout: $0, successAfter: 99, retryAfter: "5") })
    #expect(response.status == 429)
    #expect(await state.attempts == 1)
    #expect(await state.delays == [])
}

@Test(.timeLimit(.minutes(1))) func copilotLimitsRetriesAndUsesExponentialDelay() async throws {
    let state = CopilotRetryState()
    let response = try await copilotRateLimitRetry(signal: nil, maxRetries: 2, maxElapsedMs: 5000,
        now: { 0 }, sleep: { delay, _ in await state.sleep(delay) },
        request: { await state.response(timeout: $0, successAfter: 99) })
    #expect(response.status == 429)
    #expect(await state.attempts == 3)
    #expect(await state.delays == [500, 1000])
}

@Test(.timeLimit(.minutes(1))) func copilotDoesNotRetryOtherStatuses() async throws {
    let state = CopilotRetryState()
    let response = try await copilotRateLimitRetry(signal: nil, maxRetries: 2, maxElapsedMs: 5000,
        request: { await state.response(timeout: $0, successAfter: 99, status: 500) })
    #expect(response.status == 500)
    #expect(await state.attempts == 1)
}

@Test(.timeLimit(.minutes(1))) func copilotPolicyBatchIsSequentialAndStopsOnRateLimit() async throws {
    let state = CopilotRetryState()
    let enabled = try await enableGitHubCopilotModels(["one", "two", "three", "four"], signal: nil) {
        try await state.enable($0, throwsOn: "three", failsOn: "one")
    }
    #expect(enabled == ["two"])
    #expect(await state.modelIds == ["one", "two", "three"])
}

@Test func copilotRetryDelayParsesSecondsDatesAndInvalidValues() {
    #expect(copilotRetryDelayMs(retryAfter: "1.5", retry: 0, now: 0) == 1500)
    #expect(copilotRetryDelayMs(retryAfter: "-5", retry: 0, now: 0) == 0)
    #expect(copilotRetryDelayMs(retryAfter: "1 trailing", retry: 0, now: 0) == 1000)
    #expect(copilotRetryDelayMs(retryAfter: "Thu, 01 Jan 1970 00:00:02 GMT", retry: 0, now: 0) == 2000)
    #expect(copilotRetryDelayMs(retryAfter: "invalid", retry: 0, now: 0) == nil)
    #expect(copilotRetryDelayMs(retryAfter: "Infinity", retry: 0, now: 0) == nil)
}

@Test(.timeLimit(.minutes(1))) func copilotRetryPropagatesCancellation() async {
    let signal = CancellationToken()
    signal.cancel()
    await #expect(throws: OAuthError.self) {
        _ = try await copilotRateLimitRetry(signal: signal, maxRetries: 2, maxElapsedMs: 5000,
            request: { _ in Issue.record("Request must not run"); return OAuthNetworkResponse(data: Data(), status: 200) })
    }
}
