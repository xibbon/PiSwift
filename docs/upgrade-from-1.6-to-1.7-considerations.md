# Upgrade from 1.6 to 1.7: considerations for the team that upgrades the Agent

**Applies to:** an application that embeds PiSwift, MiniTui or PiSwiftTui (for example Xogot) and moves from the port of `pi-mono` v1.6.0 to the port of v1.7.0 (it includes v1.6.1).
**State on 2026-11-29:** the port is complete. PiSwift `72cbc1f`, PiSwiftTui `528d430`, MiniTui `c27bb42` (all local, not pushed). 8,462 tests pass (the two fixed-port OAuth tests need local port 53692 free: section 10). The iOS Simulator builds of PiSwiftCodingAgent, PiSwiftCodingAgentDurable and PiSwiftDurableJSC pass.

Each section says what changed, what you must do, and where the detail is. The reports are in `intake-v1.7.0/orders/`. The other records are `sync-plan.md` (section "v1.7.0 Upgrade Plan", table "Upgrade notes"), `follow-ups.md` §26 and `Porting-Guide.md` §7.19.

**Not in this port (decided 2026-11-28):** the `pi-image` and `pi-decision` APIs (postponed), Radius, and, as before, `apps/*`, the Chord v2 store, llama.cpp, the remote environment and managed self-update. Section 9 lists them.

## 1. Summary: what you must do

| # | Action | Who is affected | Section |
|---|---|---|---|
| 1 | Replace model ids that 1.7 removed; read the new defaults; never call `getModel(provider: KnownProvider, …)` with a stored id | Every host | 2.1 |
| 2 | Remove calls to the install telemetry API; expect provider attribution headers on every request | Every host | 3.1 |
| 3 | Move the notice switch to the four `notices.*` keys | Hosts with their own settings UI or transcript notices | 3.2 |
| 4 | Do not wait for `agent_settled` after `/compact`, automatic compaction or tree navigation | Hosts that observe session events | 3.3 |
| 5 | Count `onResponse` per HTTP attempt; update exact matches of error texts; expect more retries | Hosts with request logging or error matching | 4.1 |
| 6 | Keep the new optional fields (`imageOutput`, `fullOutputError`, `responseId`, `availableClassifierModelIds`, the signature forms) when you store or forward data | Hosts with their own storage, RPC or proxy | 4.2 |
| 7 | Show a stored credential that does not resolve as "stored key did not resolve"; call `refreshProviderAuthStatus` after an external save | Hosts with a login UI | 3.4 |
| 8 | MiniTui: optionally report OSC 7577 program resume; use `confirmAutocomplete()`; expect single line breaks in Markdown | Hosts with MiniTui components or their own terminal host | 6 |
| 9 | Durable only: `CommitResult` enum, `admit(tx, draft)`, tagged `SignalState` in task results | Hosts that use `PiSwiftDurable` | 7 |
| 10 | Read the list of items that are not ported | Every host | 9 |
| 11 | Read the review fixes: call `resolveUnknownStoredProviderAuth()` if you create a `ModelRegistry` yourself; dialog `signal`/`timeout` now act | Hosts with their own registry, dialog host or settings | 12 |

If your application does not use `PiSwiftDurable`, section 7 does not apply to you. If it does not use MiniTui, section 6 does not apply to you.

## 2. Models and providers

### 2.1 Catalog and defaults

The built-in catalog is regenerated at the tag (P7): chat 1,660 → 1,630, image 74 → 71, classifier 80 → 83 (Radius not included).

- **Removed:** among others GPT-4, GPT-4 Turbo, GPT-4.1 nano, o1, o1-pro, o3-mini, o4-mini and other old OpenAI and Azure rows; GitHub Copilot `claude-opus-5` and `gpt-5.6-terra`; Ant Ling Ling 2.6 and Ring 2.6; `qwen4-max-preview` (now `qwen4-max`) on the four Qwen Token Plan providers; several Mistral, Cloudflare, Groq, Together, OpenCode and Hugging Face rows.
- **Added:** GPT-6 healthcare rows (OpenAI, Azure), Ant Ling Ling 3.0/3.1/3.2, GLM 5.4 (Zai), new Fireworks, Together and OpenRouter rows, Copilot `gpt-6-luna-decisions` (an OpenAI Decisions classifier with image input).
- **Defaults changed:** Ant Ling `Ling-3.1-flash`, Mistral `mistral-medium-latest`, Cloudflare Workers AI `@cf/zai-org/glm-5.3`, Cloudflare AI Gateway `workers-ai/@cf/zai-org/glm-5.3`. The Qwen Token Plan defaults stay `qwen3.8-max` (the upstream changelog says otherwise; the tag's code does not).
- **What you must do:** a stored model id can be gone. `getModel(provider: KnownProvider, modelId:)` calls `fatalError` for an unknown id: use the optional string-provider lookup or `ModelRegistry.find`. Offer thinking levels from `getSupportedThinkingLevels`, not from a fixed list (section 2.2).
- The version strings and the `User-Agent` say `1.7.0`.

### 2.2 Provider behavior

- **GitHub Copilot (P2, P3):** Claude and GPT-6 models keep the prompt cache across thinking-level and tool changes: the changes are sent inside the conversation. Copilot Claude has a 300 s / 3,600 s prompt cache and cache warming. Copilot Completions follow-up turns replay `reasoning_text` with `reasoning_opaque`: keep `thinkingSignature` unchanged when you store sessions (old forms still decode). Copilot Responses models use the catalog compat (Swift's old all-false Copilot defaults are gone).
- **Copilot decision models per account (P3):** `OAuthCredentials` has the optional `availableClassifierModelIds`; `auth.json` writes the key only when present. Missing means all classifiers, as before. The available lists honor it; a direct call is sent (as upstream). An existing login must refresh or log in again to record the list.
- **Amazon Bedrock (P3):** Kimi K3/K3.1 no longer get earlier reasoning back. Kimi K3.1 offers `off` to `max` (`off` sends `reasoning_effort: "none"`); GLM 5.3 offers `low` to `max`.
- **Google and Vertex (P4):** Gemini 3+ ids (also with a prefix or `gemini-live-`, any case) use strict tools by default; `compat.supportsStrictMode` in `models.json` now overrides strict mode only. `xhigh` sends `XHIGH` for thinking-level models; the budget table changed (2.5 Flash-Lite minimal 512). New enum cases `GoogleApiThinkingLevel.xhigh` and `ResolvedGoogleThinkingLevel.xhigh`: an exhaustive switch in your code must add them.
- **Ant Ling (P2):** `thinkingFormat: "ant-ling"` in `models.json` is a deprecated alias of `"deepseek"` and sends the same request (`thinking.type`, no `reasoning_effort`).
- **Codex (P6):** the first selected effort is the top-level `reasoning.effort`; later changes come as `configuration_update` items only when the level changes. Replayed Responses tool calls carry `status: "completed"`.

### 2.3 Image and classifier usage and cost

- New optional public `Usage.imageOutput` (image tokens, a subset of `output`) and `ModelCost.imageOutput` (image output price) (P1). `calculateCost` prices image tokens at `imageOutput`; **without the provider's split, all output of a model with an image rate is priced at that rate** (the tag's rule: the image price never undercharges).
- OpenRouter images (P6): `ImagesOptions.aspectRatio` and `size` are sent as `image_config`. A response with no choices, a provider error or a non-success finish reason is now an **error result** (`stopReason: error`, the tag's message); before, it could look like an empty success. The response id and usage stay on the error result. A valid provider bill (also zero) replaces the estimate and sets `cost.totalFromProvider`.
- New optional `ClassifierResult.responseId` (System One, P6).
- `models.json` accepts `cost.imageOutput` in a model or a model override (not at provider level) and `compat.supportsReasoningReplay`.

## 3. Settings, attribution, session events and login

### 3.1 Install telemetry removed, attribution always on (CC1)

- **Removed public API:** `Settings.enableInstallTelemetry`, `SettingsManager.getInstallTelemetryEnabled()`, `setInstallTelemetryEnabled(_:)`. The key is dropped from `settings.json` on the next save. `enableAnalytics` stays.
- **Provider attribution headers are always sent** (OpenRouter `HTTP-Referer` and `X-OpenRouter-Title`, OpenCode `x-opencode-client: pi`, NVIDIA). `PI_TELEMETRY=0` no longer turns them off. An explicit `ClientIdentity` from the host still wins.

### 3.2 Notices (CC1, CT1a)

- `showCacheMissNotices` is replaced by four keys: `notices.cacheMisses`, `notices.cacheWarming`, `notices.compactionCosts`, `notices.reasoningDrops` (all default `false`). A saved old boolean is read into all four (keys that are already set win); the next save writes only `notices`.
- New `getNotices()` and `setNotice(_:shown:)`. `getShowCacheMissNotices()` and `setShowCacheMissNotices(_:)` are deprecated for one sync (the getter is true only when all four are shown).
- **What you must do:** read the matching key at each transcript gate (cache-miss notice, cache-warming cost, compaction and branch-summary cost, dropped-reasoning notice); `pi` shows a Notices submenu with four switches.

### 3.3 Session events (E-FLAKE-P)

- **Manual `/compact`, automatic compaction and tree navigation no longer emit `agent_settled`** (as the tag; Swift did, from a detached task). They resolve the idle wait. A host that waited for `agent_settled` after these operations must use `waitForIdle()` or the state (`isCompacting`, the stored entry). Manual compaction emits no `.entryAppended` for its entry.
- `prompt()` during `agent_settled` still returns at once; the prompt runs after the settled handlers.

### 3.4 Credentials and diagnostics (CC3, CT1a)

- A stored credential whose `!command` fails is `ProviderAuthStatus(configured: false, source: "stored")`. Status reads run no command: they use the last asynchronous refresh. After you save a credential outside `ModelRegistry`, call `await refreshProviderAuthStatus(provider)`. Saving a `!command` key runs it again on next use. `pi` shows ` • stored key did not resolve` in `/login`.
- An invalid `models.json` adds the warning `models.json error: <error>` to the runtime diagnostics. Report it once through `takeUnreportedDiagnostics()`; it does not end print, JSON or RPC mode. A list-only path (such as `--list-models`) has no runtime: refresh the registry offline and report it yourself.
- `!!` output no longer counts toward the context estimate (compaction starts later).

## 4. Changes that the model, the user or stored data can see

### 4.1 Requests, retries and errors (P4, P5)

- **`onResponse` is now called for every HTTP response, including failed attempts that are retried or terminal** (not for a network error without a response). Classifier callbacks run before the body is read. Count callbacks per attempt.
- **More errors are retried:** HTTP 525, queue ceilings, fast rate increases, temporary provider outages, Anthropic `"type":"api_error"`, gateway failures in the middle of a stream, OpenRouter empty responses. Count attempts, not requests, in logs.
- **Changed error texts** (exact matches in your code must change): Mistral `Provider stopped with: error` (no ` (server error)`); unknown Completions reasons `Provider finish_reason: <reason>`; unknown Google, Vertex, Anthropic, Responses, Azure and Codex reasons `Unhandled stop reason: <reason>`; OpenRouter errors can end with ` (native_finish_reason: <NATIVE>)` and `rawStopReason` can be `stop.<NATIVE>`; Google blocked prompts and incomplete streams have new texts with the block reason and safety ratings or the chunk count.
- A malformed Codex SSE frame is now the error `Invalid Codex SSE JSON: …` (it was dropped silently). An error code that only contains `request_too_large` inside a longer identifier is no longer a context overflow. Anthropic non-strict tools keep the root `$schema`.

### 4.2 Stored data and wire fields

Keep these optional fields when you store, copy or forward data; all old data still loads:

- `Usage.imageOutput`, `cost.imageOutput`, `cost.totalFromProvider` (also in durable `pi.usage`).
- `BashResult.fullOutputError`, bash tool details `fullOutputError`, stored `BashExecutionMessage.fullOutputError`; structured tool output `full_output_error` (only when that output lost bytes).
- `ClassifierResult.responseId`; `OAuthCredentials.availableClassifierModelIds`; Copilot `thinkingSignature` forms with `reasoning_opaque`.
- RPC (CT1b): the bash result has `fullOutputError`; usage carries `cacheWrite1h`, `reasoning`, `imageOutput`, `totalFromProvider`; models carry `cost.imageOutput` and the new compat fields. RPC dialog requests are unchanged (no `blockedKind`, as the tag).

### 4.3 Tools (CC2, CC4)

- Bash: a full-output save that fails no longer fails the tool. The result keeps the output tail with `[... <n> bytes omitted ...]`. The model sees `Could not save the full output: <error>` in the truncation footer, or `Output truncated. Could not save the full output: <error>` in stored history (`[Output truncated]` without a path or error). An overlong last line followed only by blank lines keeps its end. Show the reason once and keep `truncated` as given.
- Codemode: `models.generateImages(model, context, { aspectRatio, size })`; unknown keys and empty or non-string values fail before the provider call with `… Expected options: { aspectRatio?, size? }. See "Generate images" in <docs>.`. Codemode usage JSON has optional `imageOutput` and `cost.totalFromProvider`; classifier results optional `responseId`. The bundled `codemode.md` is the tag's (JavaScriptCore wording kept).

### 4.4 MCP (P8)

- New public PiSwiftMCP `createMcpResultSchema(_:)`, `toMcpModelContent(server:result:options:)` and `McpModelContentOptions` (the saver is explicit). The coding-agent `mcpResultSchema` and `mcpModelContent` are deprecated forwards.
- Servers that echo a numeric request id or progress token as a decimal string (`"1"` for `1`) now work (before: a timeout).

### 4.5 The `pi-coding-agent` sample (CT1a, CT1b, CT2)

- `pi --agent-dir <dir>` selects the profile (config, auth, models, sessions, tools; also for child processes).
- On exit a saved session prints `To resume this session:` and `pi [--agent-dir <abs>] [--session-dir <dir>] --session <id>`. Terminals that set `OSC7577_TOKEN` get an OSC 7577 resume command with the same session arguments, the restriction and resource flags as typed (never `--api-key`) and the session cwd; quitting clears it, a terminal-driven exit keeps it.
- Dialogs report OSC 7501 `blocked` with their kind (`permission` for confirm, `question` for select and input, or `ExtensionUIDialogOptions.blockedKind`) and the first title line.
- First setup shows the colored logo and asks only about anonymous usage data (no theme step).
- Alt+Enter applies a selected completion; key hints name the configured keys; `/resume` can rename a session; an oversized Mermaid diagram shows its source and `Mermaid diagram not rendered: needs <n> columns, <m> available`; the external editor reports a temp-file error as `External editor failed: <reason>; prompt unchanged`; the `/bug` hint has the tag's text.

## 5. Library helpers for hosts (CC4)

- New `ExtensionUIDialogOptions.blockedKind`; the host applies the defaults (`permission` for confirm, `question` for select and input) and reports only the first title line.
- New `usesDefaultAgentDir()`, `SessionManager.isPersisted()`, `SessionManager.usesDefaultSessionDir()` (with the existing `getSessionFile`, `getSessionDir`, `getSessionId`, `getCwd`) to build a resume command.
- A CLI host must set `PI_CODING_AGENT_DIR` from `--agent-dir` before it reads settings, auth, migrations, models or tool paths, and must remove `OSC7577_TOKEN` (`takeProgramResumeToken()`) before it starts child processes.
- `ToolManager` resolves its bin directory when it is used (not at init).

## 6. MiniTui

- **New public OSC 7577 API (MT1):** `ProgramResumeCommand`, `ProgramResumeSender`, `formatProgramResume` (returns `nil` when the command is not reportable: then send `formatProgramResumeClear`), `formatProgramResumeClear`, `takeProgramResumeToken` (call it before you start any child). OSC 7501 stays in `TUI.setProgramStatus`.
- `Editor.confirmAutocomplete()` (`open`; result `.none` / `.applied` / `.submit`) for subclasses; `addToHistory` moves an equal prompt to the top.
- **Markdown keeps single line breaks inside a paragraph** (as upstream; MiniTui joined them with a space). Snapshot tests of model text can change.
- `SettingsList` hints name the configured keys (an optional keybindings manager); no OSC 8 link for URLs above 8,192 UTF-16 units; Kitty image ids in 1…0x7fffffff (Konsole); an appended image that fits the screen scrolls without clearing scrollback; a failed crash-log write is reported as such; bracketed paste is scanned linearly.
- **Performance (MT2):** a long word or token without spaces no longer freezes the screen (wrapping was quadratic: 4 s for 44 KB, now about 20 ms). No API change.

## 7. Durable hosts only

### 7.1 Stored data

- No storage format change. New Swift-created SQLite files have the tag's exact DDL text and JSONL task records the tag's key order (byte-equal with TypeScript-written files); existing files open unchanged (DV3).
- A task result that encodes `SignalState` now writes `{"kind":"value","value":…}` / `{"kind":"expired"}`; old untagged results still load; stored signal memos do not change (DV1). Hosts with their own decoder of stored task results must accept both forms.
- `pi.usage` and tool/summary usage keep `imageOutput` and `cost.totalFromProvider` (before, Swift dropped `totalFromProvider`).
- Proved: these records move between TypeScript and Swift in both directions on SQLite and JSONL (DV3 cells; `check-all.mjs` 0 GAP cells).

### 7.2 Source-breaking changes

- **`CommitResult` is an enum:** a custom `DurableStorage` returns `.stored(count)` or `.refused(stored: count, error: error)`; a thrown error stays an unknown outcome. `CommitResult(stored:refused:)` is deprecated for one sync.
- **Transaction admission is `admit`:** `Conversation.admit(tx, draft)` and `ConversationHandle.admit(tx, draft)`; `submit(tx, draft)` forwards for one sync; `submit(draft, context:)` is unchanged.

### 7.3 Fixes

- The session writer treats a refusal only as the refusal of the first unstored batch (as the tag).
- After a restart a nested tool call's live slot shows its saved arguments again (DV3).
- Long lines and many short lines are read linearly by `LocalTextLineReader` (DV2).

## 8. Performance

- MiniTui render path linear for long words (MT2, nine sites).
- `LocalTextLineReader`: one 4 MiB line 140,509,184 → 4,194,304 scanned bytes; 100,000 short lines 9,999,900,000 → 300,000 copied bytes (DV2).
- Known, not changed: `StdinBuffer.extractCompleteSequences` and `Editor.indexOfChar` are quadratic in their input (follow-ups §26); the streaming tool-argument parser still copies its preview (follow-ups §24).

## 9. Not ported

- `pi-image` and `pi-decision` (postponed by decision 2026-11-28), Radius (models, images, decisions, configuration).
- As before: `apps/p2`, `apps/p2-mac`, `apps/p3`; the Chord v2 host and store and durable `StoreStorage`; IndexedDB storage; llama.cpp and `/llama`; the remote environment (`packages/env`); managed self-update; the standalone binary and Windows-only paths; install telemetry reporting (Swift never had it).
- RPC dialog requests carry no `blockedKind` (as the tag).

## 10. State and how to verify

- Final closeout run 2026-11-29 (`intake-v1.7.0/closeout-final.log`): **8,462 tests** — PiSwift 6,540 (Schema 113, AI 1,411, Agent 106, MCP 205, PiMCPAdapter 84, PiSwiftTests 1, PiReviewExtension 8, SyntaxHighlight 16, PiCodexImageGen 57, Telemetry 9, Chord 273, Durable 1,986, CodingAgentDurable 179, CodemodeRuntime 35, DurableJSC 36, CodingAgent 2,021 serial), PiSwiftTui 1,092 (CLI 273, Tui 795, SystemTheme 24), MiniTui 830. Before the upgrade: 8,302.
- All pass except `anthropicFallsBackToFreePortWhenPreferredPortIsInUse` and `anthropicUsesTheFreePreferredPortForBrowserLogin`: another process on the port machine held local port 53692 during the whole upgrade (check with `netstat -an | grep 53692`; run them again with the port free).
- Two-language durable proof: `cd PiSwift && node Scripts/durable-fixtures/check-all.mjs` → 46 durable generators, 7 export checks, 5 chord generators, 0 GAP cells.
- Catalog: the generated fixtures equal the hydrated tag data (0 differences, `node Scripts/verify-ai-catalog-fixtures.mjs`); pi.dev's 1.7.0 catalog differs only in live-source provider data.
- iOS Simulator: `xcodebuild -scheme <PiSwiftCodingAgent | PiSwiftCodingAgentDurable | PiSwiftDurableJSC> -destination "generic/platform=iOS Simulator" build` passes.
- Verify in your host: run the §6 commands of `Porting-Guide.md`, then your own suite; search your code for the removed and deprecated symbols in sections 3.1, 3.2, 4.4 and 7.2.

## 11. Checklist

- [ ] Replace removed model ids; no `getModel(provider: KnownProvider, …)` with a stored id.
- [ ] Remove the install telemetry API calls; accept attribution headers or set an explicit `ClientIdentity`.
- [ ] Read `getNotices()` at each notice gate; offer the four switches.
- [ ] Stop waiting for `agent_settled` after compaction and tree navigation.
- [ ] Count `onResponse` per attempt; update exact error-text matches.
- [ ] Keep the new optional fields in storage, RPC and proxies.
- [ ] Show unresolved stored credentials; call `refreshProviderAuthStatus` after an external save.
- [ ] MiniTui hosts: re-check Markdown snapshots (single line breaks); optional OSC 7577.
- [ ] Durable hosts: `CommitResult` enum, `admit`, tagged `SignalState` in task results.

## 12. Review fixes after the closeout (R1, R1t, R1m, 2026-11-29)

A code review of the slice found 12 defects. All are fixed (PiSwift `749eeef`, PiSwiftTui `f0333c6`, MiniTui `9aa58f3`).

- **Anthropic OAuth:** with cache retention `.none` (compaction, branch summaries), a subscription login sent only the Claude Code identity block. The system text is now the second block, as the tag.
- **Stored `!command` keys:** a new registry reads such a key as not configured until an async check. Call `await registry.resolveUnknownStoredProviderAuth()` before the first sync `hasConfiguredAuth` / `getProviderAuthStatus` read. `createAgentSession` and the sample CLI do this. A cancelled `refreshProviderAuthStatus` keeps the old status.
- **Dialogs:** `ExtensionUIDialogOptions.signal` and `.timeout` now act. On cancel or timeout the dialog closes and returns its default (`nil`, or `false` for confirm). A host with its own dialog UI can wrap it in `runExtensionDialog(options:defaultValue:operation:)`; it must also close its UI when the default is returned.
- **Streams:** an SSE consumer that stops (abort) now cancels the body reader, so the connection closes.
- **Settings:** `SettingsManager.inMemory(_:)` migrates legacy fields (`showCacheMissNotices`, legacy skill settings) as the JSON path does.
- **MCP:** the HTTP transport matches a response to a decimal string request id (`"7"`).
- **Bash:** the truncation note reports the right partial-line size; no temp file is written that the result does not name.
- **Proxy:** `reasoning` and `imageOutput` usage values are decoded.
- **Sample CLI:** the OSC 7577 resume command keeps `--flag=value`, `-m`, `--nc`, `--skills`, `--hook` and `--tool`. As the tag, it leaves out `--offline` and `--agent-dir`.
- **MiniTui:** a list item keeps bold, italic, code and link style across a soft line break.

