import CryptoKit
import Foundation
import Testing
@testable import PiSwiftAI

private let client = GoogleAIUltraClient(clientId: "test-client.apps.googleusercontent.com", clientSecret: "test-secret")
private let tokenURL = "https://oauth2.googleapis.com/token"
private let quota = "https://www.googleapis.com/auth/generative-language.peruserquota"
private let localTime = 1_795_609_234_567.0
private let serverDate = "Wed, 25 Nov 2026 12:00:00 GMT"
private let serverIat = 1_795_608_000
private let signInAgain = "Your Google AI Ultra plan sign-in is no longer valid. Run /login to sign in again."

private func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

private func decodeURL64(_ string: String) throws -> Data {
    let base = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    return try #require(Data(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4)))
}

private func queryFields(_ raw: String) throws -> [String: String] {
    let url = try #require(URLComponents(string: raw.replacingOccurrences(of: "+", with: "%20")))
    return (url.queryItems ?? []).reduce(into: [:]) { values, item in
        #expect(values[item.name] == nil)
        values[item.name] = item.value
    }
}

private func jsonObject(_ data: Data) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private struct UltraProof {
    let jti: String
    let nonce: String?
    let iat: Int
    let publicKey: [String: String]

    init(request: URLRequest) throws {
        let jwt = try #require(request.value(forHTTPHeaderField: "DPoP"))
        let parts = jwt.components(separatedBy: ".")
        try #require(parts.count == 3)
        let header = try jsonObject(decodeURL64(parts[0]))
        #expect(Set(header.keys) == ["typ", "alg", "jwk"])
        #expect(header["typ"] as? String == "dpop+jwt")
        #expect(header["alg"] as? String == "ES256")

        let publicKey = try #require(header["jwk"] as? [String: String])
        #expect(Set(publicKey.keys) == ["kty", "crv", "x", "y"])
        #expect(publicKey["kty"] == "EC")
        #expect(publicKey["crv"] == "P-256")
        let x = try decodeURL64(#require(publicKey["x"]))
        let y = try decodeURL64(#require(publicKey["y"]))
        let key = try P256.Signing.PublicKey(x963Representation: Data([4]) + x + y)
        let rawSignature = try decodeURL64(parts[2])
        #expect(rawSignature.count == 64)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: rawSignature)
        let signed = Data(parts[0...1].joined(separator: ".").utf8)
        #expect(key.isValidSignature(signature, for: signed))

        let claims = try jsonObject(decodeURL64(parts[1]))
        #expect(claims["htu"] as? String == tokenURL)
        #expect(claims["htm"] as? String == "POST")
        self.publicKey = publicKey
        iat = try #require(claims["iat"] as? Int)
        jti = try #require(claims["jti"] as? String)
        nonce = claims["nonce"] as? String
        let claimNames = Set(["htu", "htm", "iat", "jti"])
        #expect(Set(claims.keys) == (nonce == nil ? claimNames : claimNames.union(["nonce"])))
    }
}

private struct UltraRequest {
    let form: [String: String]
    let proof: UltraProof
}

private actor UltraEndpoint {
    private(set) var requests: [UltraRequest] = []
    let expectedClient: GoogleAIUltraClient
    let reply: @Sendable (Int) async throws -> OAuthNetworkResponse

    init(client expectedClient: GoogleAIUltraClient = client,
         _ reply: @escaping @Sendable (Int) async throws -> OAuthNetworkResponse) {
        self.expectedClient = expectedClient
        self.reply = reply
    }

    init(responses: [OAuthNetworkResponse]) {
        self.expectedClient = client
        self.reply = { index in
            try #require(index < responses.count)
            return responses[index]
        }
    }

    func send(_ request: URLRequest, signal: CancellationToken?, timeout: Int) async throws -> OAuthNetworkResponse {
        #expect(timeout == 30_000)
        #expect(request.url?.absoluteString == tokenURL)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        let data = try #require(request.httpBody)
        let form = try queryFields("?" + String(decoding: data, as: UTF8.self))
        #expect(form["client_id"] == expectedClient.clientId)
        #expect(form["client_secret"] == expectedClient.clientSecret)
        requests.append(UltraRequest(form: form, proof: try UltraProof(request: request)))
        return try await reply(requests.count - 1)
    }

    nonisolated func provider() -> GoogleAIUltraProvider {
        let sequence = LockedState(UInt8(0))
        let token = GoogleAIUltraToken(client: expectedClient, now: { localTime }, random: { count in
            sequence.withLock { seed in
                seed += 1
                return Data(repeating: seed, count: count)
            }
        }, send: send)
        return GoogleAIUltraProvider(token: token)
    }
}

private func response(_ status: Int, _ body: String, headers: [String: String] = [:]) -> OAuthNetworkResponse {
    OAuthNetworkResponse(data: Data(body.utf8), status: status, headers: headers)
}

private func rejection(_ error: String, _ headers: [String: String] = [:]) -> OAuthNetworkResponse {
    response(400, #"{"error":"\#(error)"}"#, headers: headers)
}

private let refreshed = response(200, #"{"access_token":"new","refresh_token":"replacement","expires_in":37}"#)

private func expectFailure(_ message: String, isolation: isolated (any Actor)? = #isolation, _ action: () async throws -> OAuthCredentials) async {
    do {
        _ = try await action()
        Issue.record("Expected failure with message '\(message)'")
    } catch {
        #expect(error.localizedDescription == message)
    }
}

@MainActor
private final class UltraInteraction {
    var authURL = ""
    var events: [String] = []
    var links: [AuthInfoLink] = []
    var termNotice = ""
    var placeholder: String?
    var message = ""

    func interaction(
        signal: CancellationToken? = nil,
        paste: @escaping @MainActor ([String: String]) async throws -> String
    ) -> ProviderAuthInteraction {
        ProviderAuthInteraction(prompt: { prompt in
            self.events.append("prompt")
            guard case .manualCode(let message, let placeholder) = prompt else {
                throw TestError.unexpectedPrompt
            }
            self.placeholder = placeholder
            self.message = message
            return try await paste(queryFields(self.authURL))
        }, notify: { event in
            switch event {
            case .authURL(let info):
                self.events.append("auth_url")
                self.authURL = info.url
            case .info(let message, let links):
                self.events.append("info")
                self.termNotice = message
                self.links = links
            case .progress(let message):
                self.events.append(message)
            }
        }, signal: signal)
    }

    private enum TestError: Error { case unexpectedPrompt }
}

private func idToken(issuer: String, audience: String, nonce: String, expires: Double) throws -> String {
    let claims: [String: Any] = ["iss": issuer, "aud": audience, "nonce": nonce, "exp": expires]
    let data = try JSONSerialization.data(withJSONObject: claims)
    return "e30." + base64URL(data) + ".unused"
}

private func validPaste(params: [String: String]) throws -> String {
    let redirect = try #require(params["redirect_uri"])
    let state = try #require(params["state"])
    return "\(redirect)?state=\(state)&code=4%2F0Aabc"
}

#if os(macOS)
@Suite("Google AI Ultra OAuth login", .timeLimit(.minutes(1)))
@MainActor
struct GoogleAIUltraLoginTests {
    @Test("rejects a URL without the sign-in's state, before exchanging the code")
    func wrongState() async {
        let endpoint = UltraEndpoint(responses: [])
        for query in ["code=x", "code=x&state=someone-else", "state=wrong&error=access_denied"] {
            let ui = UltraInteraction()
            await expectFailure("Sign-in state mismatch") {
                try await endpoint.provider().login(ui.interaction { params in
                    (try #require(params["redirect_uri"])) + "?" + query
                })
            }
        }
        #expect(await endpoint.requests.isEmpty)
    }

    @Test("exchanges the decoded code from a matching URL with the app's client")
    func exchangeUsesDecodedCode() async throws {
        let endpoint = UltraEndpoint(responses: [rejection("invalid_grant")])
        let ui = UltraInteraction()
        await expectFailure("Google sign-in failed: 400 invalid_grant") {
            try await endpoint.provider().login(ui.interaction { try validPaste(params: $0) })
        }
        let requests = await endpoint.requests
        try #require(requests.count == 1)
        let form = requests[0].form
        #expect(Set(form.keys) == ["grant_type", "code", "code_verifier", "redirect_uri", "client_id", "client_secret"])
        #expect(form["grant_type"] == "authorization_code")
        #expect(form["code"] == "4/0Aabc")
        let verifier = try #require(form["code_verifier"])
        let params = try queryFields(ui.authURL)
        #expect(params["code_challenge"] == base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))))
        #expect(form["redirect_uri"] == ui.placeholder)
        let proof = requests[0].proof
        #expect(proof.jti == base64URL(Data(SHA256.hash(data: Data("4/0Aabc".utf8)))))
        #expect(proof.iat == Int(localTime / 1000))
        #expect(proof.nonce == nil)
        #expect(ui.events == ["auth_url", "info", "prompt", "Finishing sign-in..."])
    }

    @Test("shows the Unpaid Services terms right after the sign-in link")
    func termsAndPrompt() async throws {
        let endpoint = UltraEndpoint(responses: [])
        let ui = UltraInteraction()
        await expectFailure("Sign-in state mismatch") {
            try await endpoint.provider().login(ui.interaction { _ in "http://127.0.0.1/oauth2callback?state=other" })
        }
        #expect(ui.events == ["auth_url", "info", "prompt"])
        #expect(ui.termNotice == "Requests on the Google AI Ultra plan follow Google's Unpaid Services terms: Google may log and review prompts and responses.")
        #expect(ui.links == [AuthInfoLink(url: "https://ai.google.dev/gemini-api/terms#unpaid-services", label: "Unpaid Services terms")])
        #expect(ui.message == "Continue with Google in your browser. If the browser is on another machine, paste the final URL from its address bar here:")
        let params = try queryFields(ui.authURL)
        #expect(ui.authURL.hasPrefix("https://accounts.google.com/o/oauth2/v2/auth?"))
        #expect(Set(params.keys) == ["client_id", "redirect_uri", "response_type", "scope", "code_challenge", "code_challenge_method", "state", "nonce"])
        #expect(params["client_id"] == client.clientId)
        #expect(params["scope"] == "openid email profile " + quota)
        #expect(params["response_type"] == "code")
        #expect(params["code_challenge_method"] == "S256")
        #expect(ui.placeholder == params["redirect_uri"])
        let placeholder = try #require(ui.placeholder)
        let redirect = try #require(URL(string: placeholder))
        #expect(redirect.scheme == "http" && redirect.host == "127.0.0.1" && redirect.path == "/oauth2callback")
        #expect((redirect.port ?? 0) > 0)
        for name in ["state", "nonce", "code_challenge"] {
            let value = try #require(params[name])
            let bytes = try decodeURL64(value)
            #expect(bytes.count == 32 && base64URL(bytes) == value)
        }
        #expect(params["state"] != params["nonce"])
    }

    @Test func cancelledBeforeSignIn() async {
        let signal = CancellationToken()
        signal.cancel()
        let endpoint = UltraEndpoint(responses: [])
        let ui = UltraInteraction()
        await expectFailure("Login cancelled") {
            try await endpoint.provider().login(ui.interaction(signal: signal) { _ in "" })
        }
        #expect(ui.events.isEmpty)
        #expect(await endpoint.requests.isEmpty)
    }

    @Test func savesValidatedGrantOnPasteAndOnLoopback() async throws {
        var keys: [[String: String]] = []
        for loopback in [false, true] {
            let ui = UltraInteraction()
            let endpoint = UltraEndpoint { _ in
                let params = try await queryFields(ui.authURL)
                let nonce = try #require(params["nonce"])
                let token = try idToken(issuer: loopback ? "accounts.google.com" : "https://accounts.google.com",
                                        audience: client.clientId, nonce: nonce, expires: localTime / 1000 - 59)
                return response(200, #"{"access_token":"access","refresh_token":"original","id_token":"\#(token)","scope":"email \#(quota)"}"#,
                                headers: ["DPoP-Nonce": "exchange-only"])
            }
            var page: Task<(Data, URLResponse), Error>?
            let (stream, continuation) = AsyncStream<String>.makeStream()
            defer { continuation.finish() }
            let credential = try await endpoint.provider().login(ui.interaction { params in
                let finalURL = try validPaste(params: params)
                if loopback {
                    let url = try #require(URL(string: finalURL))
                    page = Task { try await URLSession.shared.data(from: url) }
                    for await input in stream { return input }
                    throw CancellationError()
                }
                let state = try #require(params["state"])
                return "  https://test.invalid/different?code=4%2F0Aabc&state=\(state)  "
            })
            if loopback {
                let (body, response) = try await #require(page).value
                #expect((response as? HTTPURLResponse)?.statusCode == 200)
                #expect(String(decoding: body, as: UTF8.self).contains("Signed in to Google AI Ultra plan. You may now close this page."))
            }
            #expect(credential.refresh == "original")
            #expect(credential.access == "access")
            #expect(credential.expires == localTime + 3_599_000)
            let saved = try jsonObject(JSONEncoder().encode(credential))
            #expect(saved["type"] as? String == "oauth")
            #expect(Set(saved.keys) == ["type", "access", "refresh", "expires", "dpopKey"])
            let key = try #require(saved["dpopKey"] as? [String: String])
            #expect(Set(key.keys) == ["kty", "crv", "x", "y", "d"])
            let captured = await endpoint.requests
            try #require(captured.count == 1)
            let headerKey = captured[0].proof.publicKey
            #expect(key.filter { $0.key != "d" } == headerKey)
            let scalar = try decodeURL64(#require(key["d"]))
            let signingKey = try P256.Signing.PrivateKey(rawRepresentation: scalar)
            let x = try decodeURL64(#require(headerKey["x"]))
            let y = try decodeURL64(#require(headerKey["y"]))
            #expect(signingKey.publicKey.x963Representation == Data([4]) + x + y)
            keys.append(key)
        }
        #expect(keys[0] != keys[1])
    }

    @Test func callerCanCancelTheTokenExchange() async {
        let source = CancellationToken()
        let ui = UltraInteraction()
        let token = GoogleAIUltraToken(client: client, send: { request, signal, timeout in
            let requestSignal = try #require(signal)
            #expect(!requestSignal.isCancelled && timeout == 30_000)
            _ = try UltraProof(request: request)
            source.cancel()
            #expect(requestSignal.isCancelled)
            try throwIfOAuthCancelled(requestSignal)
            return refreshed
        })
        await expectFailure("Login cancelled") {
            try await GoogleAIUltraProvider(token: token).login(ui.interaction(signal: source) { try validPaste(params: $0) })
        }
        #expect(ui.events.last == "Finishing sign-in...")
        #expect(source.activeCancellationHandlerCount == 0)
    }

    @Test func eachProviderKeepsItsClientAcrossLoginAndRestoredRefresh() async throws {
        let other = GoogleAIUltraClient(clientId: "other-test.apps.googleusercontent.com", clientSecret: "other-test-secret")
        for app in [client, other] {
            let ui = UltraInteraction()
            let endpoint = UltraEndpoint(client: app) { index in
                if index == 1 { return refreshed }
                let params = try await queryFields(ui.authURL)
                #expect(params["client_id"] == app.clientId)
                let nonce = try #require(params["nonce"])
                let jwt = try idToken(issuer: "accounts.google.com", audience: app.clientId,
                                      nonce: nonce, expires: localTime / 1000 + 60)
                return response(200, #"{"access_token":"old","refresh_token":"original","scope":"\#(quota)","id_token":"\#(jwt)"}"#)
            }
            let configured = endpoint.provider()
            let credential = try await configured.login(ui.interaction { try validPaste(params: $0) })
            let saved = try JSONEncoder().encode(credential)
            let restored = try JSONDecoder().decode(OAuthCredentials.self, from: saved)
            let updated = try await configured.refresh(restored)
            let requests = await endpoint.requests
            #expect(requests.map { $0.form["grant_type"] } == ["authorization_code", "refresh_token"])
            #expect(requests.map { $0.form["client_id"] } == [app.clientId, app.clientId])
            #expect(requests.map { $0.form["client_secret"] } == [app.clientSecret, app.clientSecret])
            try #require(requests.count == 2)
            #expect(requests[0].proof.publicKey == requests[1].proof.publicKey)
            #expect(updated.access == "new" && updated.dpopKey == credential.dpopKey)
        }
    }

    @Test(arguments: ["scope", "missingID", "iss", "aud", "nonce", "exp", "status", "access", "refresh", "text"])
    func rejectsInvalidGrant(field: String) async {
        let ui = UltraInteraction()
        let endpoint = UltraEndpoint { _ in
            if field == "text" { return response(503, "service unavailable") }
            let params = try await queryFields(ui.authURL)
            let nonce = try #require(params["nonce"])
            let token = try idToken(issuer: field == "iss" ? "https://test.invalid" : "accounts.google.com",
                                    audience: field == "aud" ? "other" : client.clientId,
                                    nonce: field == "nonce" ? "other" : nonce,
                                    expires: localTime / 1000 - (field == "exp" ? 60 : 0))
            var body = ["access_token": "access", "refresh_token": "refresh", "id_token": token, "scope": quota]
            switch field {
            case "scope": body["scope"] = quota + ".other"
            case "access": body["access_token"] = ""
            case "refresh": body["refresh_token"] = nil
            case "missingID": body["id_token"] = nil
            default: break
            }
            return OAuthNetworkResponse(data: try JSONEncoder().encode(body), status: field == "status" ? 201 : 200)
        }
        let message: String
        switch field {
        case "scope": message = "Google did not grant access to the Google AI Ultra plan. Try signing in again."
        case "missingID": message = "Google sign-in returned no ID token"
        case "status": message = "Google sign-in failed: 201"
        case "access", "refresh": message = "Google sign-in failed: 200"
        case "text": message = "Google sign-in failed: 503 HTTP 503 service unavailable"
        default: message = "Google sign-in returned an ID token that failed validation"
        }
        await expectFailure(message) {
            try await endpoint.provider().login(ui.interaction { try validPaste(params: $0) })
        }
        #expect(await endpoint.requests.count == 1)
    }
}

#endif

private func storedCredential(nonce: String? = nil) throws -> OAuthCredentials {
    let privateKey = P256.Signing.PrivateKey()
    let publicBytes = privateKey.publicKey.x963Representation.dropFirst()
    let jwk: [String: String] = [
        "kty": "EC", "crv": "P-256", "x": base64URL(publicBytes.prefix(32)),
        "y": base64URL(publicBytes.suffix(32)), "d": base64URL(privateKey.rawRepresentation),
    ]
    var stored: [String: Any] = ["type": "oauth", "access": "old", "refresh": "original",
                                 "expires": 0, "dpopKey": jwk]
    stored["dpopNonce"] = nonce
    return try JSONDecoder().decode(OAuthCredentials.self, from: JSONSerialization.data(withJSONObject: stored))
}

@Suite("Google AI Ultra OAuth refresh")
struct GoogleAIUltraRefreshTests {
    @Test("retries once with Google's time when the local clock is ahead")
    func clockRetry() async throws {
        var success = refreshed
        success.headers["DPoP-Nonce"] = "latest"
        let endpoint = UltraEndpoint(responses: [rejection("invalid_dpop_proof", ["Date": serverDate]), success])
        let original = try storedCredential()
        let next = try await endpoint.provider().refresh(original)
        let requests = await endpoint.requests
        try #require(requests.count == 2)
        #expect(requests.map(\.proof.iat) == [Int(localTime / 1000), serverIat])
        #expect(requests[0].proof.jti != requests[1].proof.jti)
        for request in requests {
            #expect(request.form == ["grant_type": "refresh_token", "refresh_token": "original",
                                     "client_id": client.clientId, "client_secret": client.clientSecret])
            #expect(try decodeURL64(request.proof.jti).count == 24)
            #expect(request.proof.nonce == nil)
        }
        #expect(next.access == "new")
        #expect(next.refresh == "original")
        #expect(next.expires == localTime + 37_000)
        #expect(next.dpopNonce == "latest")
        #expect(next.dpopKey == original.dpopKey)
    }

    @Test("handles a nonce rejection and a clock rejection in one refresh")
    func combinedChallenges() async throws {
        let endpoint = UltraEndpoint(responses: [
            rejection("use_dpop_nonce", ["dpop-nonce": "n1", "date": serverDate]),
            rejection("invalid_dpop_proof", ["date": serverDate]), refreshed,
        ])
        let next = try await endpoint.provider().refresh(storedCredential())
        let requests = await endpoint.requests
        #expect(requests.map(\.proof.nonce) == [nil, "n1", "n1"])
        #expect(requests.map(\.proof.iat) == [Int(localTime / 1000), Int(localTime / 1000), serverIat])
        #expect(Set(requests.map(\.proof.jti)).count == 3)
        #expect(next.access == "new")
        #expect(next.dpopNonce == "n1")
    }

    @Test("keeps the nonce that worked when the successful response sends none")
    func nonceRetry() async throws {
        let endpoint = UltraEndpoint(responses: [
            rejection("use_dpop_nonce", ["DPoP-Nonce": "n2"]), response(200, #"{"access_token":"new"}"#),
        ])
        let next = try await endpoint.provider().refresh(storedCredential(nonce: "n1"))
        #expect(await endpoint.requests.map(\.proof.nonce) == ["n1", "n2"])
        #expect(next.dpopNonce == "n2")
        #expect(next.expires == localTime + 3_599_000)
    }

    @Test("asks to sign in again on %s", arguments: ["invalid_grant", "unauthorized_client"])
    func signInAgainOnFinalErrors(error: String) async {
        let endpoint = UltraEndpoint(responses: [rejection(error)])
        await expectFailure(signInAgain) { try await endpoint.provider().refresh(storedCredential()) }
        #expect(await endpoint.requests.count == 1)
    }

    @Test("gives up after one clock retry")
    func oneClockRetry() async {
        let reject = rejection("invalid_dpop_proof", ["Date": serverDate])
        let endpoint = UltraEndpoint(responses: [reject, reject])
        await expectFailure("Google token refresh failed: 400 invalid_dpop_proof") {
            try await endpoint.provider().refresh(storedCredential())
        }
        #expect(await endpoint.requests.count == 2)
    }

    @Test func twoRetryLimit() async {
        let endpoint = UltraEndpoint(responses: ["n1", "n2", "n3"].map { rejection("use_dpop_nonce", ["DPoP-Nonce": $0]) })
        await expectFailure("Google token refresh failed: 400 use_dpop_nonce") {
            try await endpoint.provider().refresh(storedCredential())
        }
        #expect(await endpoint.requests.map(\.proof.nonce) == [nil, "n1", "n2"])
    }

    @Test(arguments: ["empty", "same", "badDate", "epoch"])
    func rejectsUnusableChallenges(input: String) async {
        let isNonce = input == "empty" || input == "same"
        let error = isNonce ? "use_dpop_nonce" : "invalid_dpop_proof"
        let headers = isNonce ? ["DPoP-Nonce": input == "empty" ? "" : "n1"]
                              : ["Date": input == "badDate" ? "unknown" : "Thu, 01 Jan 1970 00:00:00 GMT"]
        let endpoint = UltraEndpoint(responses: [rejection(error, headers)])
        await expectFailure("Google token refresh failed: 400 \(error)") {
            try await endpoint.provider().refresh(storedCredential(nonce: "n1"))
        }
        #expect(await endpoint.requests.count == 1)
    }

    @Test(arguments: ["absent", "missingField", "numericField", "nonObject"])
    func rejectsInvalidStoredKey(input: String) async throws {
        let endpoint = UltraEndpoint(responses: [])
        var stored = try jsonObject(JSONEncoder().encode(storedCredential()))
        var key = try #require(stored["dpopKey"] as? [String: Any])
        key["y"] = input == "numericField" ? 3 : nil
        stored["dpopKey"] = input == "absent" ? nil : key
        if input == "nonObject" { stored["dpopKey"] = "invalid" }
        let credentials = try JSONDecoder().decode(OAuthCredentials.self, from: JSONSerialization.data(withJSONObject: stored))
        await expectFailure(signInAgain) { try await endpoint.provider().refresh(credentials) }
        #expect(await endpoint.requests.isEmpty)
    }
}
