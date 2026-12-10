import CryptoKit
import Foundation

package struct GoogleAIUltraRefreshFailure: LocalizedError {
    package let message: String
    package var errorDescription: String? { message }
}

/// URLSearchParams uses the HTML form encoding rules for both the query and the POST body.
func googleAIUltraForm(_ fields: [(String, String)]) -> String {
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789*-._")
    func encode(_ value: String) -> String {
        (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
            .replacingOccurrences(of: "%20", with: "+")
    }
    return fields.map { key, value in "\(encode(key))=\(encode(value))" }.joined(separator: "&")
}

struct GoogleAIUltraToken: Sendable {
    static let quotaScope = "https://www.googleapis.com/auth/generative-language.peruserquota"
    private static let endpoint = URL(string: "https://oauth2.googleapis.com/token")!
    private static let signInAgain = OAuthCallbackFailure(
        message: "Your Google AI Ultra plan sign-in is no longer valid. Run /login to sign in again."
    )

    let client: GoogleAIUltraClient
    let now: @Sendable () -> Double
    let random: @Sendable (Int) -> Data
    let send: @Sendable (URLRequest, CancellationToken?, Int) async throws -> OAuthNetworkResponse

    init(
        client: GoogleAIUltraClient,
        now: @escaping @Sendable () -> Double = { floor(nowMs()) },
        random: @escaping @Sendable (Int) -> Data = randomBytes(count:),
        send: @escaping @Sendable (URLRequest, CancellationToken?, Int) async throws -> OAuthNetworkResponse = {
            try await oauthData(for: $0, signal: $1, timeoutMs: $2)
        }
    ) {
        self.client = client
        self.now = now
        self.random = random
        self.send = send
    }

    func randomToken(_ byteCount: Int) -> String {
        base64UrlEncode(random(byteCount))
    }

    func createKey() throws -> [String: AnyCodable] {
        let key = P256.Signing.PrivateKey()
        let point = key.publicKey.x963Representation
        guard point.count == 65, point.first == 4, key.rawRepresentation.count == 32 else {
            throw OAuthCallbackFailure(message: "Failed to export DPoP key")
        }
        return [
            "kty": "EC", "crv": "P-256", "x": base64UrlEncode(point[1..<33]),
            "y": base64UrlEncode(point[33..<65]), "d": base64UrlEncode(key.rawRepresentation),
        ].mapValues(AnyCodable.init)
    }

    private func proof(key: [String: AnyCodable], jti: String, nonce: String?, iat: Int?) throws -> String {
        // Import the whole JWK. A private scalar alone cannot establish that the stored coordinates match.
        let fields = key.compactMapValues { $0.value as? String }
        guard fields["kty"] == "EC", fields["crv"] == "P-256",
              let x = fields["x"], let y = fields["y"], let d = fields["d"],
              let scalar = oauthBase64UrlDecode(d), let privateKey = try? P256.Signing.PrivateKey(rawRepresentation: scalar),
              let xBytes = oauthBase64UrlDecode(x), let yBytes = oauthBase64UrlDecode(y),
              xBytes.count == 32, yBytes.count == 32,
              Data([4]) + xBytes + yBytes == privateKey.publicKey.x963Representation else {
            throw Self.signInAgain
        }
        let header: [String: Any] = [
            "typ": "dpop+jwt", "alg": "ES256",
            "jwk": ["kty": "EC", "crv": "P-256", "x": x, "y": y],
        ]
        var claims: [String: Any] = [
            "htm": "POST", "htu": Self.endpoint.absoluteString, "iat": iat ?? Int(floor(now() / 1_000)),
            "jti": jti,
        ]
        claims["nonce"] = nonce
        let encodedHeader = base64UrlEncode(try JSONSerialization.data(withJSONObject: header))
        let encodedClaims = base64UrlEncode(try JSONSerialization.data(withJSONObject: claims))
        let input = "\(encodedHeader).\(encodedClaims)"
        let signature = try privateKey.signature(for: Data(input.utf8))
        return "\(input).\(base64UrlEncode(signature.rawRepresentation))"
    }
}

extension GoogleAIUltraToken {
    private struct TokenResponse: Sendable {
        let status: Int
        let body: [String: AnyCodable]
        let nonce: String?
        let serverTime: Int?
        let isJSON: Bool

        init(_ response: OAuthNetworkResponse) {
            status = response.status
            if let json = try? JSONSerialization.jsonObject(with: response.data, options: .fragmentsAllowed) {
                isJSON = true
                body = (json as? [String: Any] ?? [:]).mapValues(AnyCodable.init)
            } else {
                isJSON = false
                body = ["error": "HTTP \(response.status)", "error_description": String(decoding: response.data, as: UTF8.self)]
                    .mapValues(AnyCodable.init)
            }
            func header(_ name: String) -> String? {
                response.headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
            }
            nonce = header("DPoP-Nonce")
            serverTime = header("Date").flatMap(parseHTTPDate).map { Int(floor($0.timeIntervalSince1970)) }
        }

        var error: String? { body["error"]?.value as? String }
        var access: String? { body["access_token"]?.value as? String }
        var lifetime: Double { (body["expires_in"]?.value as? NSNumber)?.doubleValue ?? 3599 }

        var sensitiveValues: [String] {
            ["access_token", "refresh_token", "id_token", "client_secret"].compactMap { body[$0]?.value as? String }
                + [nonce].compactMap { $0 }
        }

        func failure(_ prefix: String, includeUnparsedBody: Bool = true) -> OAuthCallbackFailure {
            let description = isJSON || includeUnparsedBody ? body["error_description"]?.value as? String ?? "" : ""
            let message = "\(prefix): \(status) \(error ?? "") \(description)"
            return OAuthCallbackFailure(message: message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func post(_ fields: [(String, String)], proof: String, signal: CancellationToken?) async throws -> TokenResponse {
        try throwIfOAuthCancelled(signal)
        var request = URLRequest(url: Self.endpoint, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(proof, forHTTPHeaderField: "DPoP")
        let form = googleAIUltraForm(fields + [("client_id", client.clientId), ("client_secret", client.clientSecret)])
        request.httpBody = Data(form.utf8)
        return TokenResponse(try await send(request, signal, 30_000))
    }

    private func checkIDToken(_ token: String?, nonce: String) throws {
        guard let token, !token.isEmpty else {
            throw OAuthCallbackFailure(message: "Google sign-in returned no ID token")
        }
        // This ID token comes from the direct TLS token exchange.
        let payload = token.split(separator: ".", omittingEmptySubsequences: false).dropFirst().first
        let data = payload.flatMap { oauthBase64UrlDecode(String($0)) } ?? Data()
        let claims = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? [String: Any]
        let issuer = claims?["iss"] as? String
        let expiry = claims?["exp"] as? Double ?? 0
        guard issuer == "https://accounts.google.com" || issuer == "accounts.google.com",
              claims?["aud"] as? String == client.clientId, claims?["nonce"] as? String == nonce,
              expiry * 1000 > now() - 60_000 else {
            throw OAuthCallbackFailure(message: "Google sign-in returned an ID token that failed validation")
        }
    }

    func exchange(
        code: String, verifier: String, redirectUri: String, nonce: String,
        key: [String: AnyCodable], signal: CancellationToken?
    ) async throws -> OAuthCredentials {
        let jti = base64UrlEncode(Data(SHA256.hash(data: Data(code.utf8))))
        let result = try await post([
            ("grant_type", "authorization_code"), ("code", code), ("code_verifier", verifier), ("redirect_uri", redirectUri),
        ], proof: proof(key: key, jti: jti, nonce: nil, iat: nil), signal: signal)
        guard result.status == 200, let access = result.access, !access.isEmpty,
              let refresh = result.body["refresh_token"]?.value as? String, !refresh.isEmpty else {
            throw result.failure("Google sign-in failed")
        }
        guard let scope = result.body["scope"]?.value as? String, scope.split(separator: " ").contains(Substring(Self.quotaScope)) else {
            throw OAuthCallbackFailure(message: "Google did not grant access to the Google AI Ultra plan. Try signing in again.")
        }
        try checkIDToken(result.body["id_token"]?.value as? String, nonce: nonce)
        var credential = OAuthCredentials(refresh: refresh, access: access, expires: now() + result.lifetime * 1000)
        credential.type = "oauth"
        credential.dpopKey = key
        return credential
    }
}

extension GoogleAIUltraToken {
    func refresh(_ credential: OAuthCredentials, signal: CancellationToken?) async throws -> OAuthCredentials {
        var sensitiveValues = [credential.access, credential.refresh, client.clientId, client.clientSecret]
        sensitiveValues += [credential.dpopNonce, credential.dpopKey?["d"]?.value as? String].compactMap { $0 }
        let fields = [("grant_type", "refresh_token"), ("refresh_token", credential.refresh)]
        var nonce = credential.dpopNonce
        var iat: Int?
        func attempt(nonce: String?, iat: Int?) async throws -> TokenResponse {
            guard let key = credential.dpopKey else { throw Self.signInAgain }
            let signed = try proof(key: key, jti: randomToken(24), nonce: nonce, iat: iat)
            sensitiveValues.append(signed)
            let result = try await post(fields, proof: signed, signal: signal)
            sensitiveValues += result.sensitiveValues
            return result
        }
        do {
            var result = try await attempt(nonce: nonce, iat: iat)
            for _ in 0..<2 {
                if result.error == "use_dpop_nonce", let next = result.nonce, !next.isEmpty, next != nonce {
                    nonce = next
                } else if result.error == "invalid_dpop_proof", iat == nil, let time = result.serverTime, time != 0 {
                    iat = time
                } else {
                    break
                }
                result = try await attempt(nonce: nonce, iat: iat)
            }
            guard result.status == 200, let access = result.access, !access.isEmpty else {
                if result.error == "invalid_grant" || result.error == "unauthorized_client" { throw Self.signInAgain }
                throw result.failure("Google token refresh failed", includeUnparsedBody: false)
            }
            var next = credential
            next.access = access
            next.expires = now() + result.lifetime * 1000
            if let latest = result.nonce ?? nonce, !latest.isEmpty { next.dpopNonce = latest }
            return next
        } catch is CancellationError {
            throw CancellationError()
        } catch OAuthError.cancelled {
            throw OAuthError.cancelled
        } catch let error as URLError where error.code == .cancelled {
            throw error
        } catch {
            throw GoogleAIUltraRefreshFailure(message: redactUltraRefreshMessage(error.localizedDescription, values: sensitiveValues))
        }
    }
}

private func redactUltraRefreshMessage(_ message: String, values: [String]) -> String {
    let spellings = Set(values.filter { !$0.isEmpty }.flatMap { value in
        [value, String(googleAIUltraForm([("", value)]).dropFirst())]
    })
    let secrets = spellings.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern(for:))
    var redacted = message
    if !secrets.isEmpty {
        redacted = redacted.replacingOccurrences(of: secrets.joined(separator: "|"), with: "[redacted]",
                                                 options: [.regularExpression, .caseInsensitive])
    }
    let credentialField = #"(?i)(\b(?:access[_-]?token|refresh[_-]?token|id[_-]?token|client[_-]?secret|api[_-]?key|dpop)\b["']?\s*[:=]\s*)(?:"[^"]*"|'[^']*'|[^&,;\s]+)"#
    redacted = redacted.replacingOccurrences(of: credentialField, with: "$1[redacted]", options: .regularExpression)
    return redacted.replacingOccurrences(of: #"(?i)(\bBearer\s+)[\w.~+/=-]+"#, with: "$1[redacted]", options: .regularExpression)
}
