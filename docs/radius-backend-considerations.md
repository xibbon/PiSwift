# Radius Backend Support: Host Upgrade & Integration Considerations

**Applies to:** applications embedding `PiSwift` (`PiSwiftAI`, `PiSwiftCodingAgent`) or `PiSwiftTui` (`PiSwiftCodingAgentCLI`, `PiSwiftCodingAgentTui`).

## 1. Summary of Added Capabilities

- **`PiSwiftAI`**:
  - Wire APIs: `Api.piMessages` (`pi-messages`), `ImageApi.piImage` (`pi-image`), and `ClassifierApi.piDecision` (`pi-decision`) registered in `ApiRegistry`, `ImagesApiRegistry`, and `ClassifierApiRegistry`, plus `KnownProvider.radius` (`RADIUS_API_KEY`).
  - Radius configuration and OAuth: `DEFAULT_RADIUS_GATEWAY`, `normalizeRadiusGatewayUrl(_:)`, `loadRadiusGatewayConfig(...)`, `getRadiusModelsFromConfig(...)`, `getRadiusImageModelsFromConfig(...)`, `getRadiusClassifierModelsFromConfig(...)`, `getRadiusAllModelsFromConfig(...)`, `loginRadiusOAuth(...)`, `refreshRadiusOAuthToken(...)`, and `OAuthProvider.radius`.
  - Bundled catalogs (`ModelsData.swift`, `ImageModelsData.swift`, `ClassifierModelsData.swift`) now include the Radius baseline catalog (37 chat, 11 image, 7 classifier models) with zero diff for all other providers.
- **`PiSwiftCodingAgent`**:
  - `RADIUS_PROVIDER_ID`, `RADIUS_MCP_URL`, `PREFERRED_PROVIDER_IDS`, `getRadiusGatewayUrl(env:)`, `planRadiusMcpServer(providerId:agentDir:cwd:)`, `RadiusCatalogProvider`, `uploadRadiusSessionArtifact(...)`, `uploadBugReport(...)`, and `RadiusBugReportUploader`.
  - Built-in `"radius"` provider registered in `ModelRegistry` with full replacement semantics across chat, image, and classifier models, default model `deepseek-v4.1-flash`, and legacy `OAuthCredential.gatewayConfig` import.
  - Custom `models.json` `"oauth": "radius"` gateways owned per `ModelRegistry` instance (never mutating shared `AuthStorage`) with dynamic refresh source registration, catalog-authoritative `baseUrl`, `RADIUS_API_KEY` env fallback, and `ModelRegistry.loginOAuth(_:callbacks:)`.
- **`PiSwiftTui`**:
  - CLI `pi auth login radius` / `pi auth logout radius`, automatic Radius MCP configuration in global `mcp.json`, and custom `"oauth": "radius"` gateway login routed by provider ID.
  - Interactive `/login` shimmer menu (`RadiusLoginMenuComponent`), Radius preferred ordering (`radius`, then `openrouter`) and brand styling (`✦`) in `OAuthSelectorComponent`, Radius login intro text, post-login MCP server offer, and `models.first` fallback when `deepseek-v4.1-flash` is not in the org's catalog.
  - `/share` Radius artifact upload (`auto` prefers Radius when authenticated and stops on upload error without falling back to gist; `radius` requires auth; `gist` skips Radius) and `/settings` `share-destination` cycling `auto`, `gist`, `radius`.
  - `/bug` Radius upload with optional Radius attribution (or anonymous) and zip export fallback.

## 2. Host Upgrade Cautions

### 2.1 Custom Gateway Login Must Use `ModelRegistry.loginOAuth(_:callbacks:)`
Custom `models.json` `"oauth": "radius"` providers expose `LoginProviderInfo.oauth` with `OAuthProviderInfo(id: .radius, ...)` while keeping the custom gateway's provider key in `LoginProviderInfo.id` (for example `"acme-radius"`).

- **Do:** call `try await modelRegistry.loginOAuth(provider.id, callbacks: callbacks)`.
- **Do not:** call `authStorage.login(provider.oauth.id, callbacks: callbacks)` directly. Calling `AuthStorage.login(.radius, ...)` signs in to `https://radius.pi.dev` and writes the credential under `"radius"` instead of the custom gateway ID, without raising an error.

### 2.2 Direct `AuthStorage.getApiKey(_:)` on Custom Gateways
`ModelRegistry` owns the custom `"oauth": "radius"` gateway map and passes a per-call refresh hook into `AuthStorage`'s locked refresh transaction (including from `ModelRegistry.getApiKeyForProvider(_:minimumOAuthValidityMs:)` for MCP `providerToken`).

- Calling `authStorage.getApiKey("acme-radius")` directly bypasses `ModelRegistry` and has no refresh hook: it returns the stored `access` token while fresh, and returns `nil` if the token is expired or within the refresh window. Hosts resolving tokens for custom gateways should go through `ModelRegistry`.

### 2.3 iOS / Apple Mobile OAuth Login
`loginRadiusOAuth` offers both `browser` (PKCE with loopback `OAuthCallbackServer` under `canImport(Network)`) and `device-code` on Apple platforms.

- On iOS, if your host selects `"browser"`, open the auth URL in an in-app `SFSafariViewController` (or `ASWebAuthenticationSession`) so the app stays active while the loopback listener waits for the callback.
- If your host prefers not to host a loopback listener on iOS, select `"device-code"` in `callbacks.onSelect` (or offer the user the method picker).

### 2.4 Overriding `"radius"` Itself in `models.json`
Overriding the built-in `"radius"` provider ID in `models.json` with `"oauth": "radius"` and a non-default `baseUrl` suppresses the bundled `radius.pi.dev` baseline models and routes OAuth login, token refresh, and `/v1/config` catalog refresh to the overridden gateway.

- **Limit:** `/share` (`DEFAULT_RADIUS_GATEWAY`) and the built-in Radius MCP server URL (`RADIUS_MCP_URL = "https://radius.pi.dev/mcp"`) still target `radius.pi.dev` and will send the `"radius"` credential there if invoked. Use a distinct custom provider ID (e.g. `"acme-radius"`) if you want complete isolation from `radius.pi.dev`.

### 2.5 `SessionShareError.radiusUnavailable`
`SessionShareError.radiusUnavailable` is kept as a `@available(*, deprecated)` case for source compatibility. New share error paths use `SessionShareError.radiusNotAuthenticated` and `SessionShareError.radiusUploadFailed(String)`.

## 3. Intentional Divergences from Upstream `pi-mono`

1. **`ModelsStore` deletion on custom gateway repoint or removal (security hardening):** When `models.json` repoints a custom `"oauth": "radius"` gateway to a different normalized `baseUrl` (or removes it) and `ModelRegistry.refresh(_:)` runs, PiSwift clears in-memory models, marks the provider ID invalidated, and deletes its persisted `ModelsStore` entry before running refresh. If `modelsStore.delete` fails, the provider ID stays invalidated (blocking restore of stale `baseUrl` models) and the error is surfaced in `ModelsRefreshResult.errors[id]`. Upstream `pi-mono` keeps the old store entry until a network refresh overwrites it.
2. **Out of scope:** The disabled Radius 3D intro (`/radius`, `settings.radiusIntroShown`) and the experimental session relay WebSocket (`GET /v1/session-relays/<server-id>/connect`) are intentionally not ported.
