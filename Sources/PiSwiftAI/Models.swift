import PiSwiftTelemetry
import Foundation

/// Generation timestamp for the bundled model catalog, in Unix milliseconds.
public func getBuiltinModelDataGeneratedAt() -> Double? {
    builtinModelDataGeneratedAt.map { $0 * 1_000 }
}

public func getModel(provider: KnownProvider, modelId: String) -> Model {
    guard let model = CorrectedModelsData[provider.rawValue]?[modelId] else {
        // API precondition for known-provider convenience lookup. Use the
        // string-provider overload when the provider/model pair is user input.
        fatalError("Unknown model \(modelId) for provider \(provider.rawValue)")
    }
    return model
}

public func getModel(provider: String, modelId: String) -> Model? {
    CorrectedModelsData[provider]?[modelId]
}

public func getProviders() -> [KnownProvider] {
    CorrectedModelsData.compactMap { provider, models in
        models.isEmpty ? nil : KnownProvider(rawValue: provider)
    }
}

public func getModels(provider: KnownProvider) -> [Model] {
    guard let values = CorrectedModelsData[provider.rawValue]?.values else {
        return []
    }
    return Array(values)
}

public func getModels(provider: KnownProvider, credentials: OAuthCredentials?) -> [Model] {
    let models = getModels(provider: provider)
    guard provider == .githubCopilot, let availableModelIds = credentials?.availableModelIds else {
        return models
    }
    let available = Set(availableModelIds)
    return models.filter { available.contains($0.id) }
}

@discardableResult
public func calculateCost(model: any CatalogModel, usage: inout Usage) -> UsageCost {
    let inputTokens = usage.input + usage.cacheRead + usage.cacheWrite
    var rates: any ModelCostRates = model.cost
    var matchedThreshold = -1
    for tier in model.cost.tiers ?? [] where inputTokens > tier.inputTokensAbove && tier.inputTokensAbove > matchedThreshold {
        rates = tier
        matchedThreshold = tier.inputTokensAbove
    }

    usage.cost.input = (rates.input / 1_000_000) * Double(usage.input)
    // Upstream models.ts: without a reported split, the image rate covers all output tokens.
    let imageRate = model.cost.imageOutput
    let imageTokens = imageRate == nil ? 0 : min(usage.output, usage.imageOutput ?? usage.output)
    usage.cost.output = (rates.output * Double(usage.output - imageTokens)
        + (imageRate ?? 0) * Double(imageTokens)) / 1_000_000
    usage.cost.cacheRead = (rates.cacheRead / 1_000_000) * Double(usage.cacheRead)
    let longWrite = usage.cacheWrite1h ?? 0
    let shortWrite = usage.cacheWrite - longWrite
    usage.cost.cacheWrite = (rates.cacheWrite * Double(shortWrite) + rates.input * 2 * Double(longWrite)) / 1_000_000
    // Upstream models.ts:1297-1298: the catalog estimate always replaces the total. A provider's
    // billed total is applied after this call (see applyOpenRouterReportedCost).
    usage.cost.total = usage.cost.input + usage.cost.output + usage.cost.cacheRead + usage.cost.cacheWrite
    usage.cost.totalFromProvider = false
    return usage.cost
}

private let extendedThinkingLevels: [ModelThinkingLevel] = [.off, .minimal, .low, .medium, .high, .xhigh, .max]

private enum ThinkingLevelMapLookup {
    case missing
    case unsupported
    case mapped(String)
}

private func lookupThinkingLevelMap(_ map: ThinkingLevelMap?, level: ModelThinkingLevel) -> ThinkingLevelMapLookup {
    guard let map else { return .missing }
    switch map[level] {
    case nil:
        return .missing
    case .some(nil):
        return .unsupported
    case .some(.some(let value)):
        return .mapped(value)
    }
}

private func inferredThinkingLevelMap(model: Model) -> ThinkingLevelMap? {
    let id = model.id.lowercased()
    if id.contains("gpt-5.2") || id.contains("gpt-5.3") {
        return [.xhigh: "xhigh"]
    }
    if id.contains("gpt-5.5") {
        return [.minimal: "low", .xhigh: "xhigh"]
    }
    if model.provider != "azure" && isDeepSeekV4Pro(model) {
        return [.xhigh: "max"]
    }
    if model.api == .anthropicMessages || model.api == .bedrockConverseStream {
        if id.contains("opus-4-6") || id.contains("opus-4.6")
            || id.contains("opus-4-7") || id.contains("opus-4.7") {
            return [.xhigh: "xhigh"]
        }
    }
    return nil
}

private func isDeepSeekV4Pro(_ model: Model) -> Bool {
    let id = model.id.lowercased()
    let name = model.name.lowercased()
    return (id.contains("deepseek") || name.contains("deepseek")) &&
        (id.contains("v4-pro") || id.contains("v4.pro") || name.contains("v4 pro"))
}

private func effectiveThinkingLevelMap(model: Model) -> ThinkingLevelMap? {
    guard var map = model.thinkingLevelMap else {
        return inferredThinkingLevelMap(model: model)
    }
    if model.provider != "azure" && isDeepSeekV4Pro(model) {
        map[.xhigh] = "max"
    }
    return map
}

public func getSupportedThinkingLevels(_ model: Model) -> [ModelThinkingLevel] {
    if !model.reasoning {
        return [.off]
    }

    let map = effectiveThinkingLevelMap(model: model)
    return extendedThinkingLevels.filter { level in
        switch lookupThinkingLevelMap(map, level: level) {
        case .unsupported:
            return false
        case .missing:
            return level != .xhigh && level != .max
        case .mapped:
            return true
        }
    }
}

public func clampThinkingLevel(model: Model, requested level: ModelThinkingLevel) -> ModelThinkingLevel {
    let availableLevels = getSupportedThinkingLevels(model)
    if availableLevels.contains(level) {
        return level
    }

    guard let requestedIndex = extendedThinkingLevels.firstIndex(of: level) else {
        return availableLevels.first ?? .off
    }

    for candidate in extendedThinkingLevels[requestedIndex...] {
        if availableLevels.contains(candidate) {
            return candidate
        }
    }

    if requestedIndex > 0 {
        for candidate in extendedThinkingLevels[..<requestedIndex].reversed() {
            if availableLevels.contains(candidate) {
                return candidate
            }
        }
    }

    return availableLevels.first ?? .off
}

public func clampThinkingLevel(model: Model, requested level: ThinkingLevel?) -> ThinkingLevel? {
    guard let level else { return nil }
    return clampThinkingLevel(model: model, requested: ModelThinkingLevel(level)).thinkingLevel
}

public func mappedThinkingLevel(model: Model, level: ThinkingLevel) -> String? {
    let map = effectiveThinkingLevelMap(model: model)
    switch lookupThinkingLevelMap(map, level: ModelThinkingLevel(level)) {
    case .mapped(let value):
        return value
    case .missing, .unsupported:
        return nil
    }
}

public func mappedOffThinkingLevel(model: Model) -> String? {
    let map = effectiveThinkingLevelMap(model: model)
    switch lookupThinkingLevelMap(map, level: .off) {
    case .mapped(let value):
        return value
    case .missing:
        return "none"
    case .unsupported:
        return nil
    }
}

public func supportsXhigh(model: Model) -> Bool {
    getSupportedThinkingLevels(model).contains(.xhigh)
}

public func modelsAreEqual(_ a: Model?, _ b: Model?) -> Bool {
    guard let a, let b else { return false }
    return a.id == b.id && a.provider == b.provider
}

public struct OpenAIOptions: Sendable {
    public var env: [String: String]?
    public var apiKey: String?
    public var maxTokens: Int?
    public var temperature: Double?
    public var signal: CancellationToken?
    public var telemetry: (any TelemetrySpan)?
    public var identity: ClientIdentity?

    public init(env: [String: String]? = nil, apiKey: String? = nil, maxTokens: Int? = nil, temperature: Double? = nil, signal: CancellationToken? = nil, telemetry: (any TelemetrySpan)? = nil, identity: ClientIdentity? = nil) {
        self.env = env
        self.apiKey = apiKey
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.signal = signal
        self.telemetry = telemetry
        self.identity = identity
    }
}
