/// A Google Desktop OAuth client approved for this application's use of the AI Ultra plan.
public struct GoogleAIUltraClient: Sendable {
    public let clientId: String
    public let clientSecret: String

    public init(clientId: String, clientSecret: String) {
        self.clientId = clientId
        self.clientSecret = clientSecret
    }
}

/// Keep this value in the host registry so login and refresh use the same client.
public struct GoogleAIUltraProvider: Sendable {
    private let token: GoogleAIUltraToken
    public let auth: ProviderAuthDescriptor
    public let baseUrl = "https://generativelanguage.googleapis.com/v1beta"
    public let api = googleInteractionsApi()
    public var id: String { auth.id }
    public var name: String { auth.name }
    public var models: [Model] { getModels(provider: .googleAIUltra) }

    init(token: GoogleAIUltraToken) {
        self.token = token
        let name = "Google AI Ultra plan"
        #if os(macOS)
        let loginAvailable = true
        #else
        let loginAvailable = false
        #endif
        let oauth = OAuthProviderInfo(
            id: .googleAIUltra, name: name, available: loginAvailable, loginLabel: "Sign in with Google (AI Ultra)",
            isSubscription: true, signedInLabel: "Google AI Ultra plan connected"
        )
        self.auth = ProviderAuthDescriptor(id: oauth.id.rawValue, name: name, oauth: oauth)
    }

    public func login(_ interaction: ProviderAuthInteraction) async throws -> OAuthCredentials {
        try await token.login(interaction)
    }

    public func refresh(_ credential: OAuthCredentials, signal: CancellationToken? = nil) async throws -> OAuthCredentials {
        try await token.refresh(credential, signal: signal)
    }

    public func toAuth(_ credential: OAuthCredentials) -> (apiKey: String?, headers: ProviderHeaders) {
        (nil, ["Authorization": "Bearer \(credential.access)"])
    }
}

public func googleAIUltraProvider(client: GoogleAIUltraClient) -> GoogleAIUltraProvider {
    GoogleAIUltraProvider(token: GoogleAIUltraToken(client: client))
}
