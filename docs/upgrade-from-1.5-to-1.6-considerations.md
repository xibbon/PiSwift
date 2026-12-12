# Upgrade from 1.5 to 1.6: considerations for the team that upgrades the Agent

**Applies to:** an application that embeds PiSwift, MiniTui or PiSwiftTui (for example Xogot) and moves from the port of `pi-mono` v1.5.2 to the port of v1.6.0.
**State on 2026-11-22:** the port is complete. PiSwift `1853b41` (v1.6.0 and the post-tag fix `e5d93ea0a`, section 2.3), PiSwiftTui `8a17fe1`, MiniTui `4668a55`. 8,177 tests pass. The iOS builds pass.

Each section says what changed, what you must do, and where the detail is. The reports are in `intake-v1.6.0/orders/`. The other records are `sync-plan.md` (section "v1.6.0 Upgrade Plan", table "Upgrade notes"), `follow-ups.md` §24 and `Porting-Guide.md` §7.17.

## 1. Summary: what you must do

| # | Action | Who is affected | Section |
|---|---|---|---|
| 1 | Replace model ids that 1.6 removed; do not offer thinking level `off` for GPT-6.2 | Every host | 2 |
| 2 | Call `takeUnreportedDiagnostics()` after startup and after each session replacement | Every host that uses `AgentSessionRuntime` | 3.1 |
| 3 | Subscribe to the session before you call `startExtensions()`; replace sessions with the `…Rebinding` methods | Every host that starts extensions or replaces sessions | 3.2 |
| 4 | Keep new message fields when you store or forward messages | Hosts with their own message storage or a proxy | 4 |
| 5 | Examine the tool and provider changes that the model can see | Every host | 4 |
| 6 | Pass `.capture` for package output if your host draws on the terminal | Terminal hosts that install packages | 5 |
| 7 | MiniTui: request a render when a component changes; optionally install the suspend handler | Hosts with their own MiniTui components | 6 |
| 8 | Durable only: migrate to the new tool, signal and namespace API; install image fitting | Hosts that use `PiSwiftDurable` | 7 |
| 9 | Read the list of items that are not ported | Every host | 9 |

If your application does not use `PiSwiftDurable`, section 7 does not apply to you. If it does not use MiniTui, section 6 does not apply to you.

## 2. Models and providers

### 2.1 Catalog
- The catalog is regenerated from the v1.6.0 data. Chat models: 96 added, 48 removed. Image models: 8 added. Classifier models: 18 added, 2 removed.
- New: GPT-6.2 Astra and GPT-6.2 Sol on `openai`, `azure`, `openai-codex` and `github-copilot`.
  - Prices (dollars for each million tokens): Astra 8 input, 40 output; Sol 2 input, 10 output. A long-context tier applies above 272K tokens.
  - Context: 272K on OpenAI; 1.05M on Azure and Copilot; on Codex, Sol 500K and Astra 272K.
  - These models have no thinking level `off`. OpenAI, Azure and Copilot have no `minimal`; Codex maps `minimal` to `low`.
- The removed chat ids are listed by provider in `intake-v1.6.0/orders/A4-report.md` §9 (Nvidia 8, OpenCode 8, OpenCode Go 1, OpenRouter 12, Qwen Team 2 in each region, Vercel 15).

**What you must do:**
- A stored session or setting can name a removed id. Select another model for it.
- Use the lookup that returns an optional for an id that you read from storage or from the user. The known-provider `getModel` stops the process for an unknown id.
- Do not offer `off` as a thinking level for GPT-6.2.

### 2.2 Defaults and providers
- The default model for `openai`, `azure` and `openai-codex` is `gpt-6.2-sol` (was `gpt-6.1-sol`, same price).
- Qwen: `qwen-token-plan` and `qwen-token-plan-cn` are named "Qwen Token Plan Team" and "Qwen Token Plan Team CN". The provider ids do not change. New key variables are read first: `QWEN_TOKEN_PLAN_TEAM_API_KEY`, `QWEN_TOKEN_PLAN_TEAM_CN_API_KEY`, `QWEN_TOKEN_PLAN_INDIVIDUAL_API_KEY`, `QWEN_TOKEN_PLAN_INDIVIDUAL_CN_API_KEY`. The shared `QWEN_TOKEN_PLAN_API_KEY` and `QWEN_TOKEN_PLAN_CN_API_KEY` are the fallback. The gateways changed; an old `aliyuncs.com` URL in a custom model still works.
- `VERSION` and `PI_AI_VERSION` are `1.6.0`. The default client identity and User-Agent say `pi/1.6.0`.

**What you must do:** update provider names and key help in your UI. Update tests that pin `pi/1.5.2`, or set your own `ClientIdentity`.

### 2.3 Classifier usage (post-tag fix `e5d93ea0a`, also ported)
- Classifier `Usage` (OpenAI Decisions `gpt-6-luna`, and the System One routes, which use the same parser) reports `input_tokens_details.cached_tokens` as `cacheRead` and `cache_write_tokens` as `cacheWrite`. Before, both were 0.
- These tokens are included in `input_tokens`. They are now removed from `input`: `input` is the uncached input only. `totalTokens` does not change (all input plus output). A detail larger than the input is clamped to the input.
- The catalog prices `gpt-6-luna` cache reads and writes at the input rate (0.1, and 0.2 above 272K tokens). The cost of a request does not change.

**What you must do:** if you show or store classifier `input`, add `cacheRead` and `cacheWrite` to get the full prompt size, or use `totalTokens`. Tests that pin `cacheRead == 0` for a response with cache details must change.

## 3. Session lifecycle

### 3.1 Diagnostics of a session's creation
- New: `AgentSessionRuntime.takeUnreportedDiagnostics() -> [ResourceDiagnostic]`.
- It gives each problem of a session's creation one time for the life of the runtime: an extension that failed to load, an `enabledModels` or `--models` pattern that matches nothing, and `Could not restore model <provider>/<model>. Using <fallback>`.
- The messages do not start with `Warning: `. A writer to stderr adds `Error: ` or `Warning: `.

**What you must do:** call it after startup and after each `/new`, `/resume`, `/fork`, clone, import and reload. Show each item: in your UI, or on stderr for a mode without a UI.

### 3.2 Extension lifecycle
- Extensions now see `session_start` before `resources_discover`, on startup, on each replacement and on reload. Before 1.6, Swift sent `resources_discover` first, during construction. An extension can now register resources in its `session_start` handler.
- New methods:
  - `AgentSession.startExtensions(_:)`, `reloadWithExtensions()`, `appendExtensionEntry(_:_:)`.
  - `AgentSessionRuntime.newSessionRebinding(_:)`, `forkRebinding(_:includeEntry:)`, `cloneAtLeafRebinding()`: each replacement is built by the runtime's factory.
  - `AgentSessionRuntime.setBeforeSessionInvalidate(_:)`: the handler is `async`, and the runtime awaits it after `session_shutdown` and before it disposes the old session. Pass a `@MainActor` closure to reset your UI.
- Deprecated: `AgentSessionRuntime.newSession(_:)`. The older `AgentSession.newSession`, `fork` and `cloneAtLeaf` still work, but they do not rebuild the services that depend on the working directory.
- An exception from an extension's `pi.events` handler goes to `HookRunner.onError` with the event `events:<channel>`. It is no longer written to stderr.
- MCP tools that `tool_search` loaded stay after a resume and a reload.

**What you must do:**
1. Subscribe to the session before you call `startExtensions()`. Then an `entry_appended` event from a `session_start` handler reaches you.
2. Use the `…Rebinding` methods. Do not emit `session_start` yourself after a replacement.
3. If you override the extension entry handler, call `appendExtensionEntry`.
4. Show `events:<channel>` errors as other extension errors.

The PiSwiftTui code is the reference: interactive mode (`orders/PT1-report.md`) and print, JSON and RPC modes (`orders/PT2-report.md`; `orders/C2-report.md` §6 has the call sequence for each mode).

## 4. Changes that the model, the user or stored data can see

### 4.1 Requests
- OpenAI Codex:
  - the system prompt is the first input item, with role `developer` (reasoning models) or `system`; there is no `instructions` field;
  - for models with `supportsMidConvoEffort`, the request has a fixed `reasoning.effort: "medium"` and the thinking level is a `configuration_update` input item;
  - `max_output_tokens` is sent, with a minimum of 16;
  - with transport `auto` or `websocket-cached`, a turn after the first sends only the new input items with `previous_response_id`;
  - a cached WebSocket is replaced after 45 minutes (was 55), and the 60-minute server limit is retried on a new connection.
- `openai-completions`: a reasoning model gets its system messages with role `developer` only when the provider is `openai` or the base URL contains `api.openai.com`. Other hosts (Azure, Groq, OpenRouter, custom) get `system`. `compat.supportsDeveloperRole` overrides.
- Mistral: tools are sent non-strict unless the model has `compat.supportsStrictMode: true`. New property `MistralConversationsCompat.supportsStrictMode`.
- Anthropic: message threads are on for any provider whose base URL is on `api.anthropic.com`. Non-strict tool schemas keep a root `additionalProperties`.
- Strict tools: a tool with `strict: prefer` and a schema node without a `type` (not an `enum`) is sent non-strict. With `strict: require` it fails locally.
- Google: finish reason `CONTINUATION` gives stop reason `.length`.
- More transport failures are retried within the existing retry budget: socket reset, abort, refused, timed out, broken pipe, and "Connection closed.".

**What you must do:** if you have an `onPayload` handler or a proxy for Codex, do not expect `instructions`, and keep the first input item and the `configuration_update` items. Check custom models that relied on `developer` on a host that is not OpenAI.

### 4.2 Messages and stored data
- Assistant messages of the OpenAI Responses, Azure Responses and Codex providers can carry the diagnostic `openai_input_transformations`: the reasoning items that OpenAI removed from a request, with the reason.
- Codex assistant messages store `providerThinkingLevel` and `responseId`.
- `Usage.reasoning` reads a top-level `reasoning_tokens` when the detail value is missing or zero.
- A tool call that an abort skips now gets the tool result `Operation aborted` (`isError`). An aborted batch stores one result for each call. Hooks do not run for a skipped call.
- Old session files load without a change.

**What you must do:** keep `diagnostics`, `providerThinkingLevel` and `responseId` when you save, forward or replay a message.

### 4.3 Tools
- `find`: a pattern with `/` is relative to the search directory. `src/*.ts` no longer finds `pkg/src/a.ts`; use `**/src/*.ts`. A leading `./` is ignored. An absolute pattern works. The `find` and `grep` parameter descriptions changed; the model sees them.
- `read`: for an image and a model without image input, the result has `details.imageUnsupportedByModel` (the model id). The stored text has no warning.
- HTML export: terminal hyperlinks (`http`, `https`, `mailto`) become links; other control sequences are removed.
- `AgentSession.getLastAssistantText()` skips an aborted or failed reply that has no text, so a copy action gives the earlier answer.

**What you must do:** prompts or skills that relied on the old `find` matching need `**/`. If you show a read warning, take it from `details`.

### 4.4 Notices
- New API `reasoningDropNotice(in:)` and `ThinkingDropNotice.text`, `.provider`, `.kind`, `.reasons`. One notice covers Anthropic thinking blocks and OpenAI reasoning items, for example `OpenAI dropped 2 reasoning items: prefix_mismatch (details in session)`. The old API stays.

### 4.5 The `pi-coding-agent` sample
- Interactive mode: startup and replacement problems appear in the chat one time; OpenAI notices show their reasons; the read card shows the image warning; git and npm output does not draw over the screen; `kill -TSTP` suspends as Ctrl+Z does.
- The exit hint is `To resume this session:` with `pi --session <id>` on the next line. `--session` now accepts a session id or an id prefix. A session of another project asks to fork it.
- Left, Right, Home and End in a search field no longer move the selection in the pickers.
- RPC: an extension error is the event `extension_error` with `extensionPath`, `event` and `error`. The Swift port sent `hook_error` with `hookPath` and `stack` before. In `RpcClient`, the case `hookError` is now `extensionError`.
- Print, JSON and RPC modes write diagnostics only to stderr.

**What you must do:** an RPC client must handle `extension_error`.

## 5. Package installs
- New: `PackageCommandOutput` (`.inherit` default, `.capture`) and `onPackageProgress`, on `DefaultResourceLoaderOptions` and `CreateAgentSessionOptions`; `DefaultPackageManager(…, commandOutput:, commandEnvironment:)`.
- With `.capture`: git and npm output never reaches the terminal; git and ssh cannot ask for a password; a failure has the last 8,000 characters of output and a hint about a credential helper or an ssh agent.

**What you must do:** if your host draws on the terminal, pass `.capture` and a progress callback for every session you build: the first one and each replacement.

## 6. MiniTui
- `Component.render(width:) -> [String]` does not change. `Container` and `Box` now reuse their output while their children give the same lines. A returned array is a value: a host can change its copy.
- In fullscreen mode, a frame that only moves the viewport (wheel, viewport keys, selection autoscroll) does not call `render(width:)`.
- Terminal images: a Kitty image stays after a resize; an image under a `TUI.showOverlay` rectangle is hidden while it is covered and comes back after; Markdown text that holds an image sequence keeps the image line unwrapped.
- New API `TUI.setSuspendSignalHandler(_:)` (main actor). While the TUI is started and a handler is set, an external `kill -TSTP` calls the handler. After `stop()` the default action applies.
- `Editor`: Enter on a path menu or a slash command argument menu accepts the completion and does not submit. `SettingsList`: cursor keys in the search field keep the selection.
- `Box.setBgFn` clears the cached lines.

**What you must do:**
1. A custom component that changes its output without a width change (text, focus, theme, a timer) must call the TUI's `requestRender()`. A component that relied on a scroll to render again shows stale output now.
2. A host that composes its own overlays outside the TUI must remove covered image sequences itself.
3. Optional: set a suspend handler that stops the TUI, sends SIGTSTP to the process, and starts the TUI again on SIGCONT.

## 7. Durable hosts only

### 7.1 Stored data
- New records: `pi.tool` v4, `pi.generation` v3, sleeps that wait for signals (no deadline), `any` waits, wake reasons, signal memos, `notify` on a submission, `onAbort: "keep"` in the inbox.
- A file with these records cannot be resumed by a v1.5.2 Harness, Swift or TypeScript: `task_too_old` or a decode error. The SQLite and JSONL layouts do not change.

**What you must do:** upgrade every reader and writer of a durable file together.

### 7.2 Source-breaking changes
| Change | What you must do |
|---|---|
| `TaskState.sleeping`, `TaskGraphState.sleeping`, `TaskInspectionState.sleeping` carry `until: Double?` | Handle a sleep without a deadline |
| New case `TaskGraphState.signalSleeping(phase:until:signals:)` | Add it to exhaustive switches |
| New `ToolSlot.Status.sleeping` and `.waiting` | Add them to exhaustive switches |
| New cases `SubmissionDraft.notifying` and `.withAbortPolicy` | Add them to exhaustive switches |
| `GenerationYield.continue` is optional; an `afterTools` closure returns `AfterToolsResult?` | Update hook code |
| Removed: `CodemodeNamespace`, its `prefix`, `namespaceOf`, `CodemodeToolOptions.namespaces` | Put a `ToolNamespace` on each extension |
| `codemodeFormatResult` is `async throws` | `try await` it |

### 7.3 New features
- **Signals:** `defineSignal(name:version:schema:migrate:)` gives a typed `SignalToken`. `Harness.signal(taskId:token:key:value:context:)` and `Transaction.signal` answer `delivered`, `duplicate`, `invalid`, `closed` or `not_found`. A task sleeps on signal keys with `TaskRuntime.sleep(signals:until:checkpoint:context:)` and reads the value with `readSignal`. A signal sleep needs no host timer.
- **Tools that park:** a tool returns `ToolExecutionOutcome` (`.result(…)` or `.park(ToolPark.sleep(…))` / `.park(.wait(…))`). While parked, it holds no invocation and its slot is `.sleeping` or `.waiting`. It runs again with `api.wake` and `api.checkpoint`. `ToolRegistration.cancel` cleans up an aborted parked call. The result-only initializers and `ToolRegistration.execute` are deprecated; they still work, and `execute` throws on a park.
- **Children:** `api.executeTool(_:arguments:context:wait: false, key:)` returns a `NestedToolCall` handle. `TaskOptions(…, key:)` finds the same child on a rerun. After a wake, every nested call and child task needs an explicit key.
- **Notify:** a `SubmissionDraft` with `withNotify(_:)` delivers the settled submission to a task as the built-in `SubmissionSettled` signal, in the commit that settles it.
- **Gates:** a `beforeTool` hook can return `BeforeToolResult(sleep: GateSleep(until:signals:))` to park a call before it runs. All gates run again on each wake, registry publication and open. `HookApi.now()` reads the Harness clock.
- **Kept input:** `SubmissionDraft.withAbortPolicy(draft, .keep)` stays queued through an abort.
- **Hook tasks:** `afterTools` and `onYield` hooks can start tasks. An `afterTools` task ends the run with `AfterToolsDecision(terminate: true)`. `onYield` review tasks keep the inputs open and continue the run with `YieldDecision(continue:)`. `RunEndTask` and `runEndTask` are renamed `HookTask` and `hookTask`; the old names are deprecated.
- **Image fitting:** `fitImage(bytes:mimeType:limits:…)`, `fitImages(content:limits:…)`, `imageLimits(_:)`, `createFitImagesExtension(processor:)`. Not installed by default. The fitted bytes come from ImageIO and differ from the TypeScript version; the limits and the notes are the same.
- **Durable `read`:** no stored warning about images; `details.imageUnsupportedByModel` instead.
- **Tool timing:** `durationMs` of a tool result spans from the first run to the result: hooks, parks and crash downtime are included.
- **Code mode:** the prompt lists each namespace as `## <name>` with its one-line description, without tool counts.
- **Close:** closing a Harness calls `cleanupSessionResources` for its provider sessions.
- **Subagents:** the stock `subagent` tool of `PiSwiftCodingAgentDurable` waits for its child with an open tool call, as the upstream README tool and example 21 do (upstream did not change this in 1.6). To make a subagent tool that parks until its child answers (no process needed while, for example, the child waits for a person), use the pattern of upstream example 43: submit the child input with `withNotify(_:)` and park on `SubmissionSettled`. The Swift port of example 43 is in `UpstreamD3bExamplesTests.swift`.

### 7.4 The host library (`PiSwiftCodingAgentDurable`)
- The stock `openDurable` fits tool images. The public `createCodingRegistry` does not: a host with its own registry installs `createFitImagesExtension`.
- `DurableHostController.submitInput(_:whenBusy:onAbort:)` fits image attachments and can keep input after an abort.
- `DurableHostController.deliverSignal(taskId:token:key:value:)` answers a waiting task.
- `DurableHostView` has `signalSleepingTasks`, `parkedTools`, `pendingReview`, `keptInputs` and `toolDurationMs`.
- The `pi durable` TUI sample shows these states: `Sleeping`/`Waiting` tool calls with their deadline, signal key or child tasks; `waiting for approval` for a gated call; `[Pending review]` on an answer under review; `kept after abort` on a queued input; a `Took` time that includes the time parked. It has no approve or answer action, because no stock extension installs a gate or a signal sleep.

**What you must do:**
1. Move your tools to the outcome API. A wrapper must forward parks with `executeOutcome`.
2. Install `createFitImagesExtension` with `NativeImageProcessor` if you build your own registry, and fit user attachments before you submit them.
3. Show parked calls, gates, signal waits, pending reviews (keep input open while `pendingReview` is set) and kept inputs.
4. To deliver a signal from outside: map a visible (task, signal, key) to your own question or approval, check the person or the webhook, call `deliverSignal`, and handle every `SignalResult`. Treat `duplicate` and `closed` as final.
5. Do not read `durationMs` as the time of the last attempt.

## 8. Performance
- MiniTui: an unchanged render of a 20,000-line tree takes 2.5 µs (was 531 µs). 100 wheel frames over 20,000 lines render the components 0 times (was 100). Column slicing of 10,000 rows takes 35 ms (was 181 ms).
- Durable: a change deep in a task ownership chain costs a constant number of steps (was O(N²) for a chain of N).
- Recorded, Swift only: the streaming tool-argument JSON parser can copy the growing argument text on each append (`follow-ups.md` §24).

## 9. Not ported
By decision: `apps/p2`, `apps/p2-mac`, `apps/p3`; the Chord v2 host, store and remote (no change in the part that durable uses); Radius; llama.cpp; the remote environment; managed self-update; the standalone binary and Windows fixes; npm dependency updates.

Older Swift gaps that are recorded and not in this range (`follow-ups.md` §24): a tool image for a text-only model is replaced by a placeholder only by the Mistral provider; `--fork <id>`; delete and rename in `/resume`; the `inherit` package output was never live on the terminal.

Recorded differences: a durable submission is checked against the published abort mark of its owner at admission (Swift threads); the TUI shows package progress in the chat after startup; strict durable decoders reject an empty signal list, an unknown wake reason or an unknown wait policy.

Proof limit: the Codex WebSocket turns with `previous_response_id` are tested with fake sockets only. A live check with a ChatGPT login is open (`follow-ups.md` §24).

## 10. State and how to verify

| Repository | Commit | Tests |
|---|---|---|
| PiSwift | `1853b41` | 6,360 |
| PiSwiftTui | `8a17fe1` | 1,018 |
| MiniTui | `4668a55` | 799 |

```
cd PiSwift
export PI_EXTENSION_SDK_PATH="$PWD/.build/out/Products/Debug"
swift build --build-tests
swift test --skip-build --filter 'PiSwiftDurableTests\.'
swift test --skip-build --no-parallel --filter 'PiSwiftCodingAgentTests\.'
node Scripts/durable-fixtures/check-all.mjs      # two-language durable proof
xcodebuild -scheme PiSwiftCodingAgentDurable -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

- The last line of `check-all.mjs` must report 0 GAP cells (45 durable generators, 7 export checks, 5 chord generators).
- The `pi-coding-agent` binary gives the same output as the 1.5.2 binary for print and JSON mode without credentials; only `--help` (four Qwen key lines) and `--version` differ.
- One recorded limit: the JavaScriptCore image test does not run on the iOS simulator. It passes on macOS, and the iOS targets build.
- This machine runs other test sessions; at load 40–55 every durable suite passed 30 of 30 full runs after the last fixes. If a test fails, run it alone before you look for a defect, and read its failure with the method of `Porting-Guide.md` §7.17–7.18.

## 11. Checklist
- [ ] Removed model ids are handled; GPT-6.2 has no `off` level in your UI (section 2).
- [ ] Classifier `input` is read as uncached input; cache tokens are in `cacheRead` and `cacheWrite` (section 2.3).
- [ ] `takeUnreportedDiagnostics()` is called after startup and each replacement (section 3.1).
- [ ] You subscribe before `startExtensions()` and replace sessions with the `…Rebinding` methods (section 3.2).
- [ ] Stored messages keep `diagnostics`, `providerThinkingLevel` and `responseId` (section 4.2).
- [ ] RPC clients handle `extension_error` (section 4.5).
- [ ] A terminal host passes `.capture` for package output (section 5).
- [ ] Custom MiniTui components request a render when they change (section 6).
- [ ] Durable: tools on the outcome API, image fitting installed, new states shown, signals delivered with a check of the sender (section 7).
