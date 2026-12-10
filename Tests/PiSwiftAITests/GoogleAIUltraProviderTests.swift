import Foundation
import Testing
@testable import PiSwiftAI

private let ultraTestClient = GoogleAIUltraClient(
    clientId: "test-client.apps.googleusercontent.com", clientSecret: "test-secret"
)

@Suite struct GoogleAIUltraProviderTests {
    @Test func hostClientEnablesOnlyItsProvider() throws {
        let provider = googleAIUltraProvider(client: ultraTestClient)
        let oauth = try #require(provider.auth.oauth)
        #expect(provider.id == "google-ai-ultra" && provider.name == "Google AI Ultra plan")
        #expect(provider.api.api == .googleInteractions)
        #expect(provider.baseUrl == "https://generativelanguage.googleapis.com/v1beta")
        #expect(provider.auth.apiKey == nil)
        #expect(oauth.id == .googleAIUltra && oauth.name == provider.name)
        #expect(oauth.isSubscription && oauth.loginLabel == "Sign in with Google (AI Ultra)")
        #expect(oauth.signedInLabel == "Google AI Ultra plan connected")
        let defaults = getOAuthProviders()
        #expect(defaults.count == 8 && !defaults.contains { $0.id == .googleAIUltra })
        #expect(getBuiltinProviderAuth(provider.id) == nil)
    }

    @Test func loginAvailabilityMatchesPlatform() throws {
        let oauth = try #require(googleAIUltraProvider(client: ultraTestClient).auth.oauth)
        #if os(macOS)
        #expect(oauth.available)
        #else
        #expect(!oauth.available)
        #endif
    }

    @Test(arguments: [nil, "", "Connected"] as [String?])
    func signedInLabelSurvivesDescriptor(_ label: String?) throws {
        var info = OAuthProviderInfo(id: .openAI, name: "OpenAI", available: true)
        #expect(info.signedInLabel == nil)
        info.signedInLabel = label
        let descriptor = ProviderAuthDescriptor(id: info.id.rawValue, name: info.name, oauth: info)
        let oauth = try #require(descriptor.oauth)
        #expect(oauth.signedInLabel == label)
    }

    @Test func roundTripsLegacyCredentialsAndProofFields() throws {
        let legacyJSON = #"{"refresh":"refresh","access":"access","expires":1234}"#
        let legacy = try JSONDecoder().decode(OAuthCredentials.self, from: Data(legacyJSON.utf8))
        var signed = legacy
        signed.type = "oauth"
        signed.dpopKey = ["kty": "EC", "crv": "P-256", "x": "x", "y": "y", "d": "d"].mapValues(AnyCodable.init)
        var refreshed = signed
        refreshed.dpopNonce = "nonce"
        #expect(signed != legacy && refreshed != signed)
        var otherKey = signed
        otherKey.dpopKey?["d"] = AnyCodable("other")
        #expect(otherKey != signed)
        for credential in [legacy, signed, refreshed] {
            let data = try JSONEncoder().encode(credential)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            var keys = Set(["refresh", "access", "expires"])
            if credential.type != nil { keys.formUnion(["type", "dpopKey"]) }
            if credential.dpopNonce != nil { keys.insert("dpopNonce") }
            #expect(Set(json.keys) == keys)
            #expect(try JSONDecoder().decode(OAuthCredentials.self, from: data) == credential)
        }
    }
}

private struct UltraInferenceClient: ProviderHTTPClient {
    let request = LockedState<URLRequest?>(nil)

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        self.request.withLock { $0 = request }
        let done = #"data: {"event_type":"interaction.completed","interaction":{"status":"completed"}}"#
        return ProviderHTTPResponse(statusCode: 200, body: Data(done.utf8))
    }
}

extension ApiRegistryTests {
    @Test func ultraRequestAuthThroughStreamSimple() async throws {
        let provider = googleAIUltraProvider(client: ultraTestClient)
        let credential = OAuthCredentials(refresh: "refresh", access: "plan-access", expires: 0)
        let auth = provider.toAuth(credential)
        #expect(auth.apiKey == nil && auth.headers == ["Authorization": "Bearer plan-access"])
        #expect(try await getOAuthApiKey(provider: .googleAIUltra, credentials: [provider.id: credential]) == nil)
        let client = UltraInferenceClient()
        let options = SimpleStreamOptions(identity: ClientIdentity(userAgent: .custom("example/1.0")),
            apiKey: auth.apiKey, httpClient: client, headers: auth.headers)
        let result = try await streamSimple(model: interactionsModel, context: Context(messages: []), options: options).result()
        #expect(result.stopReason == .stop)
        let request = try #require(client.request.withLock { $0 })
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer plan-access")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "example/1.0")
        #expect(request.value(forHTTPHeaderField: "DPoP") == nil)
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == nil && request.url?.query == nil)
    }
}
