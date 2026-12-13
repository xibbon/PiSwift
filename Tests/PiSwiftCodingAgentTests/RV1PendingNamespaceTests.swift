import Foundation
import PiSwiftAI
import PiSwiftAgent
import Testing
@testable import PiSwiftCodingAgent

private struct RV1Gate: Sendable {
    let stream = AsyncStream<Void>.makeStream()
    var release: AsyncStream<Void>.Continuation { stream.continuation }

    func readiness() -> Task<Void, any Error> {
        Task { for await _ in stream.stream {} }
    }
}

func rv1Session(hooks: [HookDefinition]? = [], hookPaths: [String] = [],
                extensions: [InlineExtension] = [], eventBus: EventBus? = nil, codemode: Bool = true) async throws -> AgentSession {
    let model = getModel(provider: .openai, modelId: "gpt-4o-mini")
    let auth = AuthStorage.inMemory()
    auth.setRuntimeApiKey(model.provider, "test")
    return try await createAgentSession(.init(authStorage: auth, model: model, offline: true, noTools: .builtin,
        resourceLoader: TestResourceLoader(), hooks: hooks, additionalHookPaths: hookPaths,
        inlineExtensions: (codemode ? [createCodemodeExtension()] : []) + extensions, eventBus: eventBus,
        sessionManager: .inMemory(), settingsManager: .inMemory())).session
}

private func registerLab(_ api: HookAPI, ready: Task<Void, any Error>) {
    api.registerPendingNamespace(.init(name: "lab"), ready: ready)
}

@Suite(.timeLimit(.minutes(1)))
struct RV1PendingNamespaceTests {
    @Test func inlineHookWaitsForTool() async throws {
        let gate = RV1Gate()
        defer { gate.release.finish() }
        let ready = gate.readiness()
        let captured = LockedState<HookAPI?>(nil)
        let session = try await rv1Session(hooks: [.init { api in
            captured.withLock { $0 = api }
            registerLab(api, ready: ready)
        }])
        defer { session.dispose() }
        try await checkLabWaits(in: session, api: #require(captured.withLock { $0 }), release: { gate.release.finish() })
    }

    @Test func reloadGivesRetainedClassicHookANewMap() async throws {
        let old = RV1Gate(), next = RV1Gate()
        defer { old.release.finish(); next.release.finish() }
        let classic = LockedState<HookAPI?>(nil), observer = LockedState<HookAPI?>(nil)
        let capture = InlineExtension(name: "capture") { api in observer.withLock { $0 = api } }
        let session = try await rv1Session(hooks: [.init { api in classic.withLock { $0 = api } }],
                                           extensions: [capture])
        defer { session.dispose() }
        let retained = try #require(classic.withLock { $0 })
        retained.registerPendingNamespace(.init(name: "old"), ready: old.readiness())
        #expect(observer.withLock { $0 }?.getPendingNamespaces().map(\.namespace.name) == ["old"])
        _ = await session.reloadExtensions()
        #expect(retained.getPendingNamespaces().isEmpty)
        registerLab(retained, ready: next.readiness())
        #expect(observer.withLock { $0 }?.getPendingNamespaces().map(\.namespace.name) == ["lab"])
    }

    #if os(macOS)
    @Test func bundleHookWaitsForTool() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let sdk = root.appendingPathComponent(".build/out/Products/Debug")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rv1-\(UUID())")
        let bundle = directory.appendingPathComponent("RV1Hook.bundle")
        let contents = bundle.appendingPathComponent("Contents")
        let binary = contents.appendingPathComponent("MacOS/RV1Hook")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let info = ["CFBundleExecutable": "RV1Hook", "CFBundleIdentifier": "test.pi.rv1-hook",
                    "CFBundlePackageType": "BNDL", "NSPrincipalClass": "RV1TestHookPlugin"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let source = directory.appendingPathComponent("Hook.swift")
        try """
        import Foundation
        import PiSwiftCodingAgent

        @objc(RV1TestHookPlugin)
        final class Plugin: NSObject, HookPlugin {
            func register(_ api: HookAPI) {
                let (events, release) = AsyncStream<Void>.makeStream()
                let unsubscribe = api.events.on("rv1-ready") { _ in release.finish() }
                api.registerPendingNamespace(.init(name: "lab"), ready: Task {
                    defer { unsubscribe() }
                    for await _ in events {}
                })
                api.events.emit("rv1-bundle-loaded", nil)
            }
        }
        """.write(to: source, atomically: true, encoding: .utf8)
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = ["swiftc", "-swift-version", "6", "-emit-library", source.path,
            "-I", sdk.path, "-Xlinker", "-undefined", "-Xlinker", "dynamic_lookup", "-o", binary.path]
        try compiler.run()
        compiler.waitUntilExit()
        try #require(compiler.terminationStatus == 0)
        let bus = createEventBus()
        let loaded = LockedState(false)
        let unsubscribe = bus.on("rv1-bundle-loaded") { _ in loaded.withLock { $0 = true } }
        defer { unsubscribe() }
        let captured = LockedState<HookAPI?>(nil)
        let publisher = InlineExtension(name: "publish") { api in captured.withLock { $0 = api } }
        let session = try await rv1Session(hooks: nil, hookPaths: [bundle.path],
                                           extensions: [publisher], eventBus: bus)
        defer { bus.emit("rv1-ready", nil); session.dispose() }
        try #require(loaded.withLock { $0 })
        try await checkLabWaits(in: session, api: #require(captured.withLock { $0 }), release: { bus.emit("rv1-ready", nil) })
    }
    #endif

    private func checkLabWaits(in session: AgentSession, api: HookAPI, release: @escaping @Sendable () -> Void) async throws {
        let (events, event) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(2))
        let unsubscribe = session.agent.subscribe { update, _ in
            guard case .toolExecutionUpdate(_, "codemode", _, let result) = update,
                  let details = result.details?.value as? [String: Any],
                  let rows = details["calls"] as? [[String: Any]],
                  rows.first?["status"] as? String == "running" else { return }
            event.yield(true)
        }
        defer { unsubscribe(); event.finish() }
        session.setActiveToolsByName(["codemode"])
        let prompt = Task {
            defer { event.yield(false) }
            try await mc1Run("try { return await tools.lab__run({}) } catch (e) { return e.message }", in: session)
        }
        var iterator = events.makeAsyncIterator()
        let waiting = await iterator.next()
        #expect(waiting == true)
        try api.registerTool(CustomTool(name: "lab__run", label: "run", description: "Run the lab.",
            parameters: ["type": AnyCodable("object")], execute: { _, _, _, _, _ in
                AgentToolResult(content: [.text(TextContent(text: "lab ran"))])
            }, exposure: .codemode)).get()
        release()
        try await prompt.value
        let output = try c1ScriptResult(session)
        #expect(output.contains("lab ran"))
        #expect(getCurrentSystemMessage(session.messages)?.sections?["codemode"]?.contains("- lab (connecting:") == true)
    }

    @Test func failedFactoryLeavesNoPendingNamespace() async throws {
        let gate = RV1Gate()
        defer { gate.release.finish() }
        let failed = InlineExtension(name: "failed") { api in
            registerLab(api, ready: gate.readiness())
            throw RV1FactoryError.failed
        }
        var options = CodemodeExtensionOptions()
        options.pendingWait = .milliseconds(150)
        let model = getModel(provider: .openai, modelId: "gpt-4o-mini")
        let auth = AuthStorage.inMemory()
        auth.setRuntimeApiKey(model.provider, "test")
        let session = try await createAgentSession(.init(authStorage: auth, model: model, offline: true, noTools: .builtin,
            resourceLoader: TestResourceLoader(), hooks: [],
            inlineExtensions: [createCodemodeExtension(options: options), failed],
            sessionManager: .inMemory(), settingsManager: .inMemory())).session
        defer { session.dispose() }
        session.setActiveToolsByName(["codemode"])
        try await mc1Run(#"try { await tools.lab__run({}) } catch (e) { return e.message }"#, in: session)
        let output = try c1ScriptResult(session)
        #expect(output.hasSuffix(
            #"tools.lab__run does not exist. Available: . await api("lab__run") shows the APIs it may mean. Check for a member with "lab__run" in tools."#))
        #expect(getCurrentSystemMessage(session.messages)?.sections?["codemode"]?.contains("- lab (connecting:") != true)
        #expect(try mc1Rows(session).isEmpty)
    }

    @Test func failedFactoryKeepsAnotherAPIsReplacement() throws {
        let gate = RV1Gate(), replacement = RV1Gate()
        defer { gate.release.finish(); replacement.release.finish() }
        let registry = ToolRegistrationRegistry(), bus = createEventBus()
        let loaded = ExtensionLoader.load(InlineExtension(name: "failed") { api in
            let ready = gate.readiness()
            registerLab(api, ready: ready)
            api.registerPendingNamespace(.init(name: "withdrawn"), ready: ready)
            let other = HookAPI(events: bus, hookPath: "<inline:failed>", toolRegistrationRegistry: registry)
            other.registerPendingNamespace(.init(name: "lab", description: "replacement"), ready: replacement.readiness())
            throw RV1FactoryError.failed
        }, cwd: ".", eventBus: bus, toolRegistrationRegistry: registry)
        #expect(loaded.error != nil)
        let snapshot = HookAPI(events: bus, toolRegistrationRegistry: registry).getPendingNamespaces()
        #expect(snapshot.map(\.namespace.name) == ["lab"])
        #expect(snapshot.first?.namespace.description == "replacement")
    }
}

private enum RV1FactoryError: Error { case failed }
