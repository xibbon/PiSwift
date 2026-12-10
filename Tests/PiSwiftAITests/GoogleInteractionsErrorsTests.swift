import Foundation
import Testing
@testable import PiSwiftAI

private let allowanceMessage = "You've reached your monthly Google AI Ultra allowance in third-party apps. Switch to a Gemini API key (https://aistudio.google.com/apikey) or wait for it to reset."
private let allowanceBody = #"{"error":{"code":"too_many_requests","message":"\#(allowanceMessage)"}}"#
private let guide = "Learn more: https://ai.dev/connect"
private let quotaHint = "Use a Gemini API key until then. \(guide)"
private let zeroLimitBody = #"{"error":{"message":"Rate limit exceeded for model gemini-4-argon (limit: 0 tokens per day)"}}"#
private let plain429 = #"{"error":{"message":"Too many requests."}}"#

private func classify(_ status: Int, _ body: String, _ headers: [String: String] = [:], modelId: String = "gemini-4-hydrogen") -> GoogleInteractionsError {
    classifyGoogleInteractionsError(status: status, headers: headers, body: body, modelId: modelId)
}

private func quotaBody(_ id: String, _ value: String) -> String {
    #"{"error":{"message":"Resource exhausted.","details":[{"@type":"type.googleapis.com/google.rpc.QuotaFailure","violations":[{"quotaId":"\#(id)","quotaValue":"\#(value)"}]}]}}"#
}

@Suite struct GoogleInteractionsErrorsTests {
    @Test("keeps Google's allowance text, adding only the reset (for a Retry-After of 5 minutes or more) and the guide")
    func explainedAllowance() {
        #expect(classify(429, allowanceBody, ["retry-after": "1050000"]) ==
                GoogleInteractionsError(message: "429 \(allowanceMessage) Resets in 12d 3h. \(guide)", final: true))
        #expect(classify(429, allowanceBody, ["retry-after": "30"]) ==
                GoogleInteractionsError(message: "429 \(allowanceMessage) \(guide)", final: true))
        #expect(classify(429, allowanceBody, ["Retry-After": "300"]).message.contains("Resets in 5m."))
    }

    @Test("explains the allowance itself when Google's text does not: a quota violation, a sanitized text or a long Retry-After")
    func implicitAllowance() {
        let reached = "Monthly Google AI Ultra allowance reached"
        #expect(classify(429, quotaBody("GenerateTokensPer30DaysPerUser", "1000000")).message ==
                "429 Resource exhausted. \(reached). \(quotaHint)")
        let sanitized = #"{"error":{"message":"Rate limit exceeded (usage per month)"}}"#
        #expect(classify(429, sanitized).message.contains(reached))
        #expect(classify(429, plain429, ["retry-after": "19104"]) ==
                GoogleInteractionsError(message: "429 Too many requests. \(reached) (resets in 5h 19m). \(quotaHint)", final: true))
    }

    @Test("reports a limit of zero as a model the plan does not include")
    func zeroQuota() {
        let hint = "gemini-4-hydrogen is not available on the Google AI Ultra plan. Choose another model."
        #expect(classify(429, quotaBody("GenerateRequestsPerMinutePerUserPerModel", "0")) ==
                GoogleInteractionsError(message: "429 Resource exhausted. \(hint)", final: true))
        #expect(classify(429, zeroLimitBody) ==
                GoogleInteractionsError(message: "429 Rate limit exceeded for model gemini-4-argon (limit: 0 tokens per day) \(hint)", final: true))
        let upgrade = #"{"error":{"message":"Quota exceeded. Please upgrade your tier."}}"#
        #expect(classify(429, upgrade) ==
                GoogleInteractionsError(message: "429 Quota exceeded. Please upgrade your tier. \(hint)", final: true))
        #expect(!classify(429, upgrade, ["retry-after": ""]).final)
    }

    @Test("leaves a per-minute 429 to the shared retry rules")
    func perMinuteThrottle() {
        #expect(classify(429, plain429) == GoogleInteractionsError(message: "429 Too many requests.", final: false))
        #expect(!classify(429, plain429, ["retry-after": "30"]).final)
    }

    @Test("reports models outside the plan")
    func unsupportedModel() {
        let id = "gemini-4-argon"
        let hint = "\(id) is not available on the Google AI Ultra plan. Choose another model."
        for text in ["Model \(id) is not supported for per-user quota requests.", "Model \(id) isn't supported for this request."] {
            let body = #"{"error":{"message":"\#(text)","code":"invalid_request"}}"#
            #expect(classify(400, body, modelId: id) == GoogleInteractionsError(message: "400 \(text) \(hint)", final: false))
        }
    }

    @Test("asks to sign in again on 401 bodies sent as JSON arrays")
    func signInAgain() {
        let body = #"[{"error":{"code":401,"message":"Request had invalid authentication credentials.","status":"UNAUTHENTICATED"}}]"#
        #expect(classify(401, body).message == "401 Request had invalid authentication credentials. Run /login to sign in again.")
    }

    @Test("tells scope, disabled-service and plan errors apart")
    func authorizationErrors() {
        func info(_ reason: String) -> String {
            #"[{"error":{"code":403,"message":"Permission denied.","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"\#(reason)"}]}}]"#
        }
        #expect(classify(403, info("ACCESS_TOKEN_SCOPE_INSUFFICIENT")).message ==
                "403 Permission denied. Run /login to sign in again.")
        let scope = #"{"error":{"message":"Request had insufficient authentication scopes."}}"#
        #expect(classify(403, scope).message == "403 Request had insufficient authentication scopes. Run /login to sign in again.")
        #expect(classify(403, info("SERVICE_DISABLED")).message == "403 Permission denied. The Google AI Ultra plan is currently unavailable in Pi.")
        let hint = "Your Google account does not have an eligible Google AI Ultra plan. Upgrade at https://ai.dev/ultra, or use a Gemini API key."
        let denied = #"{"error":{"message":"Permission denied."}}"#
        #expect(classify(403, denied).message == "403 Permission denied. \(hint)")
        #expect(classify(402, denied).message == "402 Permission denied. \(hint)")
        #expect(classify(403, "OAuth client is not authorized").message ==
                "403 OAuth client is not authorized The Google AI Ultra plan is currently unavailable in Pi.")
    }

    @Test("reads the message from an SSE error frame")
    func sseError() {
        let body = """
        event: error
        data: {"error":{"message":"Function call is missing a thought_signature.","code":"invalid_request"},"event_type":"error"}

        """
        #expect(classify(400, body) == GoogleInteractionsError(message: "400 Function call is missing a thought_signature.", final: false))
        let crlf = "\u{FEFF}event: error\r\ndata: \u{FEFF}" + #"{"error":{"message":"First."}}"#
            + "\r\ndata: " + #"{"error":{"message":"Second."}}"# + "\r\n"
        #expect(classify(400, crlf) == GoogleInteractionsError(message: "400 First.", final: false))
    }

    @Test func preservesRawTextWhenTheErrorBodyHasNoStringMessage() {
        for body in ["broken JSON {", #"{"error":{"message":7}}"#, #"{"error":{"message":"bad"},}"#,
                     "event: error\ndata: malformed\ndata: {}"] {
            #expect(classify(500, " \(body)\n").message == "500 \(body)")
        }
        #expect(classify(500, "").message == "500")
    }

    @Test func firstAllowanceViolationTakesPrecedenceOverPerMinuteLimit() {
        let body = """
        {"error":{"message":"Resource exhausted.","details":[{"@type":"google.rpc.QuotaFailure","violations":[
        {"quotaId":"RequestsPerMinute","quotaValue":0},{"quotaId":"TokensPerWeek","quotaValue":5000}]}]}}
        """
        #expect(classify(429, body) == GoogleInteractionsError(
            message: "429 Resource exhausted. Monthly Google AI Ultra allowance reached. \(quotaHint)", final: true))
        let excluded = body.replacingOccurrences(of: "5000", with: "0")
        #expect(classify(429, excluded).message.contains("is not available on the Google AI Ultra plan"))
    }

    @Test(arguments: [408, 409, 500, 503])
    func retryableStatusReachesSharedRequestRetry(_ status: Int) async {
        let completion = #"data: {"event_type":"interaction.completed","interaction":{"status":"completed"}}"# + "\n\n"
        let (result, calls) = await run([response(status, "Try later", ["retry-after": "0"]), response(200, completion)])
        #expect(calls == 2)
        #expect(result.stopReason == .stop)
    }

    @Test func requestRetryReadsOverridesAfterClassification() async {
        let completion = #"data: {"event_type":"interaction.completed","interaction":{"status":"completed"}}"# + "\n\n"
        let (retried, attempts) = await run([
            response(400, "Try later", ["X-Should-Retry": "true", "retry-after": "0"]), response(200, completion),
        ])
        #expect(retried.stopReason == .stop)
        #expect(attempts == 2)
        let (blocked, calls) = await run([response(503, "Try later", ["x-should-retry": "false"])])
        #expect(blocked.errorMessage == "503 Try later")
        #expect(calls == 1)
        let finalText = "You've reached today's usage limit. Connection timed out."
        let (final, count) = await run([response(429, finalText, ["x-should-retry": "true"])])
        #expect(final.errorMessage == "429 \(finalText) \(guide)")
        #expect(count == 1)
    }

    @Test("does not retry the monthly allowance, at request or agent level")
    func finalAllowance() async {
        let error = response(429, allowanceBody)
        let (result, calls) = await run([error, error])
        #expect(calls == 1)
        #expect(result.stopReason == .error)
        #expect(result.errorMessage?.contains(allowanceMessage) == true)
        #expect(!isRetryableAssistantError(result))
        #expect(!isContextOverflow(result, contextWindow: 1000))
        let (implicit, _) = await run([response(429, quotaBody("QuotaPerDay", "23"))])
        #expect(implicit.errorMessage?.contains("Monthly Google AI Ultra allowance reached") == true)
        #expect(!isRetryableAssistantError(implicit))
    }

    @Test("does not retry a model the plan does not include, at request or agent level")
    func finalExclusion() async {
        let error = response(429, zeroLimitBody)
        let (result, calls) = await run([error, error])
        #expect(calls == 1)
        #expect(result.errorMessage?.contains("is not available on the Google AI Ultra plan") == true)
        #expect(!isRetryableAssistantError(result))
    }

    @Test("retries a per-minute 429 and then streams the answer")
    func retryThrottle() async {
        let events = [
            #"{"event_type":"step.start","index":0,"step":{"type":"model_output"}}"#,
            #"{"event_type":"step.delta","index":0,"delta":{"type":"text","text":"hello"}}"#,
            #"{"event_type":"step.stop","index":0}"#,
            #"{"event_type":"interaction.completed","interaction":{"id":"i1","status":"completed"}}"#,
        ]
        let sse = events.map { "data: \($0)\n\n" }.joined()
        let (result, calls) = await run([response(429, plain429, ["retry-after": "0"]), response(200, sse)])
        #expect(calls == 2)
        #expect(result.stopReason == .stop)
        #expect(result.content.count == 1)
        guard case .text(let text) = result.content.first else {
            Issue.record("Expected a text block")
            return
        }
        #expect(text.text == "hello")
        #expect(text.textSignature == nil)
    }
}

private func response(_ status: Int, _ text: String, _ headers: [String: String] = [:]) -> ProviderHTTPResponse {
    ProviderHTTPResponse(statusCode: status, headers: headers, body: Data(text.utf8))
}

private actor GoogleErrorResponses: ProviderHTTPClient {
    let responses: [ProviderHTTPResponse]
    private(set) var calls = 0

    init(_ responses: [ProviderHTTPResponse]) {
        self.responses = responses
    }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        let index = calls
        calls += 1
        guard responses.indices.contains(index) else { throw StreamError.invalidHTTPResponse }
        return responses[index]
    }
}

private func run(_ responses: [ProviderHTTPResponse]) async -> (AssistantMessage, Int) {
    let model = Model(
        id: "gemini-4-hydrogen", name: "Test", api: .googleInteractions, provider: "google-ai-ultra",
        baseUrl: "https://example.invalid/v1beta", reasoning: false, input: [.text],
        cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0), contextWindow: 1000, maxTokens: 100
    )
    let context = Context(messages: [.user(UserMessage(content: .text("hi")))])
    let client = GoogleErrorResponses(responses)
    let options = GoogleInteractionsOptions(httpClient: client, headers: ["Authorization": "Bearer token"], maxRetries: 2)
    let result = await streamGoogleInteractions(model: model, context: normalizeContext(context), options: options).result()
    return (result, await client.calls)
}
