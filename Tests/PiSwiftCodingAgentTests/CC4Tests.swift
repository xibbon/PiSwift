import Foundation
import Testing
import PiSwiftAI
import PiSwiftAgent
@testable import PiSwiftCodingAgent

private final class CC4Models: CodemodeModelRuntime, Sendable {
    let imageOptions = LockedState<[ImagesOptions?]>([])
    let includeOptionalFields: Bool
    init(includeOptionalFields: Bool = true) { self.includeOptionalFields = includeOptionalFields }
    let classifier = ClassifierModel(id: "judge", name: "Judge", api: .typesafeSystemOne,
        provider: "cc4", baseUrl: "https://unused.invalid", input: [.text],
        cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0), contextWindow: 1000)
    let image = ImageModel(id: "painter", name: "Painter", api: .openrouterImages,
        provider: "cc4", baseUrl: "https://unused.invalid", input: [.text], output: [.image],
        cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0))

    func getModelsOfType(_ type: ModelType, provider: String?) -> [AnyModel] {
        guard provider == nil || provider == "cc4" else { return [] }
        switch type {
        case .image: return [.image(image)]
        case .classifier: return [.classifier(classifier)]
        case .chat: return []
        }
    }

    func getAvailableOfType(_ type: ModelType, provider: String?) async -> [AnyModel] {
        getModelsOfType(type, provider: provider)
    }

    func getModelOfType(_ type: ModelType, provider: String, modelId: String) -> AnyModel? {
        getModelsOfType(type, provider: provider).first { $0.catalog.id == modelId }
    }

    func generateImages(_ model: ImageModel, context: ImagesContext, options: ImagesOptions?) async -> AssistantImages {
        imageOptions.withLock { $0.append(options) }
        return AssistantImages(api: model.api, provider: model.provider, model: model.id,
            responseId: includeOptionalFields ? "image-id" : nil,
            output: [.text(TextContent(text: "ready"))],
            usage: includeOptionalFields ? cc4Usage : cc4PlainUsage,
            stopReason: .error, errorMessage: "provider failed")
    }

    func classify(_ model: ClassifierModel, context: ClassifierContext, options: ClassifierOptions?) async -> ClassifierResult {
        ClassifierResult(api: model.api, provider: model.provider, model: model.id,
            usage: includeOptionalFields ? cc4Usage : cc4PlainUsage,
            responseId: includeOptionalFields ? "classifier-id" : nil)
    }
}

private let cc4Usage = Usage(input: 2, output: 5, cacheRead: 0, cacheWrite: 0,
    reasoning: 1, imageOutput: 3, totalTokens: 7,
    cost: UsageCost(output: 0.2, total: 0.2, totalFromProvider: true))
private let cc4PlainUsage = Usage(input: 1, output: 1, cacheRead: 0, cacheWrite: 0,
    totalTokens: 2, cost: UsageCost(total: 0.1))

private func cc4Run(_ script: String, models: CC4Models) async throws -> AgentToolResult {
    try await executeCodemode(toolCallId: "cc4", params: ["code": AnyCodable(script)],
        options: CodemodeToolOptions(models: true, modelRuntime: models))
}

private func cc4Text(_ result: AgentToolResult) -> String {
    result.content.compactMap { if case .text(let item) = $0 { return item.text }; return nil }
        .dropFirst().joined(separator: "\n")
}

private let cc4ImageCall = "models.generateImages({provider:'cc4',id:'painter'}, {input:[{type:'text',text:'draw'}]}"

// Upstream agent-session-codemode.test.ts:950-1012, 1030-1169.
@Test(.timeLimit(.minutes(1))) func cc4ImageOptionsAndFailedResultCarryUsage() async throws {
    let models = CC4Models()
    let result = try await cc4Run("return await \(cc4ImageCall), {aspectRatio:' 16:9 ',size:' 2K '})", models: models)
    #expect(result.isError != true)
    let options = try #require(models.imageOptions.withLock { $0.first } ?? nil)
    #expect(options.aspectRatio == "16:9")
    #expect(options.size == "2K")
    let object = try #require(JSONSerialization.jsonObject(with: Data(cc4Text(result).utf8)) as? [String: Any])
    #expect(object["stopReason"] as? String == "error")
    #expect(object["errorMessage"] as? String == "provider failed")
    #expect(object["responseId"] as? String == "image-id")
    let usage = try #require(object["usage"] as? [String: Any])
    #expect(usage["imageOutput"] as? Int == 3)
    #expect((usage["cost"] as? [String: Any])?["totalFromProvider"] as? Bool == true)
    #expect(result.usage?.imageOutput == 3)
}

@Test(.timeLimit(.minutes(1))) func cc4ImageOptionsUseJavaScriptTrimWhitespace() async throws {
    let models = CC4Models()
    _ = try await cc4Run("await \(cc4ImageCall), {size:'\\uFEFF 2K \\uFEFF'})", models: models)
    #expect(models.imageOptions.withLock { ($0.first ?? nil)?.size } == "2K")
}

// Upstream agent-session-codemode.test.ts:1149-1160.
@Test(.timeLimit(.minutes(1)), arguments: [
    ("'16:9'", "expects an options object as its third argument, got a string"),
    ("[]", "expects an options object as its third argument, got an empty array"),
    ("42", "expects an options object as its third argument, got a number"),
    ("{apiKey:'x'}", "does not accept options.apiKey"),
    ("{aspect_ratio:'16:9'}", "does not accept options.aspect_ratio"),
    ("{aspectRatio:''}", "options.aspectRatio must be a non-empty string, got a string"),
    ("{aspectRatio:'   '}", "options.aspectRatio must be a non-empty string, got a string"),
    ("{size:'  '}", "options.size must be a non-empty string, got a string"),
    ("{size:1024}", "options.size must be a non-empty string, got a number"),
    ("{size:null}", "options.size must be a non-empty string, got null"),
    ("{aspectRatio:3}", "options.aspectRatio must be a non-empty string, got a number"),
]) func cc4ImageOptionErrorsBeforeNativeCall(options: String, problem: String) async throws {
    let models = CC4Models()
    let result = try await cc4Run("try { await \(cc4ImageCall), \(options)); return 'no error' } catch(e) { return e.message }", models: models)
    #expect(cc4Text(result).contains("models.generateImages() \(problem). Expected options: { aspectRatio?, size? }. See \"Generate images\" in \(CODEMODE_DOCS_PATH)."))
    #expect(models.imageOptions.withLock { $0.isEmpty })
    #expect(((result.details?.value as? [String: Any])?["calls"] as? [[String: Any]])?.isEmpty == true)
}

@Test(.timeLimit(.minutes(1))) func cc4BadModelPrecedesBadImageOptions() async throws {
    let models = CC4Models()
    let result = try await cc4Run("try { await models.generateImages(undefined, {input:[]}, '16:9') } catch(e) { return e.message }", models: models)
    #expect(cc4Text(result).contains("expects an image model as its first argument"))
    #expect(models.imageOptions.withLock { $0.isEmpty })
}

@Test(.timeLimit(.minutes(1))) func cc4NullAndEmptyImageOptionsAreAccepted() async throws {
    let models = CC4Models()
    _ = try await cc4Run("await \(cc4ImageCall), null); await \(cc4ImageCall), {});", models: models)
    let options = models.imageOptions.withLock { $0 }
    #expect(options.count == 2)
    #expect(options.allSatisfy { $0?.aspectRatio == nil && $0?.size == nil })
}

// P6 serializer carryover: upstream codemode model result fields.
@Test(.timeLimit(.minutes(1))) func cc4ClassifierResponseIdAndUsageSerialize() async throws {
    let result = try await cc4Run("return await models.classify({provider:'cc4',id:'judge'}, {state:{},questions:{ok:{type:'bool',instructions:'Check',criteria:{true:'yes',false:'no'}}}})", models: CC4Models())
    let object = try #require(JSONSerialization.jsonObject(with: Data(cc4Text(result).utf8)) as? [String: Any])
    #expect(object["responseId"] as? String == "classifier-id")
    #expect((object["usage"] as? [String: Any])?["imageOutput"] as? Int == 3)
    #expect(((object["usage"] as? [String: Any])?["cost"] as? [String: Any])?["totalFromProvider"] as? Bool == true)
}

@Test(.timeLimit(.minutes(1))) func cc4AbsentSerializerFieldsStayAbsent() async throws {
    let result = try await cc4Run("return await models.classify({provider:'cc4',id:'judge'}, {state:{},questions:{ok:{type:'bool',instructions:'Check',criteria:{true:'yes',false:'no'}}}})", models: CC4Models(includeOptionalFields: false))
    let object = try #require(JSONSerialization.jsonObject(with: Data(cc4Text(result).utf8)) as? [String: Any])
    #expect(object["responseId"] == nil)
    let usage = try #require(object["usage"] as? [String: Any])
    #expect(usage["imageOutput"] == nil)
    #expect((usage["cost"] as? [String: Any])?["totalFromProvider"] == nil)
}

// Upstream usage-totals.test.ts:24-34.
@Test func cc4CombineUsagePreservesOptionalImageOutput() {
    let absent = Usage(input: 1, output: 2, cacheRead: 0, cacheWrite: 0, totalTokens: 3)
    let present = Usage(input: 1, output: 2, cacheRead: 0, cacheWrite: 0, imageOutput: 4, totalTokens: 3)
    #expect(combineUsage(absent, absent).imageOutput == nil)
    #expect(combineUsage(absent, present).imageOutput == 4)
    #expect(combineUsage(present, present).imageOutput == 8)
}

// Upstream core/extensions/types.ts:118-126; the host applies default kinds.
@Test func cc4DialogOptionsExposeProgramStatusKind() {
    let options = ExtensionUIDialogOptions(blockedKind: .auth)
    #expect(options.blockedKind == .auth)
    #expect(ExtensionUIDialogOptions().blockedKind == nil)
}

@MainActor
private protocol CC4DialogStub: HookUIContext {}

private extension CC4DialogStub {
    func select(_ title: String, _ options: [String]) async -> String? { nil }
    func confirm(_ title: String, _ message: String) async -> Bool { false }
    func input(_ title: String, _ placeholder: String?) async -> String? { nil }
    func notify(_ message: String, _ type: HookNotificationType?) {}
    func setStatus(_ key: String, _ text: String?) {}
    func setWorkingMessage(_ message: String?) {}
    func setWidget(_ key: String, _ content: HookWidgetContent?) {}
    func setFooter(_ factory: HookFooterFactory?) {}
    func setTitle(_ title: String) {}
    func custom(_ factory: @escaping HookCustomFactory, options: HookCustomOptions?) async -> HookCustomResult? { nil }
    func pasteToEditor(_ text: String) {}
    func setEditorText(_ text: String) {}
    func getEditorText() -> String { "" }
    func editor(_ title: String, _ prefill: String?) async -> String? { nil }
    func setEditorComponent(_ factory: HookEditorComponentFactory?) {}
    func getAllThemes() -> [HookThemeInfo] { [] }
    func getTheme(_ name: String) -> Theme? { nil }
    func setTheme(_ theme: HookThemeInput) -> HookThemeResult { HookThemeResult(success: false) }
    func getToolsExpanded() -> Bool { false }
    func setToolsExpanded(_ expanded: Bool) {}
    var theme: Theme { Theme.fallback() }
}

@MainActor
private final class CC4DialogRecorder: CC4DialogStub {
    var kinds: [HookBlockedStatus.Kind?] = []

    func select(_ title: String, _ choices: [String], options: ExtensionUIDialogOptions?) async -> String? {
        kinds.append(options?.blockedKind)
        return choices.first
    }
    func confirm(_ title: String, _ message: String, options: ExtensionUIDialogOptions?) async -> Bool {
        kinds.append(options?.blockedKind)
        return true
    }
    func input(_ title: String, _ placeholder: String?, options: ExtensionUIDialogOptions?) async -> String? {
        kinds.append(options?.blockedKind)
        return placeholder
    }
}

// Upstream core/extensions/types.ts:118-126; the OSC report itself is host work.
@MainActor @Test func cc4DialogOptionsReachHostThroughPromptContext() async {
    let recorder = CC4DialogRecorder()
    let runner = HookRunner([], "/tmp", SessionManager.inMemory(), ModelRegistry(AuthStorage(":memory:")))
    let context: any HookUIContext = PromptHookUIContext(base: recorder, runner: runner)
    #expect(await context.select("Pick", ["one"], options: .init(blockedKind: .auth)) == "one")
    #expect(await context.confirm("Approve", "Do it", options: .init(blockedKind: .permission)))
    #expect(await context.input("Ask", "answer", options: .init(blockedKind: .question)) == "answer")
    #expect(recorder.kinds == [.auth, .permission, .question])
}

// Upstream docs/codemode.md:9,39,43,84-95,140-215.
@Test func cc4BundledCodemodeGuideShowsImageOptionsAndSpillErrors() throws {
    let guide = try String(contentsOfFile: CODEMODE_DOCS_PATH, encoding: .utf8)
    #expect(guide.contains("generateImages(model: ModelInfo, context: ImagesContext, options?: ImagesOptions)"))
    #expect(guide.contains("aspectRatio?: string"))
    #expect(guide.contains("size?: string"))
    #expect(guide.contains("full_output_error?"))
    #expect(guide.contains("They do not throw on provider errors: check `stopReason` and `errorMessage`"))
    #expect(guide.contains("JavaScriptCore"))
    #expect(guide.contains("mcp__dev-radius__search"))
    #expect(guide.contains("openrouter/typesafe/jev-1.13"))
    #expect(guide.contains("models.getModelOfType(\"classifier\", \"typesafe\", \"jev-latest\")"))
    #expect(guide.contains("models.getModelOfType(\"classifier\", \"openai\", \"gpt-6-luna\")"))
    #expect(guide.contains("A script may start with an options line. It must be the first line"))
}

@Suite(.serialized) struct CC4AgentDirectoryTests {
    // Upstream config.ts:627-659 and tools-manager.ts:70-82,260-285.
    @Test(.processEnvironment) func profileSelectionIsReadWhenNeeded() throws {
        let previous = ProcessInfo.processInfo.environment[ENV_AGENT_DIR]
        defer { if let previous { setenv(ENV_AGENT_DIR, previous, 1) } else { unsetenv(ENV_AGENT_DIR) } }
        unsetenv(ENV_AGENT_DIR)
        #expect(usesDefaultAgentDir())
        let standard = getAgentDir()
        setenv(ENV_AGENT_DIR, standard + "/./", 1)
        #expect(usesDefaultAgentDir())
        let manager = ToolManager(environment: ["PATH": ""])
        let custom = FileManager.default.temporaryDirectory.appendingPathComponent("cc4-\(UUID().uuidString)")
        setenv(ENV_AGENT_DIR, custom.path, 1)
        #expect(!usesDefaultAgentDir())
        #expect(getAgentDir() == custom.path)
        #expect(manager.toolsDirectory == custom.appendingPathComponent("bin").path)
        let cwd = custom.appendingPathComponent("project").path
        let session = SessionManager.create(cwd)
        #expect(session.isPersisted())
        #expect(session.getCwd() == cwd)
        #expect(!session.getSessionId().isEmpty)
        #expect(session.getSessionFile() == nil)
        #expect(session.usesDefaultSessionDir())
        #expect(!SessionManager.create(cwd, custom.appendingPathComponent("other-sessions").path).usesDefaultSessionDir())
        #expect(!SessionManager.inMemory().isPersisted())
        try? FileManager.default.removeItem(at: custom)
    }
}
