import Foundation
import Testing
@testable import PiSwiftAI

private enum A18ObserverError: Error {
    case stopped
}

private struct A18RateLimitClient: ProviderHTTPClient {
    let requests: LockedState<Int>

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        requests.withLock { $0 += 1 }
        return ProviderHTTPResponse(
            statusCode: 429,
            headers: ["content-type": "application/json", "retry-after": "0", "x-request-id": "req-1"],
            body: Data(#"{"error":{"message":"rate limited","type":"rate_limit_error","code":429}}"#.utf8)
        )
    }
}

@Suite("Provider retry error responses v1.7.0")
struct A18ProviderRetryObserverTests {
    @Test(arguments: [
        Api.openAICompletions, .openAIResponses, .azureOpenAIResponses,
        .anthropicMessages, .googleGenerativeAI, .googleVertex,
    ])
    func adaptersReportEachFailedAttempt(_ api: Api) async throws {
        let requests = LockedState(0)
        let client = A18RateLimitClient(requests: requests)
        let observations = LockedState<[ResponseSnapshot]>([])
        let model = Model(
            id: "test-model", name: "Test Model", api: api, provider: "test",
            baseUrl: "https://example.invalid/openai/v1", reasoning: false, input: [.text],
            cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
            contextWindow: 1_000, maxTokens: 100
        )
        let context = Context(messages: [.user(UserMessage(content: .text("hi")))])
        let onResponse: ResponseHandler = { snapshot in
            observations.withLock { $0.append(snapshot) }
        }
        let result: AssistantMessage
        if api == .googleGenerativeAI {
            result = await streamGoogle(
                model: model, context: normalizeContext(context),
                options: GoogleOptions(apiKey: "test-key", httpClient: client,
                    onResponse: onResponse, maxRetries: 1)
            ).result()
        } else if api == .googleVertex {
            result = await streamGoogleVertex(
                model: model, context: normalizeContext(context),
                options: GoogleVertexOptions(apiKey: "test-key", httpClient: client,
                    project: "test-project", location: "us-central1",
                    onResponse: onResponse, maxRetries: 1)
            ).result()
        } else {
            let options = StreamOptions(apiKey: "test-key", httpClient: client,
                onResponse: onResponse, maxRetries: 1)
            result = try await stream(model: model, context: context, options: options).result()
        }
        #expect(result.stopReason == .error)
        #expect(requests.withLock { $0 } == 2)
        let snapshots = observations.withLock { $0 }
        #expect(snapshots.map(\.statusCode) == [429, 429])
        #expect(snapshots.allSatisfy { $0.headers["retry-after"] == "0" })
        #expect(snapshots.allSatisfy { $0.headers["x-request-id"] == "req-1" })
    }

    @Test func openRouterImagesReportsEachFailedAttempt() async {
        let requests = LockedState(0)
        let observations = LockedState<[ResponseSnapshot]>([])
        let model = getImageModel(provider: .openrouter, modelId: "google/gemini-3-pro-image-preview")
        let result = await generateImagesOpenRouter(
            model: model,
            context: ImagesContext(input: [.text(TextContent(text: "draw"))]),
            options: ImagesOptions(apiKey: "test-key", httpClient: A18RateLimitClient(requests: requests),
                onResponse: { snapshot in observations.withLock { $0.append(snapshot) } }, maxRetries: 1)
        )
        #expect(result.stopReason == .error)
        #expect(requests.withLock { $0 } == 2)
        let snapshots = observations.withLock { $0 }
        #expect(snapshots.map(\.statusCode) == [429, 429])
        #expect(snapshots.allSatisfy { $0.headers["retry-after"] == "0" })
        #expect(snapshots.allSatisfy { $0.headers["x-request-id"] == "req-1" })
    }

    @Test func reportsEachFailedHTTPAttemptBeforeRetry() async throws {
        let attempts = LockedState(0)
        let observations = LockedState<[ResponseSnapshot]>([])
        let result: String = try await retryProviderRequest(
            maxRetries: 2,
            onErrorResponse: { snapshot in observations.withLock { $0.append(snapshot) } }
        ) {
            let attempt = attempts.withLock { value -> Int in
                value += 1
                return value
            }
            switch attempt {
            case 1:
                throw StreamError.providerRequest(statusCode: 429,
                    headers: ["retry-after-ms": "0"], message: "first")
            case 2:
                throw StreamError.providerRequest(statusCode: 503,
                    headers: ["retry-after-ms": "0"], message: "second")
            default:
                return "ok"
            }
        }
        #expect(result == "ok")
        #expect(attempts.withLock { $0 } == 3)
        let snapshots = observations.withLock { $0 }
        #expect(snapshots.map(\.statusCode) == [429, 503])
        #expect(snapshots.map(\.headers) == [
            ["retry-after-ms": "0"], ["retry-after-ms": "0"],
        ])
    }

    @Test func reportsFinalNonRetryableFailure() async {
        let observations = LockedState<[ResponseSnapshot]>([])
        let attempts = LockedState(0)
        do {
            let _: String = try await retryProviderRequest(
                maxRetries: 2,
                onErrorResponse: { snapshot in observations.withLock { $0.append(snapshot) } }
            ) {
                attempts.withLock { $0 += 1 }
                throw StreamError.providerRequest(statusCode: 400,
                    headers: ["x-request-id": "req-1"], message: "bad request")
            }
            Issue.record("Expected the HTTP error")
        } catch {
            #expect(attempts.withLock { $0 } == 1)
            #expect(observations.withLock { $0.map(\.statusCode) } == [400])
            #expect(observations.withLock { $0.first?.headers["x-request-id"] } == "req-1")
        }
    }

    @Test func reportsFailureExcludedFromRetries() async {
        let observations = LockedState<[Int]>([])
        let attempts = LockedState(0)
        do {
            let _: String = try await retryProviderRequest(
                maxRetries: 2,
                noRetryStatuses: [504],
                onErrorResponse: { snapshot in observations.withLock { $0.append(snapshot.statusCode) } }
            ) {
                attempts.withLock { $0 += 1 }
                throw StreamError.providerRequest(statusCode: 504, headers: nil, message: "gateway")
            }
            Issue.record("Expected the HTTP error")
        } catch {
            #expect(attempts.withLock { $0 } == 1)
            #expect(observations.withLock { $0 } == [504])
        }
    }

    @Test func ignoresFailuresWithoutHTTPStatus() async {
        let observations = LockedState(0)
        do {
            let _: String = try await retryProviderRequest(
                onErrorResponse: { _ in observations.withLock { $0 += 1 } }
            ) {
                throw StreamError.providerRequest(statusCode: nil, headers: nil, message: "connection")
            }
            Issue.record("Expected the connection error")
        } catch {
            #expect(observations.withLock { $0 } == 0)
        }
    }

    @Test func callbackFailureStopsRetries() async {
        let attempts = LockedState(0)
        do {
            let _: String = try await retryProviderRequest(
                maxRetries: 2,
                onErrorResponse: { _ in throw A18ObserverError.stopped }
            ) {
                attempts.withLock { $0 += 1 }
                throw StreamError.providerRequest(statusCode: 429,
                    headers: ["retry-after-ms": "0"], message: "slow down")
            }
            Issue.record("Expected the callback error")
        } catch A18ObserverError.stopped {
            #expect(attempts.withLock { $0 } == 1)
        } catch {
            Issue.record("Expected the callback error, got \(error)")
        }
    }

    @Test func abortBeforeErrorSkipsCallback() async {
        let signal = CancellationToken()
        let observations = LockedState(0)
        do {
            let _: String = try await retryProviderRequest(
                maxRetries: 2,
                signal: signal,
                onErrorResponse: { _ in observations.withLock { $0 += 1 } }
            ) {
                signal.cancel()
                throw StreamError.providerRequest(statusCode: 429, headers: nil, message: "slow down")
            }
            Issue.record("Expected cancellation")
        } catch StreamError.requestAborted {
            #expect(observations.withLock { $0 } == 0)
        } catch {
            Issue.record("Expected cancellation, got \(error)")
        }
    }
}
