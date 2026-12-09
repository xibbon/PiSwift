import Foundation
import Testing
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent

private func createAssistantMessage(_ text: String, stopReason: StopReason = .stop) -> AssistantMessage {
    AssistantMessage(
        content: [.text(TextContent(text: text))],
        api: .anthropicMessages,
        provider: "anthropic",
        model: "mock",
        usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
        stopReason: stopReason,
        errorMessage: stopReason == .error ? "error" : nil,
        timestamp: Int64(Date().timeIntervalSince1970 * 1000)
    )
}

private func waitForStreaming(_ session: AgentSession, timeoutNanoseconds: UInt64 = 500_000_000) async -> Bool {
    let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
    while DispatchTime.now().uptimeNanoseconds < deadline {
        if session.isStreaming {
            return true
        }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return session.isStreaming
}

@Test(.timeLimit(.minutes(1))) func promptThrowsWhileStreaming() async throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-concurrent-\(UUID().uuidString)")
        .path
    try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let model = sonnet45TestModel

    let agent = Agent(AgentOptions(
        initialState: AgentState(systemPrompt: "Test", model: model, tools: []),
        streamFn: { _model, _context, options in
            let stream = AssistantMessageEventStream()
            Task {
                stream.push(.start(partial: createAssistantMessage("")))
                while true {
                    if options.signal?.isCancelled == true {
                        stream.push(.error(reason: .aborted, error: createAssistantMessage("Aborted", stopReason: .aborted)))
                        return
                    }
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
            }
            return stream
        },
        getApiKey: { _ in "test-key" }
    ))

    let sessionManager = SessionManager.inMemory()
    let settingsManager = SettingsManager.create(tempDir, tempDir)
    let authStorage = AuthStorage(URL(fileURLWithPath: tempDir).appendingPathComponent("auth.json").path)
    let modelRegistry = ModelRegistry(authStorage, tempDir)
    authStorage.setRuntimeApiKey("anthropic", "test-key")

    let session = AgentSession(config: AgentSessionConfig(
        agent: agent,
        sessionManager: sessionManager,
        settingsManager: settingsManager,
        resourceLoader: TestResourceLoader(),
        modelRegistry: modelRegistry
    ))
    defer { session.dispose() }

    let firstPrompt = Task {
        try await session.prompt("First message")
    }

    _ = await waitForStreaming(session)

    do {
        try await session.prompt("Second message")
        #expect(Bool(false), "Expected prompt to throw while streaming")
    } catch {
        #expect(error.localizedDescription == "Agent is already processing. Specify streamingBehavior ('steer' or 'followUp') to queue the message.")
    }

    await session.abort()
    _ = try? await firstPrompt.value
}

@Test(.timeLimit(.minutes(1))) func submitPromptThrowsWhileStreamingBeforeStartingBackgroundTurn() async throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-submit-concurrent-\(UUID().uuidString)")
        .path
    try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let model = sonnet45TestModel
    let agent = Agent(AgentOptions(
        initialState: AgentState(systemPrompt: "Test", model: model, tools: []),
        streamFn: { _model, _context, options in
            let stream = AssistantMessageEventStream()
            Task {
                stream.push(.start(partial: createAssistantMessage("")))
                while options.signal?.isCancelled != true {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
                stream.push(.error(reason: .aborted, error: createAssistantMessage("Aborted", stopReason: .aborted)))
            }
            return stream
        },
        getApiKey: { _ in "test-key" }
    ))

    let authStorage = AuthStorage(":memory:")
    authStorage.setRuntimeApiKey("anthropic", "test-key")
    let session = AgentSession(config: AgentSessionConfig(
        agent: agent,
        sessionManager: SessionManager.inMemory(),
        settingsManager: SettingsManager.create(tempDir, tempDir),
        resourceLoader: TestResourceLoader(),
        modelRegistry: ModelRegistry(authStorage, tempDir)
    ))
    defer { session.dispose() }

    let firstPrompt = try await session.submitPrompt("First message")
    #expect(await waitForStreaming(session) == true)

    do {
        _ = try await session.submitPrompt("Second message")
        #expect(Bool(false), "Expected submitPrompt to throw while streaming")
    } catch {
        #expect(error.localizedDescription == "Agent is already processing. Specify streamingBehavior ('steer' or 'followUp') to queue the message.")
    }

    await session.abort()
    _ = try? await firstPrompt.value
}

@Test(.timeLimit(.minutes(1))) func promptAllowsHeaderOnlyCustomModelAuth() async throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pi-header-auth-prompt-\(UUID().uuidString)")
        .path
    try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tempDir) }

    let modelsJSON = """
    {
      "providers": {
        "header-provider": {
          "api": "openai-completions",
          "baseUrl": "https://example.invalid/v1",
          "headers": {
            "Authorization": "Bearer header-token"
          },
          "models": [
            { "id": "header-model" }
          ]
        }
      }
    }
    """
    try modelsJSON.write(
        to: URL(fileURLWithPath: tempDir).appendingPathComponent("models.json"),
        atomically: true,
        encoding: .utf8
    )

    let registry = ModelRegistry(AuthStorage(":memory:"), tempDir)
    let model = try #require(registry.find("header-provider", "header-model"))
    let agent = Agent(AgentOptions(
        initialState: AgentState(systemPrompt: "Test", model: model, tools: []),
        streamFn: { _model, _context, _options in
            let stream = AssistantMessageEventStream()
            Task {
                stream.push(.start(partial: createAssistantMessage("")))
                stream.push(.done(reason: .stop, message: createAssistantMessage("Done")))
            }
            return stream
        },
        getModelAuth: { model in
            let auth = await registry.getApiKeyAndHeaders(model)
            return AgentModelAuth(apiKey: auth.apiKey, headers: auth.headers, baseUrl: auth.baseUrl)
        }
    ))

    let session = AgentSession(config: AgentSessionConfig(
        agent: agent,
        sessionManager: SessionManager.inMemory(),
        settingsManager: SettingsManager.create(tempDir, tempDir),
        resourceLoader: TestResourceLoader(),
        modelRegistry: registry
    ))
    defer { session.dispose() }

    try await session.prompt("Use the header-auth model")
    #expect(session.messages.contains { message in
        if case .assistant = message { return true }
        return false
    })
}

@Test(arguments: [false, true]) func steerQueuesImagesUsingImageSettings(blockImages: Bool) throws {
    let agent = Agent()
    let settingsManager = SettingsManager.inMemory()
    settingsManager.setBlockImages(blockImages)
    let session = AgentSession(config: AgentSessionConfig(
        agent: agent,
        sessionManager: SessionManager.inMemory(),
        settingsManager: settingsManager,
        resourceLoader: TestResourceLoader(),
        modelRegistry: ModelRegistry(AuthStorage(":memory:"))
    ))
    defer { session.dispose() }

    let images = [
        ImageContent(data: "cG5n", mimeType: "image/png"),
        ImageContent(data: "anBlZw==", mimeType: "image/jpeg"),
    ]
    session.steer("Inspect these images", images: images)

    let queued = agent.peekQueuedMessages()
    #expect(queued.count == 1)
    guard case .user(let user) = try #require(queued.first),
          case .blocks(let blocks) = user.content else {
        Issue.record("Expected a user message with content blocks")
        return
    }
    let queuedImages = blocks.compactMap { block -> ImageContent? in
        if case .image(let image) = block { return image }
        return nil
    }
    let expectedImages = blockImages ? [] : images
    #expect(queuedImages.map(\.data) == expectedImages.map(\.data))
    #expect(queuedImages.map(\.mimeType) == expectedImages.map(\.mimeType))
    #expect(session.clearQueue().steering == ["Inspect these images"])
}

@Test(.timeLimit(.minutes(1))) func steerWhileStreaming() async throws {
    let model = sonnet45TestModel
    let agent = Agent(AgentOptions(
        initialState: AgentState(systemPrompt: "Test", model: model, tools: []),
        streamFn: { _model, _context, options in
            let stream = AssistantMessageEventStream()
            Task {
                stream.push(.start(partial: createAssistantMessage("")))
                while options.signal?.isCancelled != true {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
                stream.push(.error(reason: .aborted, error: createAssistantMessage("Aborted", stopReason: .aborted)))
            }
            return stream
        },
        getApiKey: { _ in "test-key" }
    ))

    let session = AgentSession(config: AgentSessionConfig(
        agent: agent,
        sessionManager: SessionManager.inMemory(),
        settingsManager: SettingsManager.inMemory(),
        resourceLoader: TestResourceLoader(),
        modelRegistry: ModelRegistry(AuthStorage(":memory:"))
    ))
    defer { session.dispose() }

    let firstPrompt = Task { try await session.prompt("First message") }
    try? await Task.sleep(nanoseconds: 10_000_000)

    session.steer("Steering message")
    #expect(session.pendingMessageCount == 1)

    await session.abort()
    _ = try? await firstPrompt.value
}

@Test func concurrentQueueAppendsAndClearsAccountForEveryMessage() async {
    let session = AgentSession(config: AgentSessionConfig(
        agent: Agent(),
        sessionManager: SessionManager.inMemory(),
        settingsManager: SettingsManager.inMemory(),
        resourceLoader: TestResourceLoader(),
        modelRegistry: ModelRegistry(AuthStorage(":memory:"))
    ))
    defer { session.dispose() }

    let writers = 16
    let messagesPerWriter = 100
    session.steer("initial steering message")
    session.followUp("initial follow-up message")
    let reader = Task {
        var steering: [String] = []
        var followUp: [String] = []
        repeat {
            let removed = session.clearQueue()
            steering.append(contentsOf: removed.steering)
            followUp.append(contentsOf: removed.followUp)
            await Task.yield()
        } while !Task.isCancelled
        return (steering: steering, followUp: followUp)
    }
    await withTaskGroup(of: Void.self) { group in
        for writer in 0..<writers {
            group.addTask {
                for index in 0..<messagesPerWriter {
                    session.steer("steer-\(writer)-\(index)")
                    session.followUp("follow-\(writer)-\(index)")
                }
            }
        }
    }
    reader.cancel()
    let removed = await reader.value
    let appendsPerQueue = 1 + writers * messagesPerWriter
    let removedCount = removed.steering.count + removed.followUp.count
    #expect(session.pendingMessageCount == 2 * appendsPerQueue - removedCount)
    let remaining = session.clearQueue()
    #expect(Set(remaining.steering + removed.steering).count == appendsPerQueue)
    #expect(Set(remaining.followUp + removed.followUp).count == appendsPerQueue)
}

@Test(.timeLimit(.minutes(1))) func followUpWhileStreaming() async throws {
    let model = sonnet45TestModel
    let agent = Agent(AgentOptions(
        initialState: AgentState(systemPrompt: "Test", model: model, tools: []),
        streamFn: { _model, _context, options in
            let stream = AssistantMessageEventStream()
            Task {
                stream.push(.start(partial: createAssistantMessage("")))
                while options.signal?.isCancelled != true {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
                stream.push(.error(reason: .aborted, error: createAssistantMessage("Aborted", stopReason: .aborted)))
            }
            return stream
        },
        getApiKey: { _ in "test-key" }
    ))

    let session = AgentSession(config: AgentSessionConfig(
        agent: agent,
        sessionManager: SessionManager.inMemory(),
        settingsManager: SettingsManager.inMemory(),
        resourceLoader: TestResourceLoader(),
        modelRegistry: ModelRegistry(AuthStorage(":memory:"))
    ))
    defer { session.dispose() }

    let firstPrompt = Task { try await session.prompt("First message") }
    try? await Task.sleep(nanoseconds: 10_000_000)

    session.followUp("Follow-up message")
    #expect(session.pendingMessageCount == 1)

    await session.abort()
    _ = try? await firstPrompt.value
}

@Test(.timeLimit(.minutes(1))) func promptAfterCompletion() async throws {
    guard let apiKey = API_KEY else { return }
    let model = sonnet45TestModel
    let agent = Agent(AgentOptions(
        initialState: AgentState(systemPrompt: "Test", model: model, tools: []),
        streamFn: { _model, _context, _options in
            let stream = AssistantMessageEventStream()
            Task {
                stream.push(.start(partial: createAssistantMessage("")))
                stream.push(.done(reason: .stop, message: createAssistantMessage("Done")))
            }
            return stream
        },
        getApiKey: { _ in "test-key" }
    ))

    let session = AgentSession(config: AgentSessionConfig(
        agent: agent,
        sessionManager: SessionManager.inMemory(),
        settingsManager: SettingsManager.inMemory(),
        resourceLoader: TestResourceLoader(),
        modelRegistry: {
            let authStorage = AuthStorage(":memory:")
            authStorage.setRuntimeApiKey("anthropic", apiKey)
            return ModelRegistry(authStorage)
        }()
    ))
    defer { session.dispose() }

    try await session.prompt("First message")
    try await session.prompt("Second message")
}
