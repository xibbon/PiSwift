import Foundation
import CoreFoundation

private let radiusCallbackHost = "127.0.0.1"
private let radiusCallbackDefaultPort: UInt16 = 1456
private let radiusCallbackPath = "/oauth/callback"
private let radiusTokenExpirySkewMs = 60_000.0
private let radiusLoginMethodBrowser = "browser"
private let radiusLoginMethodDeviceCode = "device-code"
private let radiusOAuthClientId = "pi-gateway"
private let radiusOAuthScope = "gateway offline_access"
private let radiusDeviceCodeGrantType = "urn:ietf:params:oauth:grant-type:device_code"

/// OAuth error returned by a Radius gateway endpoint.
public struct RadiusOAuthError: Error, LocalizedError, Sendable {
    public let statusCode: Int?
    public let oauthError: String?
    public let message: String

    public var errorDescription: String? { message }

    public init(statusCode: Int? = nil, oauthError: String? = nil, message: String) {
        self.statusCode = statusCode
        self.oauthError = oauthError
        self.message = message
    }
}

private func makeRadiusOAuthResponseError(
    statusCode: Int,
    bodyData: Data,
    prefix: String
) -> RadiusOAuthError {
    let text = String(decoding: bodyData, as: UTF8.self)
    var oauthError: String?
    var description: String?
    if !text.isEmpty {
        if let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
            oauthError = json["error"] as? String
            description = json["error_description"] as? String
        } else {
            description = text
        }
    }
    let detail: String
    if let oauthError, !oauthError.isEmpty {
        detail = description.map { "\($0.isEmpty ? oauthError : "\(oauthError): \($0)")" } ?? oauthError
    } else if let description, !description.isEmpty {
        detail = description
    } else {
        detail = String(statusCode)
    }
    return RadiusOAuthError(statusCode: statusCode, oauthError: oauthError, message: "\(prefix): \(detail)")
}

private func formURLEncodedBody(_ parameters: [(String, String)]) -> Data {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._*")
    let encoded = parameters.map { key, value in
        let k = (key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key).replacingOccurrences(of: "%20", with: "+")
        let v = (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value).replacingOccurrences(of: "%20", with: "+")
        return "\(k)=\(v)"
    }.joined(separator: "&")
    return Data(encoded.utf8)
}

private func radiusFiniteDouble(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    let raw = number.doubleValue
    return raw.isFinite ? raw : nil
}

private func loadRadiusOAuthDiscovery(
    gateway: String,
    httpClient: any ProviderHTTPClient,
    signal: CancellationToken?
) async throws -> String {
    try throwIfOAuthCancelled(signal)
    let url = try radiusOriginURL(gateway: gateway, path: "/v1/oauth")
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let response = try await httpClient.send(request)
    try throwIfOAuthCancelled(signal)
    let data = try await collectProviderHTTPBody(response.body)
    guard (200..<300).contains(response.statusCode) else {
        let body = String(decoding: data, as: UTF8.self)
        throw RadiusOAuthError(
            statusCode: response.statusCode,
            message: "Could not load Radius OAuth config from \(gateway): \(response.statusCode) \(body)"
        )
    }
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let authorizationEndpoint = trustedOAuthHttpURL(json["authorizationEndpoint"]) else {
        throw RadiusOAuthError(message: "Invalid Radius OAuth config from \(gateway)")
    }
    return authorizationEndpoint
}

private func requestRadiusOAuthToken(
    gateway: String,
    parameters: [(String, String)],
    httpClient: any ProviderHTTPClient,
    signal: CancellationToken?
) async throws -> OAuthCredentials {
    try throwIfOAuthCancelled(signal)
    let url = try radiusOriginURL(gateway: gateway, path: "/v1/oauth/token")
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.httpBody = formURLEncodedBody(parameters)

    let response: ProviderHTTPResponse
    do {
        response = try await httpClient.send(request)
    } catch {
        if signal?.isCancelled == true || Task.isCancelled {
            throw OAuthError.cancelled
        }
        throw error
    }
    try throwIfOAuthCancelled(signal)
    let data = try await collectProviderHTTPBody(response.body)
    guard (200..<300).contains(response.statusCode) else {
        throw makeRadiusOAuthResponseError(
            statusCode: response.statusCode,
            bodyData: data,
            prefix: "Radius OAuth token request failed"
        )
    }
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let accessToken = json["access_token"] as? String, !accessToken.isEmpty,
          let refreshToken = json["refresh_token"] as? String, !refreshToken.isEmpty,
          let expiresIn = radiusFiniteDouble(json["expires_in"]) else {
        throw OAuthError.invalidToken
    }
    let scope = json["scope"] as? String
    let expires = Date().timeIntervalSince1970 * 1000 + expiresIn * 1000 - radiusTokenExpirySkewMs
    return OAuthCredentials(
        refresh: refreshToken,
        access: accessToken,
        expires: expires,
        scope: scope
    )
}

private struct RadiusDeviceAuthorizationResponse: Sendable {
    let deviceCode: String
    let userCode: String
    let verificationUri: String
    let expiresIn: Double
    let interval: Double?
}

private func requestRadiusDeviceAuthorization(
    gateway: String,
    httpClient: any ProviderHTTPClient,
    signal: CancellationToken?
) async throws -> RadiusDeviceAuthorizationResponse {
    try throwIfOAuthCancelled(signal)
    let url = try radiusOriginURL(gateway: gateway, path: "/v1/oauth/device")
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.httpBody = formURLEncodedBody([
        ("client_id", radiusOAuthClientId),
        ("scope", radiusOAuthScope),
    ])

    let response: ProviderHTTPResponse
    do {
        response = try await httpClient.send(request)
    } catch {
        if signal?.isCancelled == true || Task.isCancelled {
            throw OAuthError.cancelled
        }
        throw error
    }
    try throwIfOAuthCancelled(signal)
    let data = try await collectProviderHTTPBody(response.body)
    guard (200..<300).contains(response.statusCode) else {
        throw makeRadiusOAuthResponseError(
            statusCode: response.statusCode,
            bodyData: data,
            prefix: "Radius OAuth device authorization failed"
        )
    }
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let deviceCode = json["device_code"] as? String, !deviceCode.isEmpty,
          let userCode = json["user_code"] as? String, !userCode.isEmpty,
          let rawUri = json["verification_uri"] as? String, !rawUri.isEmpty,
          let expiresIn = radiusFiniteDouble(json["expires_in"]), expiresIn > 0 else {
        throw RadiusOAuthError(message: "Radius OAuth device authorization response is missing required fields")
    }
    guard let verificationUri = trustedOAuthHttpURL(rawUri) else {
        throw RadiusOAuthError(message: "Untrusted verification_uri in Radius OAuth device authorization response")
    }
    let interval = radiusFiniteDouble(json["interval"])
    return RadiusDeviceAuthorizationResponse(
        deviceCode: deviceCode,
        userCode: userCode,
        verificationUri: verificationUri,
        expiresIn: expiresIn,
        interval: interval
    )
}

private func loginRadiusWithDeviceCode(
    gateway: String,
    callbacks: OAuthLoginCallbacks,
    httpClient: any ProviderHTTPClient
) async throws -> OAuthCredentials {
    let device = try await requestRadiusDeviceAuthorization(
        gateway: gateway,
        httpClient: httpClient,
        signal: callbacks.signal
    )
    await notifyDeviceCode(
        OAuthDeviceCodeInfo(
            userCode: device.userCode,
            verificationUri: device.verificationUri,
            intervalSeconds: device.interval,
            expiresInSeconds: device.expiresIn
        ),
        callbacks: callbacks
    )

    let intervalSeconds = device.interval ?? 5.0
    return try await pollOAuthDeviceCodeFlow(
        intervalSeconds: intervalSeconds,
        expiresInSeconds: device.expiresIn,
        signal: callbacks.signal,
        initialDelay: false
    ) {
        do {
            let credentials = try await requestRadiusOAuthToken(
                gateway: gateway,
                parameters: [
                    ("grant_type", radiusDeviceCodeGrantType),
                    ("client_id", radiusOAuthClientId),
                    ("device_code", device.deviceCode),
                ],
                httpClient: httpClient,
                signal: callbacks.signal
            )
            return .complete(credentials)
        } catch let error as RadiusOAuthError {
            switch error.oauthError {
            case "authorization_pending":
                return .pending
            case "slow_down":
                return .slowDown(intervalSeconds: nil)
            case "expired_token":
                return .failed("Device authorization expired.")
            case "access_denied":
                return .failed("Device authorization was denied.")
            default:
                throw error
            }
        }
    }
}

private func loginRadiusWithBrowser(
    gateway: String,
    authorizationEndpoint: String,
    callbacks: OAuthLoginCallbacks,
    httpClient: any ProviderHTTPClient,
    callbackPort: UInt16
) async throws -> OAuthCredentials {
    #if canImport(Network)
    let pkce = try generatePKCE()
    let state = UUID().uuidString.lowercased()

    let server = try await OAuthCallbackServer<OAuthCredentials>.start(
        providerName: "Radius",
        host: radiusCallbackHost,
        port: callbackPort,
        path: radiusCallbackPath,
        redirectHost: radiusCallbackHost,
        state: state,
        mode: .standard,
        signal: callbacks.signal,
        timeoutMs: nil
    ) { components, redirectUri in
        guard let code = components.oauthQueryValue("code"), !code.isEmpty else {
            throw OAuthError.missingAuthorizationCode
        }
        return try await requestRadiusOAuthToken(
            gateway: gateway,
            parameters: [
                ("grant_type", "authorization_code"),
                ("client_id", radiusOAuthClientId),
                ("redirect_uri", redirectUri),
                ("code", code),
                ("code_verifier", pkce.verifier),
            ],
            httpClient: httpClient,
            signal: callbacks.signal
        )
    }

    let redirectUri = await server.redirectUri()
    guard var authorizeComponents = URLComponents(string: authorizationEndpoint) else {
        await server.close()
        throw RadiusOAuthError(message: "Invalid Radius OAuth config from \(gateway)")
    }
    authorizeComponents.queryItems = [
        URLQueryItem(name: "response_type", value: "code"),
        URLQueryItem(name: "client_id", value: radiusOAuthClientId),
        URLQueryItem(name: "redirect_uri", value: redirectUri),
        URLQueryItem(name: "scope", value: radiusOAuthScope),
        URLQueryItem(name: "code_challenge", value: pkce.challenge),
        URLQueryItem(name: "code_challenge_method", value: "S256"),
        URLQueryItem(name: "handoff", value: "url"),
        URLQueryItem(name: "state", value: state),
    ]
    guard let authorizeUrl = authorizeComponents.url?.absoluteString else {
        await server.close()
        throw RadiusOAuthError(message: "Invalid Radius OAuth config from \(gateway)")
    }

    if let onProgress = callbacks.onProgress {
        await onProgress("Listening for OAuth callback on \(redirectUri)")
    }
    await callbacks.onAuth(OAuthAuthInfo(url: authorizeUrl, instructions: "Continue in your browser."))

    do {
        guard let credentials = try await server.wait() else {
            await server.close()
            throw RadiusOAuthError(message: "OAuth callback did not complete.")
        }
        await server.close()
        return credentials
    } catch {
        await server.close()
        throw error
    }
    #else
    throw OAuthError.unsupportedPlatform("Radius browser OAuth callback server requires the Network framework")
    #endif
}

/// Interactive OAuth login for a Radius gateway (supports browser PKCE and device-code flows).
public func loginRadiusOAuth(
    name: String = "Radius",
    gateway: String = DEFAULT_RADIUS_GATEWAY,
    callbacks: OAuthLoginCallbacks,
    httpClient: (any ProviderHTTPClient)? = nil,
    callbackPort: UInt16 = 1456
) async throws -> OAuthCredentials {
    let normalizedGateway = normalizeRadiusGatewayUrl(gateway)
    let client = httpClient ?? DefaultProviderHTTPClient()
    let method: String
    if let onSelect = callbacks.onSelect {
        method = try await onSelect(OAuthSelectPrompt(
            message: "Sign in to \(name):",
            options: [
                OAuthSelectOption(id: radiusLoginMethodBrowser, label: "Sign in with browser (recommended)"),
                OAuthSelectOption(
                    id: radiusLoginMethodDeviceCode,
                    label: "Sign in with device code (when signing in from another device)"
                ),
            ]
        ))
    } else {
        #if canImport(Network)
        method = radiusLoginMethodBrowser
        #else
        method = radiusLoginMethodDeviceCode
        #endif
    }

    try throwIfOAuthCancelled(callbacks.signal)

    switch method {
    case radiusLoginMethodDeviceCode:
        return try await loginRadiusWithDeviceCode(
            gateway: normalizedGateway,
            callbacks: callbacks,
            httpClient: client
        )
    case radiusLoginMethodBrowser:
        let authorizationEndpoint = try await loadRadiusOAuthDiscovery(
            gateway: normalizedGateway,
            httpClient: client,
            signal: callbacks.signal
        )
        return try await loginRadiusWithBrowser(
            gateway: normalizedGateway,
            authorizationEndpoint: authorizationEndpoint,
            callbacks: callbacks,
            httpClient: client,
            callbackPort: callbackPort
        )
    default:
        throw RadiusOAuthError(message: "Unknown \(name) sign-in method: \(method)")
    }
}

/// Refresh an existing Radius OAuth credential directly through `<origin>/v1/oauth/token`.
public func refreshRadiusOAuthToken(
    gateway: String = DEFAULT_RADIUS_GATEWAY,
    refreshToken: String,
    httpClient: (any ProviderHTTPClient)? = nil,
    signal: CancellationToken? = nil
) async throws -> OAuthCredentials {
    let normalizedGateway = normalizeRadiusGatewayUrl(gateway)
    let client = httpClient ?? DefaultProviderHTTPClient()
    return try await requestRadiusOAuthToken(
        gateway: normalizedGateway,
        parameters: [
            ("grant_type", "refresh_token"),
            ("client_id", radiusOAuthClientId),
            ("refresh_token", refreshToken),
        ],
        httpClient: client,
        signal: signal
    )
}
