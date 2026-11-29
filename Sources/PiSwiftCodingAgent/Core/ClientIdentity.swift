import PiSwiftAI

/// A host can read locked state here to change identity between requests.
public typealias ClientIdentityProvider = @Sendable () -> ClientIdentity?

// Upstream v1.7.0 core/client-identity.ts: provider attribution is always enabled.
public func getCodingAgentClientIdentity(_ settingsManager: SettingsManager = SettingsManager.create()) -> ClientIdentity {
    ClientIdentity(
        userAgent: .detailed,
        attribution: .value(PI_ATTRIBUTION),
        version: VERSION
    )
}
