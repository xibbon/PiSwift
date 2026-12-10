import Foundation

/// A streaming HTTP response used by provider adapters.
public struct ProviderHTTPResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: AsyncThrowingStream<Data, Error>
    let hasBody: Bool

    /// A response with headers and no body.
    public init(statusCode: Int, headers: [String: String] = [:]) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = AsyncThrowingStream { $0.finish() }
        self.hasBody = false
    }

    public init(
        statusCode: Int,
        headers: [String: String] = [:],
        body: AsyncThrowingStream<Data, Error>
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
        self.hasBody = true
    }

    public init(statusCode: Int, headers: [String: String] = [:], body: Data) {
        self.init(
            statusCode: statusCode,
            headers: headers,
            body: AsyncThrowingStream { continuation in
                if !body.isEmpty {
                    continuation.yield(body)
                }
                continuation.finish()
            }
        )
    }
}

/// Executes one provider HTTP request. Implementations must be safe to call from concurrent tasks.
public protocol ProviderHTTPClient: Sendable {
    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse
    func send(_ request: URLRequest, timeoutPolicy: ProviderHTTPTimeoutPolicy) async throws -> ProviderHTTPResponse
}

/// Controls HTTP transport timeouts. Provider adapters enforce the response-header deadline.
public enum ProviderHTTPTimeoutPolicy: Sendable {
    case request
    /// Do not apply the request deadline to the response body.
    case responseHeadersOnly
}

extension ProviderHTTPClient {
    /// Existing clients retain their send implementation. Clients with transport timeouts must
    /// implement this method to keep a response-header deadline from limiting the body.
    public func send(_ request: URLRequest, timeoutPolicy: ProviderHTTPTimeoutPolicy) async throws -> ProviderHTTPResponse {
        try await send(request)
    }
}

/// Deliver the original parsed JSON before a provider's typed decoder removes unknown fields.
func emitProviderStreamEvent(
    object: [String: Any], model: Model, handler: ProviderStreamEventHandler?
) async throws {
    guard let handler else { return }
    try await handler(AnyCodable(object), model)
}

func emitProviderStreamEvent(
    json: Data, model: Model, handler: ProviderStreamEventHandler?
) async throws {
    guard handler != nil,
          let object = try JSONSerialization.jsonObject(with: json) as? [String: Any] else { return }
    try await emitProviderStreamEvent(object: object, model: model, handler: handler)
}

/// Default request executor. It preserves the existing environment-proxy behavior.
public struct DefaultProviderHTTPClient: ProviderHTTPClient {
    public let env: [String: String]?
    /// When false, a redirect response is returned as is and is not followed,
    /// so request credentials never reach another origin.
    public let followRedirects: Bool

    public init(env: [String: String]? = nil, followRedirects: Bool = true) {
        self.env = env
        self.followRedirects = followRedirects
    }

    public func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        try await send(request, timeoutPolicy: .request)
    }

    public func send(_ request: URLRequest, timeoutPolicy: ProviderHTTPTimeoutPolicy) async throws -> ProviderHTTPResponse {
        let session = proxySession(for: request.url, env: env)
        var request = request
        if case .responseHeadersOnly = timeoutPolicy {
            // Keep the registered protocols and proxy configuration of this session.
            // The provider owns the header timer. Raise only the request idle limit;
            // the shared session's resource limit remains unchanged.
            request.timeoutInterval = .greatestFiniteMagnitude
        }
        let (bytes, response) = try await session.bytes(
            for: request, delegate: followRedirects ? nil : NoRedirectTaskDelegate())
        guard let http = response as? HTTPURLResponse else {
            throw StreamError.invalidHTTPResponse
        }
        if http.statusCode == 204 || http.statusCode == 205 {
            return ProviderHTTPResponse(statusCode: http.statusCode, headers: responseHeaders(http))
        }

        let body = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                do {
                    var chunk = Data()
                    chunk.reserveCapacity(16_384)
                    for try await byte in bytes {
                        chunk.append(byte)
                        if chunk.count == 16_384 || byte == 10 || byte == 13 {
                            continuation.yield(chunk)
                            chunk.removeAll(keepingCapacity: true)
                        }
                    }
                    if !chunk.isEmpty {
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }

        return ProviderHTTPResponse(
            statusCode: http.statusCode,
            headers: responseHeaders(http),
            body: body
        )
    }
}

/// A per-task delegate that refuses every redirect.
private final class NoRedirectTaskDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}

func collectProviderHTTPBody(_ body: AsyncThrowingStream<Data, Error>) async throws -> Data {
    var result = Data()
    for try await chunk in body {
        result.append(chunk)
    }
    return result
}

func providerHTTPError(from response: ProviderHTTPResponse) async throws -> StreamError {
    let data = try await collectProviderHTTPBody(response.body)
    let fallback = "HTTP \(response.statusCode)"
    let message = String(data: data, encoding: .utf8).flatMap { $0.isEmpty ? nil : $0 } ?? fallback
    return .providerRequest(statusCode: response.statusCode, headers: response.headers, message: message)
}
