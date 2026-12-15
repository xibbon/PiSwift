import Foundation

/// Function type for streaming with full options.
public typealias ApiStreamFunction = @Sendable (Model, TranscriptContext, StreamOptions?) -> AssistantMessageEventStream

/// Function type for streaming with simple options.
public typealias ApiStreamSimpleFunction = @Sendable (Model, TranscriptContext, SimpleStreamOptions?) -> AssistantMessageEventStream

public typealias ApiFetchDeferredFunction = @Sendable (Model, DeferredHandle, DeferredFetchOptions?) -> AssistantMessageEventStream
public typealias ApiCancelDeferredFunction = @Sendable (Model, DeferredHandle, DeferredCancelOptions?) async throws -> Void

/// A registered API provider with stream functions.
public struct ApiProvider: Sendable {
    public let api: Api
    public let stream: ApiStreamFunction
    public let streamSimple: ApiStreamSimpleFunction
    public let fetchDeferred: ApiFetchDeferredFunction?
    public let cancelDeferred: ApiCancelDeferredFunction?

    public init(
        api: Api,
        stream: @escaping ApiStreamFunction,
        streamSimple: @escaping ApiStreamSimpleFunction,
        fetchDeferred: ApiFetchDeferredFunction? = nil,
        cancelDeferred: ApiCancelDeferredFunction? = nil,
        identity: ClientIdentity? = nil
    ) {
        self.api = api
        if let identity {
            self.stream = { model, context, options in
                stream(model, context, withClientIdentity(options ?? StreamOptions(), identity))
            }
            self.streamSimple = { model, context, options in
                streamSimple(model, context, withClientIdentity(options ?? SimpleStreamOptions(), identity))
            }
            if let fetchDeferred {
                self.fetchDeferred = { model, handle, options in
                    fetchDeferred(model, handle, withClientIdentity(options ?? DeferredFetchOptions(), identity))
                }
            } else {
                self.fetchDeferred = nil
            }
            if let cancelDeferred {
                self.cancelDeferred = { model, handle, options in
                    try await cancelDeferred(model, handle, withClientIdentity(options ?? DeferredCancelOptions(), identity))
                }
            } else {
                self.cancelDeferred = nil
            }
        } else {
            self.stream = stream
            self.streamSimple = streamSimple
            self.fetchDeferred = fetchDeferred
            self.cancelDeferred = cancelDeferred
        }
    }
}

/// Add a request default without changing registration or provider operations.
public func withClientIdentity(_ provider: ApiProvider, _ identity: ClientIdentity) -> ApiProvider {
    ApiProvider(api: provider.api, stream: provider.stream, streamSimple: provider.streamSimple,
                fetchDeferred: provider.fetchDeferred, cancelDeferred: provider.cancelDeferred, identity: identity)
}

/// Internal registration entry with optional source ID for grouping.
private struct RegisteredApiProvider: Sendable {
    let provider: ApiProvider
    let sourceId: String?
}

/// Thread-safe registry for API providers.
///
/// SAFETY: all mutable provider storage is accessed only while holding `lock`;
/// registered providers and source identifiers are value-typed `Sendable`.
public final class ApiProviderRegistry: @unchecked Sendable {
    public static let shared = ApiProviderRegistry()

    private let lock = NSLock()
    private var providers: [Api: RegisteredApiProvider] = [:]

    private init() {}

    /// Register an API provider.
    /// - Parameters:
    ///   - provider: The provider to register
    ///   - sourceId: Optional identifier for grouping (used for unregistration)
    public func register(_ provider: ApiProvider, sourceId: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        providers[provider.api] = RegisteredApiProvider(provider: provider, sourceId: sourceId)
    }

    /// Get a provider by API type.
    public func get(_ api: Api) -> ApiProvider? {
        lock.lock()
        defer { lock.unlock() }
        return providers[api]?.provider
    }

    /// Get all registered providers.
    public func all() -> [ApiProvider] {
        lock.lock()
        defer { lock.unlock() }
        return providers.values.map { $0.provider }
    }

    /// Unregister all providers with the given source ID.
    public func unregister(sourceId: String) {
        lock.lock()
        defer { lock.unlock() }
        providers = providers.filter { $0.value.sourceId != sourceId }
    }

    /// Clear all registered providers.
    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        providers.removeAll()
    }

    /// Check if a provider is registered for the given API.
    public func has(_ api: Api) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return providers[api] != nil
    }
}

/// Register an API provider globally.
public func registerApiProvider(_ provider: ApiProvider, sourceId: String? = nil) {
    ApiProviderRegistry.shared.register(provider, sourceId: sourceId)
}

/// Get a provider by API type.
public func getApiProvider(_ api: Api) -> ApiProvider? {
    ApiProviderRegistry.shared.get(api)
}

/// Get all registered providers.
public func getApiProviders() -> [ApiProvider] {
    ApiProviderRegistry.shared.all()
}

/// Unregister all providers with the given source ID.
public func unregisterApiProviders(sourceId: String) {
    ApiProviderRegistry.shared.unregister(sourceId: sourceId)
}

/// Clear all registered providers.
public func clearApiProviders() {
    ApiProviderRegistry.shared.clear()
}

func googleInteractionsApi() -> ApiProvider {
    ApiProvider(
        api: .googleInteractions,
        stream: { model, context, options in
            streamGoogleInteractions(model: model, context: context, options: GoogleInteractionsOptions(options ?? StreamOptions()))
        },
        streamSimple: streamSimpleGoogleInteractions
    )
}

func piMessagesApi() -> ApiProvider {
    ApiProvider(
        api: .piMessages,
        stream: { model, context, options in
            var providerOptions = PiMessagesOptions(options ?? StreamOptions())
            providerOptions.apiKey = providerOptions.apiKey ?? getEnvApiKey(provider: model.provider, env: providerOptions.env)
            return streamPiMessages(model: model, context: context, options: providerOptions)
        },
        streamSimple: streamSimplePiMessages
    )
}

/// Defaults for Anthropic Messages. An explicit request option takes precedence.
public struct AnthropicMessagesSettings: Sendable {
    public var claudeCodeToolNames: Bool?

    public init(claudeCodeToolNames: Bool? = nil) {
        self.claudeCodeToolNames = claudeCodeToolNames
    }

    func stream(model: Model, context: TranscriptContext, options: AnthropicOptions) -> AssistantMessageEventStream {
        var request = options
        request.claudeCodeToolNames = options.claudeCodeToolNames ?? claudeCodeToolNames
        return streamAnthropic(model: model, context: context, options: request)
    }
}

/// Apply the same defaults to full and simple Anthropic Messages requests.
public func anthropicMessagesApi(settings: AnthropicMessagesSettings = .init()) -> ApiProvider {
    ApiProvider(
        api: .anthropicMessages,
        stream: { model, context, options in
            let apiKey = options?.apiKey ?? getEnvApiKey(provider: model.provider, env: options?.env) ?? ""
            let providerOptions = AnthropicOptions(
                env: options?.env,
                temperature: options?.temperature,
                maxTokens: options?.maxTokens,
                signal: options?.signal,
                telemetry: options?.telemetry,
                identity: options?.identity,
                apiKey: apiKey,
                httpClient: options?.httpClient,
                cacheRetention: options?.cacheRetention,
                sessionId: options?.sessionId,
                disableContinuation: options?.disableContinuation,
                metadata: options?.metadata,
                headers: options?.headers,
                onPayload: options?.onPayload,
                onResponse: options?.onResponse,
                onProviderStreamEvent: options?.onProviderStreamEvent,
                timeoutMs: options?.timeoutMs,
                maxRetries: options?.maxRetries,
                maxRetryDelayMs: options?.maxRetryDelayMs
            )
            return settings.stream(model: model, context: context, options: providerOptions)
        },
        streamSimple: { model, context, options in
            let apiKey = options?.apiKey ?? getEnvApiKey(provider: model.provider, env: options?.env) ?? ""
            let providerOptions = mapAnthropicSimpleOptions(model: model, context: context, options: options, apiKey: apiKey)
            return settings.stream(model: model, context: context, options: providerOptions)
        }
    )
}

/// Register all built-in providers.
public func registerBuiltInProviders() {
    registerApiProvider(anthropicMessagesApi(), sourceId: "built-in")

    registerApiProvider(ApiProvider(
        api: .openAICompletions,
        stream: { model, context, options in
            let apiKey = options?.apiKey ?? getEnvApiKey(provider: model.provider, env: options?.env) ?? ""
            let providerOptions = OpenAICompletionsOptions(
                env: options?.env,
                temperature: options?.temperature,
                samplingParams: options?.samplingParams,
                maxTokens: options?.maxTokens,
                signal: options?.signal,
                telemetry: options?.telemetry,
                identity: options?.identity,
                apiKey: apiKey,
                httpClient: options?.httpClient,
                cacheRetention: options?.cacheRetention,
                sessionId: options?.sessionId,
                headers: options?.headers,
                onPayload: options?.onPayload,
                onResponse: options?.onResponse,
                onProviderStreamEvent: options?.onProviderStreamEvent,
                timeoutMs: options?.timeoutMs,
                maxRetries: options?.maxRetries,
                maxRetryDelayMs: options?.maxRetryDelayMs,
                azureApiVersion: options?.azureApiVersion,
                azureResourceName: options?.azureResourceName,
                azureBaseUrl: options?.azureBaseUrl,
                azureDeploymentName: options?.azureDeploymentName
            )
            return streamOpenAICompletions(model: model, context: context, options: providerOptions)
        },
        streamSimple: { model, context, options in
            let apiKey = options?.apiKey ?? getEnvApiKey(provider: model.provider, env: options?.env) ?? ""
            let providerOptions = mapOpenAICompletionsSimpleOptions(model: model, options: options, apiKey: apiKey)
            return streamOpenAICompletions(model: model, context: context, options: providerOptions)
        }
    ), sourceId: "built-in")

    registerApiProvider(ApiProvider(
        api: .openAIResponses,
        stream: { model, context, options in
            let apiKey = options?.apiKey ?? getEnvApiKey(provider: model.provider, env: options?.env) ?? ""
            let providerOptions = OpenAIResponsesOptions(
                env: options?.env,
                temperature: options?.temperature,
                samplingParams: options?.samplingParams,
                maxTokens: options?.maxTokens,
                signal: options?.signal,
                telemetry: options?.telemetry,
                identity: options?.identity,
                apiKey: apiKey,
                httpClient: options?.httpClient,
                cacheRetention: options?.cacheRetention,
                sessionId: options?.sessionId,
                transport: options?.transport,
                headers: options?.headers,
                onPayload: options?.onPayload,
                onResponse: options?.onResponse,
                onProviderStreamEvent: options?.onProviderStreamEvent,
                timeoutMs: options?.timeoutMs,
                maxRetries: options?.maxRetries,
                maxRetryDelayMs: options?.maxRetryDelayMs,
                websocketConnectTimeoutMs: options?.websocketConnectTimeoutMs
            )
            return streamOpenAIResponses(model: model, context: context, options: providerOptions)
        },
        streamSimple: { model, context, options in
            let apiKey = options?.apiKey ?? getEnvApiKey(provider: model.provider, env: options?.env) ?? ""
            let providerOptions = mapOpenAIResponsesSimpleOptions(model: model, options: options, apiKey: apiKey)
            return streamOpenAIResponses(model: model, context: context, options: providerOptions)
        }
    ), sourceId: "built-in")

    registerApiProvider(ApiProvider(
        api: .openAICodexResponses,
        stream: { model, context, options in
            let apiKey = options?.apiKey ?? getEnvApiKey(provider: model.provider, env: options?.env) ?? ""
            let providerOptions = OpenAICodexResponsesOptions(
                env: options?.env,
                temperature: options?.temperature,
                maxTokens: options?.maxTokens,
                signal: options?.signal,
                telemetry: options?.telemetry,
                identity: options?.identity,
                apiKey: apiKey,
                httpClient: options?.httpClient,
                cacheRetention: options?.cacheRetention,
                sessionId: options?.sessionId,
                transport: options?.transport,
                headers: options?.headers,
                onPayload: options?.onPayload,
                onResponse: options?.onResponse,
                onProviderStreamEvent: options?.onProviderStreamEvent,
                timeoutMs: options?.timeoutMs,
                maxRetries: options?.maxRetries,
                maxRetryDelayMs: options?.maxRetryDelayMs,
                websocketConnectTimeoutMs: options?.websocketConnectTimeoutMs
            )
            return streamOpenAICodexResponses(model: model, context: context, options: providerOptions)
        },
        streamSimple: { model, context, options in
            let apiKey = options?.apiKey ?? getEnvApiKey(provider: model.provider, env: options?.env) ?? ""
            let providerOptions = mapOpenAICodexResponsesSimpleOptions(model: model, options: options, apiKey: apiKey)
            return streamOpenAICodexResponses(model: model, context: context, options: providerOptions)
        }
    ), sourceId: "built-in")

    registerApiProvider(ApiProvider(
        api: .azureOpenAIResponses,
        stream: { model, context, options in
            let apiKey = options?.apiKey ?? getEnvApiKey(provider: model.provider, env: options?.env) ?? ""
            let providerOptions = AzureOpenAIResponsesOptions(
                env: options?.env,
                temperature: options?.temperature,
                samplingParams: options?.samplingParams,
                maxTokens: options?.maxTokens,
                signal: options?.signal,
                telemetry: options?.telemetry,
                identity: options?.identity,
                apiKey: apiKey,
                httpClient: options?.httpClient,
                sessionId: options?.sessionId,
                headers: options?.headers,
                azureApiVersion: options?.azureApiVersion,
                azureResourceName: options?.azureResourceName,
                azureBaseUrl: options?.azureBaseUrl,
                azureDeploymentName: options?.azureDeploymentName,
                onPayload: options?.onPayload,
                onResponse: options?.onResponse,
                onProviderStreamEvent: options?.onProviderStreamEvent,
                timeoutMs: options?.timeoutMs,
                maxRetries: options?.maxRetries,
                maxRetryDelayMs: options?.maxRetryDelayMs
            )
            return streamAzureOpenAIResponses(model: model, context: context, options: providerOptions)
        },
        streamSimple: { model, context, options in
            let apiKey = options?.apiKey ?? getEnvApiKey(provider: model.provider, env: options?.env) ?? ""
            let providerOptions = mapAzureOpenAIResponsesSimpleOptions(model: model, options: options, apiKey: apiKey)
            return streamAzureOpenAIResponses(model: model, context: context, options: providerOptions)
        }
    ), sourceId: "built-in")

    registerApiProvider(googleInteractionsApi(), sourceId: "built-in")
    registerApiProvider(piMessagesApi(), sourceId: "built-in")

    registerApiProvider(ApiProvider(
        api: .googleGenerativeAI,
        stream: { model, context, options in
            let apiKey = options?.apiKey ?? getEnvApiKey(provider: model.provider, env: options?.env) ?? ""
            let providerOptions = GoogleOptions(
                env: options?.env,
                temperature: options?.temperature,
                maxTokens: options?.maxTokens,
                signal: options?.signal,
                telemetry: options?.telemetry,
                identity: options?.identity,
                apiKey: apiKey,
                httpClient: options?.httpClient,
                sessionId: options?.sessionId,
                headers: options?.headers,
                onPayload: options?.onPayload,
                onResponse: options?.onResponse,
                onProviderStreamEvent: options?.onProviderStreamEvent,
                timeoutMs: options?.timeoutMs,
                maxRetries: options?.maxRetries,
                maxRetryDelayMs: options?.maxRetryDelayMs
            )
            return streamGoogle(model: model, context: context, options: providerOptions)
        },
        streamSimple: { model, context, options in
            let apiKey = options?.apiKey ?? getEnvApiKey(provider: model.provider, env: options?.env) ?? ""
            do {
                let providerOptions = try mapGoogleSimpleOptionsValidated(model: model, options: options, apiKey: apiKey)
                return streamGoogle(model: model, context: context, options: providerOptions)
            } catch {
                let stream = AssistantMessageEventStream()
                let message = AssistantMessage(content: [], api: model.api, provider: model.provider, model: model.id,
                    usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
                    stopReason: .error, errorMessage: error.localizedDescription)
                stream.push(.error(reason: .error, error: message))
                stream.end()
                return stream
            }
        }
    ), sourceId: "built-in")

    registerApiProvider(ApiProvider(
        api: .googleVertex,
        stream: { model, context, options in
            let apiKey = options?.apiKey ?? getEnvApiKey(provider: model.provider, env: options?.env) ?? ""
            let providerOptions = GoogleVertexOptions(
                env: options?.env,
                temperature: options?.temperature,
                maxTokens: options?.maxTokens,
                signal: options?.signal,
                telemetry: options?.telemetry,
                identity: options?.identity,
                apiKey: apiKey,
                httpClient: options?.httpClient,
                sessionId: options?.sessionId,
                headers: options?.headers,
                onPayload: options?.onPayload,
                onResponse: options?.onResponse,
                onProviderStreamEvent: options?.onProviderStreamEvent,
                timeoutMs: options?.timeoutMs,
                maxRetries: options?.maxRetries,
                maxRetryDelayMs: options?.maxRetryDelayMs
            )
            return streamGoogleVertex(model: model, context: context, options: providerOptions)
        },
        streamSimple: { model, context, options in
            let apiKey = options?.apiKey ?? getEnvApiKey(provider: model.provider, env: options?.env) ?? ""
            do {
                let providerOptions = try mapGoogleVertexSimpleOptionsValidated(model: model, options: options, apiKey: apiKey)
                return streamGoogleVertex(model: model, context: context, options: providerOptions)
            } catch {
                let stream = AssistantMessageEventStream()
                let message = AssistantMessage(content: [], api: model.api, provider: model.provider, model: model.id,
                    usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
                    stopReason: .error, errorMessage: error.localizedDescription)
                stream.push(.error(reason: .error, error: message))
                stream.end()
                return stream
            }
        }
    ), sourceId: "built-in")

    registerApiProvider(ApiProvider(
        api: .mistralConversations,
        stream: { model, context, options in
            let apiKey = options?.apiKey ?? getEnvApiKey(provider: model.provider, env: options?.env) ?? ""
            let providerOptions = MistralOptions(
                env: options?.env,
                temperature: options?.temperature,
                maxTokens: options?.maxTokens,
                signal: options?.signal,
                telemetry: options?.telemetry,
                identity: options?.identity,
                apiKey: apiKey,
                httpClient: options?.httpClient,
                sessionId: options?.sessionId,
                headers: options?.headers,
                onPayload: options?.onPayload,
                onResponse: options?.onResponse,
                onProviderStreamEvent: options?.onProviderStreamEvent,
                timeoutMs: options?.timeoutMs,
                maxRetries: options?.maxRetries,
                maxRetryDelayMs: options?.maxRetryDelayMs
            )
            return streamMistral(model: model, context: context, options: providerOptions)
        },
        streamSimple: { model, context, options in
            let apiKey = options?.apiKey ?? getEnvApiKey(provider: model.provider, env: options?.env) ?? ""
            let providerOptions = mapMistralSimpleOptions(model: model, options: options, apiKey: apiKey)
            return streamMistral(model: model, context: context, options: providerOptions)
        }
    ), sourceId: "built-in")

    registerApiProvider(ApiProvider(
        api: .bedrockConverseStream,
        stream: { model, context, options in
            let providerOptions = BedrockOptions(
                env: options?.env,
                temperature: options?.temperature,
                maxTokens: options?.maxTokens,
                signal: options?.signal,
                telemetry: options?.telemetry,
                identity: options?.identity,
                httpClient: options?.httpClient,
                cacheRetention: options?.cacheRetention,
                sessionId: options?.sessionId,
                headers: options?.headers,
                onPayload: options?.onPayload,
                onResponse: options?.onResponse,
                onProviderStreamEvent: options?.onProviderStreamEvent,
                timeoutMs: options?.timeoutMs,
                maxRetries: options?.maxRetries
            )
            return streamBedrock(model: model, context: context, options: providerOptions)
        },
        streamSimple: { model, context, options in
            let providerOptions = mapBedrockSimpleOptions(model: model, options: options)
            return streamBedrock(model: model, context: context, options: providerOptions)
        }
    ), sourceId: "built-in")
}

/// Ensure built-in providers are registered (idempotent).
private let builtInProvidersRegistered: Bool = {
    registerBuiltInProviders()
    return true
}()

/// Ensure built-in providers are registered before using the registry.
func ensureBuiltInProviders() {
    _ = builtInProvidersRegistered
}
