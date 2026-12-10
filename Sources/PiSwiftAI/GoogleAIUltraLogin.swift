import Foundation

extension GoogleAIUltraToken {
    func login(_ interaction: ProviderAuthInteraction) async throws -> OAuthCredentials {
        #if canImport(Network)
        try throwIfOAuthCancelled(interaction.signal)
        let pkce = try generatePKCE()
        let state = randomToken(32)
        let nonce = randomToken(32)
        let key = try createKey()
        // The browser completes the exchange on the listener's task. Stop it if the caller leaves the race.
        let exchangeSignal = CancellationToken()
        let removeCancellation = interaction.signal?.onCancel { exchangeSignal.cancel() }
        defer {
            removeCancellation?()
            exchangeSignal.cancel()
        }

        @Sendable func finish(_ code: String, redirectUri: String) async throws -> OAuthCredentials {
            await interaction.notify(.progress("Finishing sign-in..."))
            return try await exchange(
                code: code, verifier: pkce.verifier, redirectUri: redirectUri, nonce: nonce,
                key: key, signal: exchangeSignal
            )
        }

        let server = try await OAuthCallbackServer<OAuthCredentials>.start(
            providerName: "Google AI Ultra plan", host: "127.0.0.1", port: 0,
            path: "/oauth2callback", state: state, signal: interaction.signal, timeoutMs: 600_000
        ) { components, redirectUri in
            guard let code = components.oauthQueryValue("code"), !code.isEmpty else {
                throw OAuthError.missingAuthorizationCode
            }
            return try await finish(code, redirectUri: redirectUri)
        }
        let redirectUri = await server.redirectUri()
        do {
            let params = googleAIUltraForm([
                ("client_id", client.clientId), ("redirect_uri", redirectUri), ("response_type", "code"),
                ("scope", "openid email profile \(Self.quotaScope)"), ("code_challenge", pkce.challenge),
                ("code_challenge_method", "S256"), ("state", state), ("nonce", nonce),
            ])
            await interaction.notify(.authURL(OAuthAuthInfo(url: "https://accounts.google.com/o/oauth2/v2/auth?\(params)")))
            await interaction.notify(.info(
                message: "Requests on the Google AI Ultra plan follow Google's Unpaid Services terms: Google may log and review prompts and responses.",
                links: [AuthInfoLink(url: "https://ai.google.dev/gemini-api/terms#unpaid-services", label: "Unpaid Services terms")]
            ))
            let result = try await waitForCallbackOrManualInput(callback: server) {
                try await interaction.prompt(.manualCode(
                    message: "Continue with Google in your browser. If the browser is on another machine, paste the final URL from its address bar here:",
                    placeholder: redirectUri
                ))
            }
            let credential: OAuthCredentials
            switch result {
            case .callback(let value):
                credential = value
            case .manual(let input):
                let code = try googleAIUltraPastedCode(input, state: state)
                credential = try await finish(code, redirectUri: redirectUri)
            }
            await server.close()
            return credential
        } catch {
            await server.close()
            throw error
        }
        #else
        throw OAuthError.unsupportedPlatform("Network framework not available")
        #endif
    }
}

private func googleAIUltraPastedCode(_ input: String, state: String) throws -> String {
    guard let url = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
          url.scheme != nil, url.url != nil else { throw URLError(.badURL) }
    guard url.oauthQueryValue("state") == state else {
        throw OAuthCallbackFailure(message: "Sign-in state mismatch")
    }
    if let error = url.oauthQueryValue("error"), !error.isEmpty {
        if error == "access_denied" { throw OAuthCallbackFailure(message: "Sign-in was canceled") }
        throw OAuthCallbackFailure(message: "Google sign-in failed: \(error)")
    }
    guard let code = url.oauthQueryValue("code"), !code.isEmpty else { throw OAuthError.missingAuthorizationCode }
    return code
}
