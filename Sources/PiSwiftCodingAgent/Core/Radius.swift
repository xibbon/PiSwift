import Foundation
import PiSwiftAI

public let RADIUS_PROVIDER_ID = "radius"
public let ENV_RADIUS_GATEWAY = "PI_RADIUS_GATEWAY"

/// MCP endpoint of the gateway the built-in Radius provider signs in to.
public let RADIUS_MCP_URL = "\(normalizeRadiusGatewayUrl(DEFAULT_RADIUS_GATEWAY))/mcp"

/// Preferred partner providers, most preferred first.
public let PREFERRED_PROVIDER_IDS: [String] = [RADIUS_PROVIDER_ID, "openrouter"]

/// Whether the provider is a preferred partner.
public func isPreferredProvider(_ providerId: String) -> Bool {
    PREFERRED_PROVIDER_IDS.contains(providerId)
}

/// Radius gateway origin, honoring the `PI_RADIUS_GATEWAY` override.
public func getRadiusGatewayUrl(env: [String: String]? = nil) -> String {
    let environment = env ?? ProcessInfo.processInfo.environment
    let configured = environment[ENV_RADIUS_GATEWAY]
    if let configured, !configured.isEmpty {
        return normalizeRadiusGatewayUrl(configured)
    }
    return normalizeRadiusGatewayUrl(DEFAULT_RADIUS_GATEWAY)
}
