import Foundation
import PiSwiftAI

public enum SessionShareError: LocalizedError, Sendable, Equatable {
    @available(*, deprecated, message: "Radius sharing is now supported.")
    case radiusUnavailable
    case radiusNotAuthenticated
    case radiusUploadFailed(String)

    public var errorDescription: String? {
        switch self {
        case .radiusUnavailable:
            return "Radius sharing is not available in this version."
        case .radiusNotAuthenticated:
            return "Radius authentication is not configured. Run '/login radius' first."
        case .radiusUploadFailed(let detail):
            return "Failed to upload Radius artifact: \(detail)"
        }
    }
}

/// Upload an exported session JSONL blob to Radius `POST <gateway>/v1/artifacts` and return its canonical share URL.
public func uploadRadiusSessionArtifact(
    jsonlData: Data,
    token: String,
    gatewayUrl: String = DEFAULT_RADIUS_GATEWAY,
    title: String = "Pi session",
    visibility: String = "organization",
    httpClient: (any ProviderHTTPClient)? = nil,
    signal: CancellationToken? = nil
) async throws -> String {
    let normalized = normalizeRadiusGatewayUrl(gatewayUrl)
    guard let base = URL(string: normalized),
          let scheme = base.scheme?.lowercased(),
          (scheme == "http" || scheme == "https"),
          let host = base.host, !host.isEmpty else {
        throw SessionShareError.radiusUploadFailed("Invalid Radius gateway URL: \(gatewayUrl)")
    }
    var components = URLComponents()
    components.scheme = scheme
    components.host = host
    components.port = base.port
    components.path = "/v1/artifacts"
    components.queryItems = [
        URLQueryItem(name: "visibility", value: visibility),
        URLQueryItem(name: "title", value: title),
    ]
    guard let url = components.url else {
        throw SessionShareError.radiusUploadFailed("Invalid Radius artifact URL")
    }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/x-ndjson", forHTTPHeaderField: "Content-Type")
    request.setValue(String(jsonlData.count), forHTTPHeaderField: "Content-Length")
    request.httpBody = jsonlData

    if signal?.isCancelled == true || Task.isCancelled {
        throw StreamError.requestAborted
    }
    let client = httpClient ?? DefaultProviderHTTPClient()
    let response = try await client.send(request)
    if signal?.isCancelled == true || Task.isCancelled {
        throw StreamError.requestAborted
    }
    var body = Data()
    for try await chunk in response.body { body.append(chunk) }
    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    if (200..<300).contains(response.statusCode),
       let artifact = json?["artifact"] as? [String: Any],
       let canonicalUrl = artifact["canonical_url"] as? String, !canonicalUrl.isEmpty {
        return canonicalUrl
    }
    let statusText = HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
    let detail = (json?["error"] as? String) ?? (statusText.isEmpty ? String(response.statusCode) : statusText)
    throw SessionShareError.radiusUploadFailed(detail)
}

/// Legacy single-route helper kept for source compatibility.
public func shareSession<Result>(
    settingsManager: SettingsManager,
    isolation: isolated (any Actor)? = #isolation,
    uploadGist: () async throws -> Result
) async throws -> Result {
    switch settingsManager.getSessionShareDestination() {
    case .auto, .gist:
        return try await uploadGist()
    case .radius:
        throw SessionShareError.radiusNotAuthenticated
    }
}

/// Route a session share according to `sessionShareDestination`:
/// - `.gist`: always uses `uploadGist`.
/// - `.auto`: resolves a Radius token; if present, runs `uploadRadius(token)` and **does not** fall back
///   to gist if the upload fails; falls back to `uploadGist` only when no Radius token is available.
/// - `.radius`: requires a Radius token (throws `.radiusNotAuthenticated` when absent) and runs `uploadRadius(token)`.
public func shareSession<Result>(
    settingsManager: SettingsManager,
    isolation: isolated (any Actor)? = #isolation,
    resolveRadiusToken: () async -> String?,
    uploadRadius: (String) async throws -> Result,
    uploadGist: () async throws -> Result
) async throws -> Result {
    let destination = settingsManager.getSessionShareDestination()
    if destination != .gist {
        if let token = await resolveRadiusToken(), !token.isEmpty {
            return try await uploadRadius(token)
        }
        if destination == .radius {
            throw SessionShareError.radiusNotAuthenticated
        }
    }
    return try await uploadGist()
}
