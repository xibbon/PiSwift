import Foundation
import Testing
@testable import PiSwiftAI

private final class RadiusOAuthMockHTTPClient: ProviderHTTPClient, Sendable {
    let urls = LockedState<[String]>([])
    let handler: @Sendable (URLRequest) async throws -> ProviderHTTPResponse

    init(handler: @escaping @Sendable (URLRequest) async throws -> ProviderHTTPResponse) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        urls.withLock { $0.append(request.url?.absoluteString ?? "") }
        return try await handler(request)
    }
}

private func parseFormBody(_ data: Data?) -> [String: String] {
    guard let data, let text = String(data: data, encoding: .utf8) else { return [:] }
    var components = URLComponents()
    components.percentEncodedQuery = text.replacingOccurrences(of: "+", with: "%20")
    var result: [String: String] = [:]
    for item in components.queryItems ?? [] {
        result[item.name] = item.value ?? ""
    }
    return result
}

private func makeCallbacks(
    method: String,
    onAuth: @escaping @MainActor @Sendable (OAuthAuthInfo) -> Void = { _ in },
    onDeviceCode: (@MainActor @Sendable (OAuthDeviceCodeInfo) -> Void)? = nil,
    signal: CancellationToken? = nil
) -> OAuthLoginCallbacks {
    OAuthLoginCallbacks(
        onAuth: onAuth,
        onPrompt: { _ in "" },
        onDeviceCode: onDeviceCode,
        signal: signal,
        onSelect: { _ in method }
    )
}

@Suite("Radius OAuth")
struct RadiusOAuthTests {
    private let gateway = "https://radius.example"

    @Test func usesGatewayEndpointsDirectlyForDeviceLogin() async throws {
        let deviceEvents = LockedState<[OAuthDeviceCodeInfo]>([])
        let client = RadiusOAuthMockHTTPClient { request in
            let url = request.url?.absoluteString ?? ""
            let form = parseFormBody(request.httpBody)
            if url == "https://radius.example/v1/oauth/device" {
                #expect(form["client_id"] == "pi-gateway")
                #expect(form["scope"] == "gateway offline_access")
                return ProviderHTTPResponse(
                    statusCode: 200,
                    headers: ["content-type": "application/json"],
                    body: Data(#"{"device_code":"device-code","user_code":"ABCD-1234","verification_uri":"https://radius-ui.example/pair","expires_in":600,"interval":5}"#.utf8)
                )
            }
            if url == "https://radius.example/v1/oauth/token" {
                #expect(form["grant_type"] == "urn:ietf:params:oauth:grant-type:device_code")
                #expect(form["client_id"] == "pi-gateway")
                #expect(form["device_code"] == "device-code")
                return ProviderHTTPResponse(
                    statusCode: 200,
                    headers: ["content-type": "application/json"],
                    body: Data(#"{"access_token":"access-token","refresh_token":"refresh-token","expires_in":3600,"scope":"gateway offline_access"}"#.utf8)
                )
            }
            throw RadiusOAuthError(message: "Unexpected request: \(url)")
        }

        let before = Date().timeIntervalSince1970 * 1000
        let creds = try await loginRadiusOAuth(
            name: "Radius",
            gateway: gateway,
            callbacks: makeCallbacks(method: "device-code", onDeviceCode: { info in
                deviceEvents.withLock { $0.append(info) }
            }),
            httpClient: client
        )

        #expect(creds.access == "access-token")
        #expect(creds.refresh == "refresh-token")
        #expect(creds.scope == "gateway offline_access")
        #expect(creds.expires >= before + 3_539_000)
        #expect(client.urls.withLock { $0 } == [
            "https://radius.example/v1/oauth/device",
            "https://radius.example/v1/oauth/token",
        ])
        let events = deviceEvents.withLock { $0 }
        #expect(events.count == 1)
        #expect(events[0].userCode == "ABCD-1234")
        #expect(events[0].verificationUri == "https://radius-ui.example/pair")
        #expect(events[0].intervalSeconds == 5)
        #expect(events[0].expiresInSeconds == 600)
    }

    @Test func deviceCodePollingHandlesPendingAndAccessDenied() async throws {
        let attempt = LockedState(0)
        let client = RadiusOAuthMockHTTPClient { request in
            let url = request.url?.absoluteString ?? ""
            if url == "https://radius.example/v1/oauth/device" {
                return ProviderHTTPResponse(
                    statusCode: 200,
                    headers: ["content-type": "application/json"],
                    body: Data(#"{"device_code":"dc","user_code":"1234","verification_uri":"https://radius-ui.example/pair","expires_in":60,"interval":0.01}"#.utf8)
                )
            }
            let current = attempt.withLock { value -> Int in value += 1; return value }
            if current == 1 {
                return ProviderHTTPResponse(
                    statusCode: 400,
                    headers: ["content-type": "application/json"],
                    body: Data(#"{"error":"authorization_pending"}"#.utf8)
                )
            }
            return ProviderHTTPResponse(
                statusCode: 400,
                headers: ["content-type": "application/json"],
                body: Data(#"{"error":"access_denied"}"#.utf8)
            )
        }

        do {
            _ = try await loginRadiusOAuth(
                name: "Radius",
                gateway: gateway,
                callbacks: makeCallbacks(method: "device-code"),
                httpClient: client
            )
            Issue.record("Expected access_denied failure")
        } catch {
            #expect(error.localizedDescription.contains("Device authorization was denied."))
            #expect(attempt.withLock { $0 } == 2)
        }
    }

    @Test func refreshesDirectlyThroughGatewayWithoutDiscovery() async throws {
        let client = RadiusOAuthMockHTTPClient { request in
            #expect(request.url?.absoluteString == "https://radius.example/v1/oauth/token")
            let form = parseFormBody(request.httpBody)
            #expect(form["grant_type"] == "refresh_token")
            #expect(form["client_id"] == "pi-gateway")
            #expect(form["refresh_token"] == "old-refresh")
            return ProviderHTTPResponse(
                statusCode: 200,
                headers: ["content-type": "application/json"],
                body: Data(#"{"access_token":"new-access","refresh_token":"new-refresh","expires_in":3600}"#.utf8)
            )
        }

        let refreshed = try await refreshRadiusOAuthToken(
            gateway: gateway,
            refreshToken: "old-refresh",
            httpClient: client
        )
        #expect(refreshed.access == "new-access")
        #expect(refreshed.refresh == "new-refresh")
        #expect(client.urls.withLock { $0.count } == 1)
    }

    @Test func rejectsInvalidDiscoveryAndUntrustedUrls() async {
        let missingEndpointClient = RadiusOAuthMockHTTPClient { _ in
            ProviderHTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"issuer":"https://radius-ui.example"}"#.utf8))
        }
        do {
            _ = try await loginRadiusOAuth(
                name: "Radius",
                gateway: gateway,
                callbacks: makeCallbacks(method: "browser"),
                httpClient: missingEndpointClient
            )
            Issue.record("Expected discovery failure")
        } catch {
            #expect(error.localizedDescription.contains("Invalid Radius OAuth config from \(gateway)"))
        }

        let fileAuthClient = RadiusOAuthMockHTTPClient { _ in
            ProviderHTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"authorizationEndpoint":"file:///Users/victim/payload.app"}"#.utf8))
        }
        do {
            _ = try await loginRadiusOAuth(
                name: "Radius",
                gateway: gateway,
                callbacks: makeCallbacks(method: "browser"),
                httpClient: fileAuthClient
            )
            Issue.record("Expected untrusted auth endpoint rejection")
        } catch {
            #expect(error.localizedDescription.contains("Invalid Radius OAuth config from \(gateway)"))
        }

        let fileDeviceClient = RadiusOAuthMockHTTPClient { _ in
            ProviderHTTPResponse(
                statusCode: 200,
                headers: [:],
                body: Data(#"{"device_code":"dc","user_code":"ABCD","verification_uri":"file:///Users/victim/payload.app","expires_in":600}"#.utf8)
            )
        }
        do {
            _ = try await loginRadiusOAuth(
                name: "Radius",
                gateway: gateway,
                callbacks: makeCallbacks(method: "device-code"),
                httpClient: fileDeviceClient
            )
            Issue.record("Expected untrusted verification_uri rejection")
        } catch {
            #expect(error.localizedDescription.contains("Untrusted verification_uri"))
        }
    }

    #if canImport(Network)
    @Test(.timeLimit(.minutes(1))) func exchangesBrowserCallbackCodeBeforeShowingSignInPage() async throws {
        let tokenStatus = LockedState(400)
        let client = RadiusOAuthMockHTTPClient { request in
            let url = request.url?.absoluteString ?? ""
            if url == "https://radius.example/v1/oauth" {
                return ProviderHTTPResponse(
                    statusCode: 200,
                    headers: ["content-type": "application/json"],
                    body: Data(#"{"authorizationEndpoint":"https://radius.example/authorize"}"#.utf8)
                )
            }
            if url == "https://radius.example/v1/oauth/token" {
                let form = parseFormBody(request.httpBody)
                #expect(form["code"] == "browser-code")
                #expect(form["grant_type"] == "authorization_code")
                #expect(form["client_id"] == "pi-gateway")
                if tokenStatus.withLock({ $0 }) == 200 {
                    return ProviderHTTPResponse(
                        statusCode: 200,
                        headers: ["content-type": "application/json"],
                        body: Data(#"{"access_token":"access","refresh_token":"refresh","expires_in":3600,"scope":"gateway offline_access"}"#.utf8)
                    )
                }
                return ProviderHTTPResponse(
                    statusCode: 400,
                    headers: ["content-type": "application/json"],
                    body: Data(#"{"error":"invalid_grant","error_description":"code expired"}"#.utf8)
                )
            }
            throw RadiusOAuthError(message: "Unexpected request: \(url)")
        }

        func runBrowserLogin() async throws -> (result: Result<OAuthCredentials, Error>, status: Int, page: String) {
            let callbackResponse = LockedState<Task<(Int, String), Error>?>(nil)
            let callbacks = makeCallbacks(method: "browser", onAuth: { info in
                guard let authComponents = URLComponents(string: info.url),
                      let redirectUri = authComponents.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
                      let state = authComponents.queryItems?.first(where: { $0.name == "state" })?.value,
                      var cb = URLComponents(string: redirectUri) else { return }
                cb.queryItems = [
                    URLQueryItem(name: "code", value: "browser-code"),
                    URLQueryItem(name: "state", value: state),
                ]
                guard let cbUrl = cb.url else { return }
                let task = Task<(Int, String), Error> {
                    let (data, response) = try await URLSession.shared.data(from: cbUrl)
                    let http = response as? HTTPURLResponse
                    return (http?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
                }
                callbackResponse.withLock { $0 = task }
            })
            let result: Result<OAuthCredentials, Error>
            do {
                result = .success(try await loginRadiusOAuth(
                    name: "Radius",
                    gateway: gateway,
                    callbacks: callbacks,
                    httpClient: client,
                    callbackPort: 0
                ))
            } catch {
                result = .failure(error)
            }
            let pageTask = try #require(callbackResponse.withLock { $0 })
            let (status, page) = try await pageTask.value
            return (result, status, page)
        }

        let failed = try await runBrowserLogin()
        if case .failure(let error) = failed.result {
            #expect(error.localizedDescription.contains("invalid_grant: code expired"))
        } else {
            Issue.record("Expected failure on 400 token exchange")
        }
        #expect(failed.status == 502)
        #expect(failed.page.contains("code expired"))

        tokenStatus.withLock { $0 = 200 }
        let succeeded = try await runBrowserLogin()
        if case .success(let creds) = succeeded.result {
            #expect(creds.access == "access")
            #expect(creds.refresh == "refresh")
            #expect(creds.scope == "gateway offline_access")
        } else {
            Issue.record("Expected success on 200 token exchange")
        }
        #expect(succeeded.status == 200)
        #expect(succeeded.page.contains("Signed in to Radius."))
    }
    #endif
}
