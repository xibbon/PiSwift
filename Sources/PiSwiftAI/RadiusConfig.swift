import Foundation
import CoreFoundation

/// Default hosted Radius gateway origin.
public let DEFAULT_RADIUS_GATEWAY = "https://radius.pi.dev"

/// One chat model entry returned by a Radius gateway's `GET /v1/config`.
public struct RadiusGatewayModel: Sendable, Codable, Equatable {
    public var id: String
    public var name: String
    public var reasoning: Bool
    public var thinkingLevelMap: ThinkingLevelMap?
    public var input: [ModelInput]
    public var cost: ModelCost
    public var contextWindow: Int
    public var maxTokens: Int
    public var inputLimits: ModelInputLimits?
    public var promptCache: ModelPromptCache?
    public var rank: Double?
    public var label: String?

    public init(
        id: String,
        name: String,
        reasoning: Bool,
        thinkingLevelMap: ThinkingLevelMap? = nil,
        input: [ModelInput],
        cost: ModelCost,
        contextWindow: Int,
        maxTokens: Int,
        inputLimits: ModelInputLimits? = nil,
        promptCache: ModelPromptCache? = nil,
        rank: Double? = nil,
        label: String? = nil
    ) {
        self.id = id
        self.name = name
        self.reasoning = reasoning
        self.thinkingLevelMap = thinkingLevelMap
        self.input = input
        self.cost = cost
        self.contextWindow = contextWindow
        self.maxTokens = maxTokens
        self.inputLimits = inputLimits
        self.promptCache = promptCache
        self.rank = rank
        self.label = label
    }
}

/// One classifier model entry returned by a Radius gateway's `GET /v1/config`.
public struct RadiusGatewayClassifierModel: Sendable, Codable, Equatable {
    public var id: String
    public var name: String
    public var input: [ModelInput]
    public var cost: ModelCost
    public var contextWindow: Int
    public var inputLimits: ModelInputLimits?
    public var rank: Double?
    public var label: String?

    public init(
        id: String,
        name: String,
        input: [ModelInput],
        cost: ModelCost,
        contextWindow: Int,
        inputLimits: ModelInputLimits? = nil,
        rank: Double? = nil,
        label: String? = nil
    ) {
        self.id = id
        self.name = name
        self.input = input
        self.cost = cost
        self.contextWindow = contextWindow
        self.inputLimits = inputLimits
        self.rank = rank
        self.label = label
    }
}

/// One image model entry returned by a Radius gateway's `GET /v1/config`.
public struct RadiusGatewayImageModel: Sendable, Codable, Equatable {
    public var id: String
    public var name: String
    public var input: [ModelInput]
    public var output: [ModelInput]
    public var cost: ModelCost
    public var inputLimits: ModelInputLimits?
    public var rank: Double?
    public var label: String?

    public init(
        id: String,
        name: String,
        input: [ModelInput],
        output: [ModelInput],
        cost: ModelCost,
        inputLimits: ModelInputLimits? = nil,
        rank: Double? = nil,
        label: String? = nil
    ) {
        self.id = id
        self.name = name
        self.input = input
        self.output = output
        self.cost = cost
        self.inputLimits = inputLimits
        self.rank = rank
        self.label = label
    }
}

/// Parsed response of a Radius gateway's `GET /v1/config` discovery endpoint.
public struct RadiusGatewayConfig: Sendable, Codable, Equatable {
    public var baseUrl: String
    public var models: [RadiusGatewayModel]
    public var decision: [RadiusGatewayClassifierModel]?
    public var images: [RadiusGatewayImageModel]?

    public init(
        baseUrl: String,
        models: [RadiusGatewayModel],
        decision: [RadiusGatewayClassifierModel]? = nil,
        images: [RadiusGatewayImageModel]? = nil
    ) {
        self.baseUrl = baseUrl
        self.models = models
        self.decision = decision
        self.images = images
    }
}

public enum RadiusConfigError: Error, LocalizedError, Sendable, Equatable {
    case invalidGatewayURL(String)
    case httpError(gateway: String, statusCode: Int, body: String)
    case invalidConfig(gateway: String)

    public var errorDescription: String? {
        switch self {
        case .invalidGatewayURL(let gateway):
            return "Invalid Radius gateway URL: \(gateway)"
        case .httpError(let gateway, let statusCode, let body):
            return "Could not load Radius config from \(gateway): \(statusCode): \(body)"
        case .invalidConfig(let gateway):
            return "Invalid Radius config from \(gateway)"
        }
    }
}

/// Normalize a Radius gateway origin: adds `https://` if scheme is absent and removes trailing slashes.
public func normalizeRadiusGatewayUrl(_ value: String) -> String {
    let hasScheme = value.range(of: #"^https?://"#, options: [.regularExpression, .caseInsensitive]) != nil
    let withScheme = hasScheme ? value : "https://\(value)"
    return withScheme.replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression)
}

/// Resolve an origin-rooted gateway path (e.g. `https://host/prefix` + `/v1/config` -> `https://host/v1/config`).
func radiusOriginURL(gateway: String, path: String) throws -> URL {
    let normalized = normalizeRadiusGatewayUrl(gateway)
    guard let base = URL(string: normalized),
          let scheme = base.scheme?.lowercased(),
          (scheme == "http" || scheme == "https"),
          let host = base.host, !host.isEmpty else {
        throw RadiusConfigError.invalidGatewayURL(gateway)
    }
    var components = URLComponents()
    components.scheme = scheme
    components.host = host
    components.port = base.port
    components.path = path.hasPrefix("/") ? path : "/\(path)"
    guard let url = components.url else {
        throw RadiusConfigError.invalidGatewayURL(gateway)
    }
    return url
}

private func radiusFiniteNumber(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    let raw = number.doubleValue
    return raw.isFinite ? raw : nil
}

private func radiusFiniteInt(_ value: Any?) -> Int? {
    guard let raw = radiusFiniteNumber(value) else { return nil }
    if raw >= Double(Int.max) { return Int.max }
    if raw <= Double(Int.min) { return Int.min }
    return Int(raw)
}

private func sanitizeModalities(_ values: [Any]) -> [ModelInput] {
    values.compactMap { ($0 as? String).flatMap(ModelInput.init(rawValue:)) }
}

private func parseRadiusModelCost(_ dict: [String: Any]) -> ModelCost {
    let tiers: [ModelCostTier]? = (dict["tiers"] as? [[String: Any]])?.compactMap { tier in
        guard let above = radiusFiniteInt(tier["inputTokensAbove"]) else { return nil }
        return ModelCostTier(
            inputTokensAbove: above,
            input: radiusFiniteNumber(tier["input"]) ?? 0,
            output: radiusFiniteNumber(tier["output"]) ?? 0,
            cacheRead: radiusFiniteNumber(tier["cacheRead"]) ?? 0,
            cacheWrite: radiusFiniteNumber(tier["cacheWrite"]) ?? 0
        )
    }
    return ModelCost(
        input: radiusFiniteNumber(dict["input"]) ?? 0,
        output: radiusFiniteNumber(dict["output"]) ?? 0,
        cacheRead: radiusFiniteNumber(dict["cacheRead"]) ?? 0,
        cacheWrite: radiusFiniteNumber(dict["cacheWrite"]) ?? 0,
        imageOutput: radiusFiniteNumber(dict["imageOutput"]),
        tiers: tiers?.isEmpty == false ? tiers : nil
    )
}

private func parseRadiusThinkingLevelMap(_ raw: Any?) -> ThinkingLevelMap? {
    guard let dict = raw as? [String: Any] else { return nil }
    var result: ThinkingLevelMap = [:]
    for (key, value) in dict {
        guard let level = ModelThinkingLevel(rawValue: key) else { continue }
        if value is NSNull {
            result[level] = .some(nil)
        } else if let text = value as? String {
            result[level] = text
        }
    }
    return result.isEmpty ? nil : result
}

private func decodeRadiusMetadata<T: Decodable>(_ raw: Any?, as type: T.Type) -> T? {
    guard let raw, JSONSerialization.isValidJSONObject(raw),
          let data = try? JSONSerialization.data(withJSONObject: raw) else { return nil }
    return try? JSONDecoder().decode(T.self, from: data)
}

private func parseRadiusGatewayClassifierModel(_ raw: Any) -> RadiusGatewayClassifierModel? {
    guard let dict = raw as? [String: Any],
          let id = dict["id"] as? String,
          let name = dict["name"] as? String,
          let inputRaw = dict["input"] as? [Any],
          let costDict = dict["cost"] as? [String: Any],
          let contextWindow = radiusFiniteInt(dict["contextWindow"]) else {
        return nil
    }
    return RadiusGatewayClassifierModel(
        id: id,
        name: name,
        input: sanitizeModalities(inputRaw),
        cost: parseRadiusModelCost(costDict),
        contextWindow: contextWindow,
        inputLimits: decodeRadiusMetadata(dict["inputLimits"], as: ModelInputLimits.self),
        rank: radiusFiniteNumber(dict["rank"]),
        label: dict["label"] as? String
    )
}

private func parseRadiusGatewayModel(_ raw: Any) -> RadiusGatewayModel? {
    guard let base = parseRadiusGatewayClassifierModel(raw),
          let dict = raw as? [String: Any],
          let reasoning = jsonBoolean(dict["reasoning"]),
          let maxTokens = radiusFiniteInt(dict["maxTokens"]) else {
        return nil
    }
    return RadiusGatewayModel(
        id: base.id,
        name: base.name,
        reasoning: reasoning,
        thinkingLevelMap: parseRadiusThinkingLevelMap(dict["thinkingLevelMap"]),
        input: base.input,
        cost: base.cost,
        contextWindow: base.contextWindow,
        maxTokens: maxTokens,
        inputLimits: base.inputLimits,
        promptCache: decodeRadiusMetadata(dict["promptCache"], as: ModelPromptCache.self),
        rank: base.rank,
        label: base.label
    )
}

private func parseRadiusGatewayImageModel(_ raw: Any) -> RadiusGatewayImageModel? {
    guard let dict = raw as? [String: Any],
          let id = dict["id"] as? String,
          let name = dict["name"] as? String,
          let inputRaw = dict["input"] as? [Any],
          let outputRaw = dict["output"] as? [Any],
          outputRaw.contains(where: { ($0 as? String) == "image" }),
          let costDict = dict["cost"] as? [String: Any] else {
        return nil
    }
    return RadiusGatewayImageModel(
        id: id,
        name: name,
        input: sanitizeModalities(inputRaw),
        output: sanitizeModalities(outputRaw),
        cost: parseRadiusModelCost(costDict),
        inputLimits: decodeRadiusMetadata(dict["inputLimits"], as: ModelInputLimits.self),
        rank: radiusFiniteNumber(dict["rank"]),
        label: dict["label"] as? String
    )
}

/// Sanitize raw JSON returned by `GET /v1/config` or stored on a legacy OAuth credential.
public func sanitizeRadiusGatewayConfig(_ raw: Any?) -> RadiusGatewayConfig? {
    guard let dict = raw as? [String: Any],
          let baseUrl = dict["baseUrl"] as? String,
          let modelsRaw = dict["models"] as? [Any] else {
        return nil
    }
    let models = modelsRaw.compactMap(parseRadiusGatewayModel)
    let decision = (dict["decision"] as? [Any]).map { $0.compactMap(parseRadiusGatewayClassifierModel) }
    let images = (dict["images"] as? [Any]).map { $0.compactMap(parseRadiusGatewayImageModel) }
    return RadiusGatewayConfig(baseUrl: baseUrl, models: models, decision: decision, images: images)
}

public func getRadiusModelsFromConfig(providerId: String, config: RadiusGatewayConfig) -> [Model] {
    config.models.map { model in
        Model(
            id: model.id,
            name: model.name,
            api: .piMessages,
            provider: providerId,
            baseUrl: config.baseUrl,
            reasoning: model.reasoning,
            input: model.input,
            cost: model.cost,
            contextWindow: model.contextWindow,
            maxTokens: model.maxTokens,
            thinkingLevelMap: model.thinkingLevelMap,
            inputLimits: model.inputLimits,
            promptCache: model.promptCache,
            rank: model.rank,
            label: model.label
        )
    }
}

public func getRadiusClassifierModelsFromConfig(
    providerId: String,
    config: RadiusGatewayConfig
) -> [ClassifierModel] {
    (config.decision ?? []).map { model in
        ClassifierModel(
            id: model.id,
            name: model.name,
            api: .piDecision,
            provider: providerId,
            baseUrl: config.baseUrl,
            input: model.input,
            cost: model.cost,
            contextWindow: model.contextWindow,
            inputLimits: model.inputLimits,
            rank: model.rank,
            label: model.label
        )
    }
}

public func getRadiusImageModelsFromConfig(
    providerId: String,
    config: RadiusGatewayConfig
) -> [ImageModel] {
    (config.images ?? []).map { model in
        ImageModel(
            id: model.id,
            name: model.name,
            api: .piImage,
            provider: providerId,
            baseUrl: config.baseUrl,
            input: model.input,
            output: model.output,
            cost: model.cost,
            inputLimits: model.inputLimits,
            rank: model.rank,
            label: model.label
        )
    }
}

public func getRadiusAllModelsFromConfig(providerId: String, config: RadiusGatewayConfig) -> [AnyModel] {
    getRadiusModelsFromConfig(providerId: providerId, config: config).map(AnyModel.chat)
        + getRadiusClassifierModelsFromConfig(providerId: providerId, config: config).map(AnyModel.classifier)
        + getRadiusImageModelsFromConfig(providerId: providerId, config: config).map(AnyModel.image)
}

public func getRadiusCredentialConfig(_ credential: OAuthCredentials?) -> RadiusGatewayConfig? {
    credential?.gatewayConfig
}

public func getRadiusModels(providerId: String, credential: OAuthCredentials?) -> [Model] {
    guard let config = getRadiusCredentialConfig(credential) else { return [] }
    return getRadiusModelsFromConfig(providerId: providerId, config: config)
}

private func truncateRadiusHttpBody(_ body: String) -> String {
    let trimmed = trimJavaScriptWhitespace(body)
    let units = trimmed.utf16
    guard units.count > 512 else { return trimmed }
    return String(decoding: units.prefix(512), as: UTF16.self) + "…"
}

/// Fetch and sanitize a Radius gateway's catalog from `GET <origin>/v1/config`.
public func loadRadiusGatewayConfig(
    gateway: String,
    apiKey: String? = nil,
    httpClient: (any ProviderHTTPClient)? = nil,
    signal: CancellationToken? = nil
) async throws -> RadiusGatewayConfig {
    let normalizedGateway = normalizeRadiusGatewayUrl(gateway)
    let url = try radiusOriginURL(gateway: normalizedGateway, path: "/v1/config")
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    if let apiKey, !apiKey.isEmpty {
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    }
    if signal?.isCancelled == true || Task.isCancelled {
        throw StreamError.requestAborted
    }
    let client = httpClient ?? DefaultProviderHTTPClient()
    let response = try await client.send(request)
    if signal?.isCancelled == true || Task.isCancelled {
        throw StreamError.requestAborted
    }
    let data = try await collectProviderHTTPBody(response.body)
    guard (200..<300).contains(response.statusCode) else {
        throw RadiusConfigError.httpError(
            gateway: normalizedGateway,
            statusCode: response.statusCode,
            body: truncateRadiusHttpBody(String(decoding: data, as: UTF8.self))
        )
    }
    let parsed = try? JSONSerialization.jsonObject(with: data)
    guard let config = sanitizeRadiusGatewayConfig(parsed) else {
        throw RadiusConfigError.invalidConfig(gateway: normalizedGateway)
    }
    return config
}
