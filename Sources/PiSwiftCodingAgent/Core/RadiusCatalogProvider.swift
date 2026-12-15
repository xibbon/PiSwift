import Foundation
import PiSwiftAI

/// Dynamic catalog refresh implementation for a Radius gateway (`GET <gateway>/v1/config`).
/// Unlike `RemoteCatalogProvider` (`pi.dev`), a published Radius catalog **replaces** any
/// bundled baseline rather than overlaying it, because organization owners can disable models.
public struct RadiusCatalogProvider: Sendable {
    public let providerId: String
    private let gateway: String
    private let httpClient: any ProviderHTTPClient
    private let now: @Sendable () -> Double
    private let readStoredOAuthCredential: @Sendable () -> OAuthCredential?
    private let isInvalidated: @Sendable () -> Bool
    private let replaceCatalog: @Sendable ([AnyModel]) -> Void

    public init(
        providerId: String,
        gateway: String = DEFAULT_RADIUS_GATEWAY,
        httpClient: any ProviderHTTPClient = DefaultProviderHTTPClient(),
        now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 * 1_000 },
        readStoredOAuthCredential: @escaping @Sendable () -> OAuthCredential? = { nil },
        isInvalidated: @escaping @Sendable () -> Bool = { false },
        replaceCatalog: @escaping @Sendable ([AnyModel]) -> Void
    ) {
        self.providerId = providerId
        self.gateway = normalizeRadiusGatewayUrl(gateway)
        self.httpClient = httpClient
        self.now = now
        self.readStoredOAuthCredential = readStoredOAuthCredential
        self.isInvalidated = isInvalidated
        self.replaceCatalog = replaceCatalog
    }

    public func refresh(_ context: RefreshModelsContext) async throws {
        let invalidated = isInvalidated()
        let stored = invalidated ? nil : context.stored

        if let stored {
            let restored = stored.models.filter { $0.provider == providerId }
            guard await context.publish(ModelsPublication(update: {
                replaceCatalog(restored)
            })) else { return }
        }

        // Import catalogs cached on legacy pre-ModelsStore OAuth credentials.
        if stored == nil, !invalidated, let oauth = readStoredOAuthCredential(),
           let legacyConfig = oauth.gatewayConfig {
            let legacy = getRadiusModelsFromConfig(providerId: providerId, config: legacyConfig).map(AnyModel.chat)
            if !legacy.isEmpty {
                guard await context.publish(ModelsPublication(
                    persist: .write(ModelsStoreEntry(models: legacy, checkedAt: now())),
                    update: {
                        replaceCatalog(legacy)
                    }
                )) else { return }
            }
        }

        guard context.allowNetwork, !context.signal.isCancelled else { return }
        let config = try await loadRadiusGatewayConfig(
            gateway: gateway,
            apiKey: context.credential,
            httpClient: httpClient,
            signal: context.signal
        )
        if context.signal.isCancelled { return }
        let refreshed = getRadiusAllModelsFromConfig(providerId: providerId, config: config)
        _ = await context.publish(ModelsPublication(
            persist: .write(ModelsStoreEntry(models: refreshed, checkedAt: now())),
            update: {
                replaceCatalog(refreshed)
            }
        ))
    }
}
