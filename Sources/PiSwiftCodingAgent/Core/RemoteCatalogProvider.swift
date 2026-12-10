import Foundation
import PiSwiftAI

public let REMOTE_CATALOG_REFRESH_INTERVAL_MS = 4 * 60 * 60 * 1_000.0

public enum RemoteCatalogError: Error, LocalizedError, Sendable {
    case invalidBaseURL(String)
    case invalidCatalog(String)
    case requestFailed(providerId: String, statusCode: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL(let value):
            return "Invalid model catalog base URL: \(value)"
        case .invalidCatalog(let providerId):
            return "Invalid model catalog for provider \"\(providerId)\""
        case .requestFailed(let providerId, let statusCode):
            return "Model catalog request failed for \(providerId): \(statusCode)"
        }
    }
}

public struct ManagementHTTPResponse: Sendable {
    public var statusCode: Int
    public var headers: [String: String]
    public var body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

public struct FetchRetryOptions: Sendable {
    public var maxRetries: Int
    public var retryOnStatus: Bool
    /// Overall time budget shared by all attempts.
    public var timeoutMs: Double?
    /// A new timeout starts for each attempt. Expiry permits a retry.
    public var attemptTimeoutMs: Double?

    public init(maxRetries: Int = 2, retryOnStatus: Bool = true, timeoutMs: Double? = nil, attemptTimeoutMs: Double? = nil) {
        self.maxRetries = max(0, maxRetries)
        self.retryOnStatus = retryOnStatus
        self.timeoutMs = timeoutMs
        self.attemptTimeoutMs = attemptTimeoutMs
    }
}

/// Fetches an idempotent management resource with bounded immediate retries.
public func fetchWithRetry(
    _ request: URLRequest,
    client: any ProviderHTTPClient = DefaultProviderHTTPClient(),
    options: FetchRetryOptions = .init(),
    signal: CancellationToken? = nil
) async throws -> ManagementHTTPResponse {
    let retryableStatuses: Set<Int> = [408, 425, 429, 500, 502, 503, 504]
    let retryLimit = options.maxRetries
    let attempts = LockedState(0)
    let effectiveSignal = CancellationToken()
    if signal?.isCancelled == true { effectiveSignal.cancel() }
    let parentMonitor = managementCancellationMonitor(parent: signal, child: effectiveSignal)
    let timeoutTask: Task<Void, Never>? = if let timeoutMs = options.timeoutMs, timeoutMs > 0 {
        Task {
            do {
                try await Task.sleep(for: .milliseconds(timeoutMs))
                effectiveSignal.cancel()
            } catch {}
        }
    } else {
        nil
    }
    defer {
        parentMonitor?.cancel()
        timeoutTask?.cancel()
    }

    return try await retryProviderRequest(
        maxRetries: retryLimit,
        maxRetryDelayMs: 0,
        signal: effectiveSignal
    ) {
        let attempt = attempts.withLock { value -> Int in
            value += 1
            return value
        }
        let attemptSignal = CancellationToken()
        let attemptTimeoutTask: Task<Void, Never>? = if let timeout = options.attemptTimeoutMs, timeout > 0 {
            Task {
                do {
                    try await Task.sleep(for: .milliseconds(timeout))
                    attemptSignal.cancel()
                } catch {}
            }
        } else { nil }
        defer { attemptTimeoutTask?.cancel() }
        do {
            let response = try await retryProviderRequest(maxRetries: 0, signal: attemptSignal) {
                let response = try await client.send(request)
                var body = Data()
                for try await chunk in response.body { body.append(chunk) }
                return ManagementHTTPResponse(statusCode: response.statusCode, headers: response.headers, body: body)
            }
            if options.retryOnStatus,
               retryableStatuses.contains(response.statusCode),
               attempt <= retryLimit {
                throw StreamError.providerRequest(
                    // A nil status lets the shared provider policy retry every management
                    // status above, including 425.
                    statusCode: nil,
                    headers: ["retry-after-ms": "0"],
                    message: "HTTP \(response.statusCode)"
                )
            }
            return ManagementHTTPResponse(
                statusCode: response.statusCode,
                headers: response.headers,
                body: response.body
            )
        } catch {
            if effectiveSignal.isCancelled || Task.isCancelled {
                throw StreamError.requestAborted
            }
            if !attemptSignal.isCancelled {
                if (error as? URLError)?.code == .cancelled || error is CancellationError { throw error }
                if case .requestAborted = error as? StreamError, options.timeoutMs == nil { throw error }
            }
            if attempt <= retryLimit {
                throw StreamError.providerRequest(
                    statusCode: nil,
                    headers: ["retry-after-ms": "0"],
                    message: error.localizedDescription
                )
            }
            throw error
        }
    }
}

private func managementCancellationMonitor(
    parent: CancellationToken?,
    child: CancellationToken
) -> Task<Void, Never>? {
    guard let parent else { return nil }
    return Task {
        do {
            while true {
                try await abortableSleep(ms: 60_000, signal: parent)
            }
        } catch {
            child.cancel()
        }
    }
}

/// Replaces a provider catalog with a credential-specific list.
public typealias PersonalizeCatalog = @Sendable ([AnyModel], RefreshModelsContext) async throws -> [AnyModel]

/// Refresh implementation for one built-in provider's pi.dev catalog.
public struct RemoteCatalogProvider: Sendable {
    public let providerId: String
    private let catalogBaseURL: String
    private let localGeneratedAt: Double?
    private let httpClient: any ProviderHTTPClient
    private let now: @Sendable () -> Double
    private let personalize: PersonalizeCatalog?
    private let builtinModels: @Sendable () -> [AnyModel]
    private let updateOverlay: @Sendable ([AnyModel]) -> Void

    public init(
        providerId: String,
        catalogBaseURL: String = "https://pi.dev",
        localGeneratedAt: Double? = getBuiltinModelDataGeneratedAt(),
        httpClient: any ProviderHTTPClient = DefaultProviderHTTPClient(),
        now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 * 1_000 },
        builtinModels: @escaping @Sendable () -> [AnyModel] = { [] },
        personalize: PersonalizeCatalog? = nil,
        updateOverlay: @escaping @Sendable ([AnyModel]) -> Void
    ) {
        self.providerId = providerId
        self.catalogBaseURL = catalogBaseURL
        self.localGeneratedAt = localGeneratedAt
        self.httpClient = httpClient
        self.now = now
        self.builtinModels = builtinModels
        self.personalize = personalize
        self.updateOverlay = updateOverlay
    }

    public func refresh(_ context: RefreshModelsContext) async throws {
        if let personalize {
            try await refreshPersonalized(context, personalize: personalize)
            return
        }
        let stored = context.stored
        let restored = remoteModels(stored).filter { $0.provider == providerId }
        guard await context.publish(ModelsPublication(update: {
            updateOverlay(restored)
        })) else { return }

        guard context.allowNetwork, !context.signal.isCancelled else { return }
        if !context.force,
           let checkedAt = stored?.checkedAt,
           stored?.lastModified != nil,
           now() - checkedAt < REMOTE_CATALOG_REFRESH_INTERVAL_MS {
            return
        }

        var request = try catalogRequest()
        if stored?.models.isEmpty == false, let etag = stored?.etag {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let response = try await fetchWithRetry(request, client: httpClient, options: .init(attemptTimeoutMs: 4_000), signal: context.signal)
        if context.signal.isCancelled { return }
        let checkedAt = now()

        if response.statusCode == 304, var stored {
            stored.checkedAt = checkedAt
            _ = await context.publish(ModelsPublication(persist: .write(stored)))
            return
        }

        if response.statusCode == 404 || response.statusCode == 501 {
            var entry = stored ?? ModelsStoreEntry(models: [AnyModel]())
            entry.checkedAt = checkedAt
            entry.lastModified = 0
            entry.etag = nil
            _ = await context.publish(ModelsPublication(persist: .write(entry)))
            return
        }

        guard (200..<300).contains(response.statusCode) else {
            var entry = stored ?? ModelsStoreEntry(models: [AnyModel]())
            entry.checkedAt = checkedAt
            guard await context.publish(ModelsPublication(persist: .write(entry))) else { return }
            throw RemoteCatalogError.requestFailed(
                providerId: providerId,
                statusCode: response.statusCode
            )
        }

        let refreshed = try parseCatalog(response.body)
        if refreshed.models.isEmpty, refreshed.entries > 0 {
            // Entries without a single decodable model mean a format change (a renamed field, a new
            // envelope), not an empty catalog: keep the cached one, throttled like a failure.
            var entry = stored ?? ModelsStoreEntry(models: [AnyModel]())
            entry.checkedAt = checkedAt
            guard await context.publish(ModelsPublication(persist: .write(entry))) else { return }
            throw RemoteCatalogError.invalidCatalog(providerId)
        }
        let entry = ModelsStoreEntry(
            models: mergeModels(baseline: [], dynamic: refreshed.models),
            lastModified: header("last-modified", in: response.headers)
                .flatMap(parseHTTPDate)
                .map { $0.timeIntervalSince1970 * 1_000 } ?? 0,
            checkedAt: checkedAt,
            // Without a validator, a client that can decode the skipped entries gets a full response instead of a 304.
            etag: refreshed.skipped == 0 ? header("etag", in: response.headers) : nil
        )
        if context.signal.isCancelled { return }
        let published = remoteModels(entry)
        _ = await context.publish(ModelsPublication(persist: .write(entry), update: {
            updateOverlay(published)
        }))
    }

    private func refreshPersonalized(
        _ context: RefreshModelsContext,
        personalize: PersonalizeCatalog
    ) async throws {
        // A saved personalized list is complete, even when older than the built-in data.
        let restored = migrateOpenRouterChatImages((context.stored?.models ?? []).filter { $0.provider == providerId })
        guard await context.publish(ModelsPublication(update: {
            updateOverlay(restored)
        })) else { return }
        guard context.allowNetwork, !context.signal.isCancelled else { return }

        // Always get a body. The saved body is personalized and cannot back a public validator.
        let response = try await fetchWithRetry(
            catalogRequest(), client: httpClient,
            options: .init(attemptTimeoutMs: 4_000), signal: context.signal
        )
        if context.signal.isCancelled { return }
        var remote: [AnyModel] = []
        if response.statusCode != 404 && response.statusCode != 501 {
            guard (200..<300).contains(response.statusCode) else {
                throw RemoteCatalogError.requestFailed(providerId: providerId, statusCode: response.statusCode)
            }
            let catalog = try parseCatalog(response.body, personalized: true)
            if catalog.models.isEmpty, catalog.entries > 0 {
                throw RemoteCatalogError.invalidCatalog(providerId)
            }
            let lastModified = header("last-modified", in: response.headers)
                .flatMap(parseHTTPDate).map { $0.timeIntervalSince1970 * 1_000 } ?? 0
            let newer = remoteModels(ModelsStoreEntry(models: catalog.models, lastModified: lastModified))
            remote = migrateOpenRouterChatImages(newer)
        }
        let personalized = try await personalize(
            mergeModels(baseline: builtinModels(), dynamic: remote), context
        )
        if context.signal.isCancelled { return }
        _ = await context.publish(ModelsPublication(
            persist: .write(ModelsStoreEntry(models: personalized, checkedAt: now())),
            update: { updateOverlay(personalized) }
        ))
    }

    private func catalogRequest() throws -> URLRequest {
        let encodedProvider = providerId.addingPercentEncoding(
            withAllowedCharacters: CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        ) ?? providerId
        let trimmedBase = catalogBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var components = URLComponents(string: "\(trimmedBase)/api/models/providers/\(encodedProvider)")
        components?.queryItems = [URLQueryItem(name: "types", value: "chat,image,classifier")]
        guard let url = components?.url else {
            throw RemoteCatalogError.invalidBaseURL(catalogBaseURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(formatUserAgent(identity: ClientIdentity(userAgent: .detailed, version: VERSION)), forHTTPHeaderField: "User-Agent")
        return request
    }

    public func mergeModels(baseline: [Model], dynamic: [Model]) -> [Model] {
        orderedCatalogMerge(baseline, dynamic, key: { "chat\0" + $0.id })
    }

    public func mergeModels(baseline: [AnyModel], dynamic: [AnyModel]) -> [AnyModel] {
        orderedCatalogMerge(baseline, dynamic, key: { $0.type.rawValue + "\0" + $0.id })
    }

    private func remoteModels(_ entry: ModelsStoreEntry?) -> [AnyModel] {
        guard let entry else { return [] }
        if let localGeneratedAt,
           entry.lastModified == nil || (entry.lastModified ?? 0) <= localGeneratedAt {
            return []
        }
        return entry.models
    }

    private func parseCatalog(_ data: Data, personalized: Bool = false) throws -> (models: [AnyModel], skipped: Int, entries: Int) {
        let value = try JSONSerialization.jsonObject(with: data)
        let entries: [Any]
        if let array = value as? [Any] {
            entries = array
        } else if let object = value as? [String: Any], let models = object["models"] as? [Any] {
            entries = models
        } else if let object = value as? [String: Any] {
            entries = Array(object.values)
        } else {
            throw RemoteCatalogError.invalidCatalog(providerId)
        }

        // A shard can omit the provider. Ignore rows that name a different provider before migration.
        let providerEntries = personalized ? entries.filter { entry in
            guard let declared = (entry as? [String: Any])?["provider"] else { return true }
            return declared as? String == providerId
        } : entries
        let decoded = decodeCatalogModels(providerEntries, provider: providerId)
        // Scalars (metadata beside an id-keyed map) are not catalog entries.
        return (decoded.models, decoded.skipped, providerEntries.filter { $0 is [String: Any] || $0 is [Any] }.count)
    }
}

/// In a personalized list from 1.7, every OpenRouter image model used chat completions.
private func migrateOpenRouterChatImages(_ models: [AnyModel]) -> [AnyModel] {
    guard models.contains(where: { hasApi($0, api: .openrouterImages) }),
          !models.contains(where: { hasApi($0, api: .openrouterChatImages) }) else { return models }
    return models.map { model in
        guard case .image(let image) = model, image.api == .openrouterImages else { return model }
        return .image(ImageModel(id: image.id, name: image.name, api: .openrouterChatImages,
            provider: image.provider, baseUrl: image.baseUrl, input: image.input, output: image.output,
            cost: image.cost, headers: image.headers, inputLimits: image.inputLimits,
            rank: image.rank, label: image.label))
    }
}

/// Decodes catalog models one at a time, so an entry this build cannot read (a newer `api`
/// value, a renamed field) costs that model rather than the whole catalog.
func decodeCatalogModels(_ values: [Any], provider: String? = nil) -> (models: [AnyModel], skipped: Int) {
    let decoder = JSONDecoder()
    var skipped = 0
    let models = values.compactMap { value -> AnyModel? in
        guard var object = value as? [String: Any], object["id"] != nil else { return nil }
        if let provider {
            object["provider"] = provider
        }
        guard JSONSerialization.isValidJSONObject(object) else {
            skipped += 1
            return nil
        }
        do {
            return try decoder.decode(AnyModel.self, from: JSONSerialization.data(withJSONObject: object))
        } catch {
            skipped += 1
            logModelCatalogDebug("skipping model \(object["id"] ?? "") of \(object["provider"] ?? "unknown provider"): \(error)")
            return nil
        }
    }
    return (models, skipped)
}

func logModelCatalogDebug(_ message: String) {
    let environment = ProcessInfo.processInfo.environment
    let flag = (environment["PI_DEBUG_CATALOG"] ?? environment["PI_DEBUG"])?.lowercased()
    guard flag == "1" || flag == "true" || flag == "yes" else { return }
    FileHandle.standardError.write(Data("PI_DEBUG: \(message)\n".utf8))
}

private func header(_ name: String, in headers: [String: String]) -> String? {
    headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
}

/// Match the upstream Map: the last value wins and its first position stays fixed.
private func orderedCatalogMerge<Model>(_ baseline: [Model], _ dynamic: [Model], key: (Model) -> String) -> [Model] {
    var indices: [String: Int] = [:]
    var merged: [Model] = []
    merged.reserveCapacity(baseline.count + dynamic.count)
    for model in baseline + dynamic {
        let identifier = key(model)
        if let index = indices[identifier] {
            merged[index] = model
        } else {
            indices[identifier] = merged.count
            merged.append(model)
        }
    }
    return merged
}
