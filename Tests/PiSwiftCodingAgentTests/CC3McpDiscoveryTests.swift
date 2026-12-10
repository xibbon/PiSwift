import Foundation
import Testing
import PiSwiftAI
@testable import PiSwiftCodingAgent

// v1.9.0 packages/mcp/src/result-schema.ts:10–22,34. Each tool uses the same content item.
@Test(.timeLimit(.minutes(1))) func cc3McpApiDeclaresOneContentTypeForTwoTools() async throws {
    let fixture = C1McpFixture(tools: ["find", "read"])
    await fixture.start()
    defer { Task { await fixture.close() } }
    let session = try await c1ScriptSession(entry: c1Entry("docs"), fixture: fixture)
    defer { session.dispose() }
    _ = await session.hookRunner?.emit(SessionStartEvent())
    c1QueueToolCalls([ToolCall(id: "api", name: "codemode", arguments: [
        "code": AnyCodable(#"return await api("mcp__docs")"#)
    ])], in: session)

    try await session.prompt("List the docs tools")
    _ = await session.hookRunner?.emit(SessionShutdownEvent(reason: .quit))

    let answer = try c1ScriptResult(session)
    #expect(answer.contains("tools.mcp__docs__find("))
    #expect(answer.contains("tools.mcp__docs__read("))
    #expect(answer.components(separatedBy: "type McpContent = ").count - 1 == 1)
    #expect(answer.components(separatedBy: "content: McpContent[]").count - 1 == 2)
}
