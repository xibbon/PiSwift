import PiSwiftAI
import PiSwiftCodemodeRuntime
import Testing

@Suite
struct HiddenGlobalTests {
    private func execute(_ code: String, deterministic: Bool, watchdog: Bool) async throws -> CodemodeExecutionResult {
        let globals = [CodemodeRuntimeGlobal(name: "api", spread: true)]
        if deterministic {
            let run = try await JSCCodemodeEngine.start(code: code, name: "guest.js", options: .init(
                startedAt: 0, seed: 1, globals: globals, timeoutMs: 5_000, forceWatchdog: watchdog,
                onCall: { _, run in await run.abort(message: "Unexpected host call") }))
            return await run.result.execution
        }
        let result = await JSCCodemodeEngine.execute(code: code, tools: [], globals: globals, timeoutMs: 5_000,
                                                     forceWatchdog: watchdog) { _ in .init(ok: false) }
        return result.execution
    }

    // sandbox.test.ts:461 · says when the script's own declaration hides a global
    @Test(arguments: [false, true], [false, true])
    func scriptDeclarationHidesGlobal(deterministic: Bool, watchdog: Bool) async throws {
        let cases = [
            (#"const api = await api("x")"#, "api", true),
            ("let tools = tools.bash", "tools", true),
            (#"const text = text("a"); return text;"#, "text", true),
            ("{ x; let x = 1 }", "x", false),
            ("const value = later; const later = 1; return value;", "later", false),
            (#"const api = "local"; { x; let x = 1 }"#, "x", false),
        ]
        for (code, name, isGlobal) in cases {
            // Catch the engine's own message before the prelude formats the error.
            let caught = try await execute("try { \(code) } catch (e) { return e.message; }",
                                           deterministic: deterministic, watchdog: watchdog)
            let native = try #require(caught.returnedValue?.value as? String)
            let named = "Cannot access '\(name)' before initialization."
            #expect(native == named || native == "Cannot access uninitialized variable.")

            let result = try await execute("\n" + code, deterministic: deterministic, watchdog: watchdog)
            let failure = try #require(result.failure)
            let expected = isGlobal && native == named
                ? "\(name) is not initialized: the script declares its own \(name), which hides the global \(name); name the variable differently"
                : native
            #expect(failure.name == "ReferenceError")
            #expect(failure.message == expected)
            let stack = try #require(failure.stack)
            #expect(stack.split(separator: "\n").first == "ReferenceError: \(expected)")
            #expect(stack.contains(deterministic ? "/guest.js:2:" : "/codemode.js:2:"))
        }
    }

    @Test(arguments: [false, true])
    func validLocalShadowAndUnidentifiedErrors(deterministic: Bool) async throws {
        let result = try await execute("const tools = 1; return tools;", deterministic: deterministic, watchdog: false)
        #expect(result.returnedValue == AnyCodable(1))
        for (name, message) in [
            ("ReferenceError", "Cannot access uninitialized variable."),
            ("TypeError", "Cannot access 'api' before initialization."),
        ] {
            let result = try await execute("const api = 1; throw new \(name)(\"\(message)\")",
                                           deterministic: deterministic, watchdog: false)
            #expect(result.failure?.message == message)
        }
    }
}
