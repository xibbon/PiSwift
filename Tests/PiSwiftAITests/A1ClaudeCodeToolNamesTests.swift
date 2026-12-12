import Foundation
import Testing
@testable import PiSwiftAI

private typealias Object = [String: Any]

private actor ToolNamesClient: ProviderHTTPClient {
    private(set) var requests: [URLRequest] = []
    let replyName: String?
    let serverBlock: Bool

    init(replyName: String? = nil, serverBlock: Bool = false) {
        self.replyName = replyName
        self.serverBlock = serverBlock
    }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        requests.append(request)
        var events: [Object] = [["type": "message_start", "message": [
            "id": "msg_\(requests.count)", "type": "message", "role": "assistant", "content": [],
            "model": "claude-haiku-4-5", "usage": ["input_tokens": 10, "output_tokens": 0]]]]
        func block(_ index: Int, _ content: Object) {
            events.append(["type": "content_block_start", "index": index, "content_block": content])
            events.append(["type": "content_block_stop", "index": index])
        }
        if serverBlock {
            block(0, ["type": "server_tool_use", "id": "srv_1", "name": "web_search", "input": [:]])
        }
        if let replyName {
            block(serverBlock ? 1 : 0, ["type": "tool_use", "id": "toolu_1", "name": replyName, "input": [:]])
        }
        events.append(["type": "message_delta", "delta": ["stop_reason": replyName == nil ? "end_turn" : "tool_use"],
                       "usage": ["output_tokens": 1]])
        events.append(["type": "message_stop"])
        let wire = try events.map { event in
            let data = try JSONSerialization.data(withJSONObject: event)
            return "event: \(event["type"]!)\ndata: \(String(decoding: data, as: UTF8.self))\n\n"
        }.joined()
        return ProviderHTTPResponse(statusCode: 200, headers: ["content-type": "text/event-stream"], body: Data(wire.utf8))
    }
}

private func body(_ request: URLRequest) throws -> Object {
    let data = try #require(request.httpBody)
    return try #require(JSONSerialization.jsonObject(with: data) as? Object)
}

private func blocks(_ payload: Object, _ type: String) throws -> [Object] {
    let messages = try #require(payload["messages"] as? [Object])
    return messages.flatMap { $0["content"] as? [Object] ?? [] }.filter { $0["type"] as? String == type }
}

private func checkNames(_ payload: Object, _ expected: String) throws {
    let tools = try #require(payload["tools"] as? [Object])
    #expect(tools.map { $0["name"] as? String } == [expected])
    #expect(try blocks(payload, "tool_use").map { $0["name"] as? String } == [expected])
}

@Suite(.timeLimit(.minutes(1)))
struct A1ClaudeCodeToolNamesTests {
    private let oauth = "sk-ant-oat-test"
    private var model: Model { makeModel() }
    private func makeModel(native: Bool = false) -> Model {
        Model(id: "claude-haiku-4-5", name: "Test Claude", api: .anthropicMessages,
            provider: "anthropic", baseUrl: "https://anthropic.example", reasoning: false, input: [.text],
            cost: .init(input: 0, output: 0, cacheRead: 0, cacheWrite: 0), contextWindow: 200_000, maxTokens: 100,
            compat: OpenAICompat(supportsMidConvoSystemMessages: native, supportsMidConvoToolChanges: native,
                supportsMessageThreads: true))
    }
    private let read = AITool(name: "read", description: "Read a file", parameters: [
        "type": AnyCodable("object"), "properties": AnyCodable(["path": ["type": "string"]]), "required": AnyCodable(["path"])])
    private let user = Message.user(UserMessage(content: .text("Read a.txt"), timestamp: 1))
    private let result = Message.toolResult(ToolResultMessage(toolCallId: "toolu_1", toolName: "read",
        content: [.text(TextContent(text: "hello"))], isError: false, timestamp: 3))

    private var transcript: TranscriptContext {
        let call = ToolCall(id: "toolu_1", name: "read", arguments: ["path": AnyCodable("a.txt")])
        let reply = AssistantMessage(content: [.toolCall(call)], api: model.api, provider: model.provider,
            model: model.id, usage: .init(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
            stopReason: .toolUse, timestamp: 2)
        return normalizeContext(Context(messages: [user, .assistant(reply), result], tools: [read]))
    }

    private func simple(_ provider: ApiProvider) async throws -> Object {
        let client = ToolNamesClient()
        let options = SimpleStreamOptions(apiKey: oauth, httpClient: client, maxRetries: 0)
        let reply = await provider.streamSimple(model, transcript, options).result()
        #expect(reply.stopReason == .stop)
        return try body(#require(await client.requests.first))
    }

    @Test func defaultSimpleUsesClaudeCodeNames() async throws {
        try checkNames(await simple(anthropicMessagesApi()), "Read")
    }

    @Test func simpleUsesProviderSetting() async throws {
        let api = anthropicMessagesApi(settings: .init(claudeCodeToolNames: false))
        try checkNames(await simple(api), "read")
    }

    private func request(_ rename: Bool, key: String? = nil) async throws -> URLRequest {
        let client = ToolNamesClient()
        let options = AnthropicOptions(apiKey: key ?? oauth, httpClient: client, maxRetries: 0, claudeCodeToolNames: rename)
        let reply = await streamAnthropic(model: model, context: transcript, options: options).result()
        #expect(reply.stopReason == .stop)
        return try #require(await client.requests.first)
    }

    @Test func singleRequestKeepsLocalNames() async throws {
        try checkNames(body(await request(false)), "read")
    }

    @Test func optOutKeepsOAuthIdentity() async throws {
        let request = try await request(false)
        let system = try #require(body(request)["system"] as? [Object])
        #expect(system.map { $0["text"] as? String } == ["You are Claude Code, Anthropic's official CLI for Claude."])
        #expect(request.value(forHTTPHeaderField: "x-app") == "cli")
        #expect(request.value(forHTTPHeaderField: "user-agent")?.hasPrefix("claude-cli/") == true)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(oauth)")
        let beta = request.value(forHTTPHeaderField: "anthropic-beta")
        #expect(beta?.contains("claude-code-20250219") == true)
        #expect(beta?.contains("oauth-2025-04-20") == true)
    }

    @Test func apiKeyNeverRenames() async throws {
        let payload = try body(await request(true, key: "test-key"))
        try checkNames(payload, "read")
        #expect(payload["system"] == nil)
    }

    @Test func fullStreamUsesProviderSetting() async throws {
        let client = ToolNamesClient()
        let api = anthropicMessagesApi(settings: .init(claudeCodeToolNames: false))
        let options = StreamOptions(apiKey: oauth, httpClient: client, maxRetries: 0)
        _ = await api.stream(model, transcript, options).result()
        try checkNames(body(#require(await client.requests.first)), "read")
    }

    @Test(arguments: [true, false])
    func requestWinsOverSettings(rename: Bool) async throws {
        let client = ToolNamesClient()
        let settings = AnthropicMessagesSettings(claudeCodeToolNames: !rename)
        let options = AnthropicOptions(apiKey: oauth, httpClient: client, toolChoice: .tool(name: "read"),
            maxRetries: 0, claudeCodeToolNames: rename)
        _ = await settings.stream(model: model, context: transcript, options: options).result()
        let payload = try body(#require(await client.requests.first))
        try checkNames(payload, rename ? "Read" : "read")
        // Swift-only: a forced choice follows the declared names (the tag passes it unchanged).
        #expect((payload["tool_choice"] as? Object)?["name"] as? String == (rename ? "Read" : "read"))
    }

    @Test(arguments: [true, false])
    func inlineToolChangesUseDeclarationNames(rename: Bool) async throws {
        let client = ToolNamesClient()
        let model = makeModel(native: true)
        let write = AITool(name: "write", description: "Write", parameters: ["type": AnyCodable("object")])
        let update = SystemMessage(content: .text(""), toolsAdded: [write], toolsRemoved: [.init(name: "read")])
        let context = TranscriptContext(messages: transcript.messages + [.system(update)])
        let options = AnthropicOptions(apiKey: oauth, httpClient: client, maxRetries: 0, claudeCodeToolNames: rename)
        _ = await streamAnthropic(model: model, context: context, options: options).result()
        let payload = try body(#require(await client.requests.first))
        let expected = rename ? "Read" : "read"
        let tools = try #require(payload["tools"] as? [Object])
        #expect(tools.map { $0["name"] as? String } == [expected, "__pi_deferred_placeholder__"])
        #expect(tools.first?["cache_control"] != nil)
        #expect(try blocks(payload, "tool_use").first?["name"] as? String == expected)
        let removed = try #require(blocks(payload, "tool_removal").first?["tool"] as? [String: String])
        #expect(removed == ["type": "tool_reference", "name": expected])
        let added = try #require(blocks(payload, "tool_addition").first?["tool"] as? Object)
        #expect((added["definition"] as? Object)?["name"] as? String == (rename ? "Write" : "write"))
    }

    @Test(arguments: [true, false], [true, false])
    func localReplyAndThreadReplay(rename: Bool, serverBlock: Bool) async throws {
        try await checkThread(rename: rename, serverBlock: serverBlock, changeSetting: false)
        try await checkThread(rename: rename, serverBlock: serverBlock, changeSetting: true)
    }

    private func checkThread(rename: Bool, serverBlock: Bool, changeSetting: Bool) async throws {
        let client = ToolNamesClient(replyName: rename ? "Read" : "read", serverBlock: serverBlock)
        let session = UUID().uuidString
        defer { try? cleanupSessionResources(session) }
        var options = AnthropicOptions(apiKey: oauth, httpClient: client, cacheRetention: .short,
            sessionId: session, maxRetries: 0, claudeCodeToolNames: rename)
        let context = normalizeContext(Context(messages: [user], tools: [read]))
        let reply = await streamAnthropic(model: model, context: context, options: options).result()
        guard case .toolCall(let call) = reply.content.last else {
            Issue.record("Missing reply tool call")
            return
        }
        #expect(call.name == "read")
        if serverBlock {
            let stored = try #require(reply.providerContent?.value as? [Object])
            #expect(stored.last?["name"] as? String == "read")
        }
        let followUp = normalizeContext(Context(messages: [user, .assistant(reply), result], tools: [read]))
        if changeSetting { options.claudeCodeToolNames = !rename }
        _ = await streamAnthropic(model: model, context: followUp, options: options).result()
        let replay = try body(#require(await client.requests.last))
        if !changeSetting {
            #expect(replay["thread"] as? [String: String] == ["type": "continue", "previous_message_id": "msg_1"])
            return
        }
        #expect(replay["thread"] as? [String: String] == ["type": "create"])
        try checkNames(replay, rename ? "read" : "Read")
        if serverBlock {
            #expect(try blocks(replay, "server_tool_use").first?["name"] as? String == "web_search")
        }
    }
}
