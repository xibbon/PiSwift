# Upgrade from 1.7 to 1.8: considerations for the team that upgrades the Agent

**Applies to:** an application that embeds PiSwift, MiniTui or PiSwiftTui (for example Xogot) and moves from the port of `pi-mono` v1.7.0 to the port of v1.8.0 (tag `867444aa6`, 2026-12-03).
**State on 2026-12-09:** the port is complete. PiSwift `2f105e7`, PiSwiftTui `376a854`, MiniTui `e47cb2d` (all local, not pushed). All 8,797 tests pass (PiSwift 6,799, PiSwiftTui 1,143, MiniTui 855). The iOS builds of PiSwiftCodingAgent, PiSwiftCodingAgentDurable, PiSwiftDurableJSC, PiSwiftMCP and PiMCPAdapter pass.

Each section tells you what changed, what you must do, and where to find the detail. The order reports are in `intake-v1.8.0/orders/<ID>-report.md`. The other records are `sync-plan.md` (section "v1.8.0 Upgrade Plan"), `follow-ups.md` §27 and `Porting-Guide.md` §7.20.

**Not in this port (decided 2026-12-08):** the `pi-image` and `pi-decision` APIs and Radius (postponed), `apps/*`, and `packages/env` (deferred, except the durable `FileSystem.flushDir`). Section 10 lists them.

## 1. Summary: what you must do

| # | Action | Who is affected | Section |
|---|---|---|---|
| 1 | Replace removed model ids (for example Anthropic `claude-sonnet-4-5`); expect the new OpenCode default `kimi-k3.1-pro` | Every host | 2.1 |
| 2 | Use `ImageApi.openrouterChatImages` for OpenRouter chat image models; `openrouterImages` now means the dedicated `POST /images` endpoint | Hosts that generate images or store typed models | 2.2 |
| 3 | Replace `getShowCacheMissNotices`/`setShowCacheMissNotices`, `mcpResultSchema` and `mcpModelContent` (removed) | Hosts that called them | 3.1 |
| 4 | Forward `getCustomSessionDir()` (optional) and use `getSessionDir()` as the write destination; expect new sessions in the cwd's default folder after you open a file elsewhere | Hosts that create, open, fork or resume sessions | 3.2 |
| 5 | Give `streamingBehavior` (`steer` or `followUp`) when you submit while a run can exist; use `resolveTreeNavigationTarget(_:)` for tree selection | Hosts with their own prompt or tree UI, RPC clients | 3.3 |
| 6 | Let unfinished durable codemode runs finish before the upgrade (the prelude fingerprint changed) | Durable hosts with codemode | 3.4 |
| 7 | Add `CrashRecord.Kind.terminalLost` to exhaustive switches; bound cleanup when the terminal is lost | Hosts that read `crashes.json` or own a terminal | 3.5 |
| 8 | MCP: optional `protocol` in `mcp.json` and adapter entries; new client options; handle the two new error types | Hosts that use MCP | 4 |
| 9 | MiniTui: `Input.setValue` puts the cursor at the end and is undoable; new shifted-delete defaults | Hosts with MiniTui components | 6 |
| 10 | Durable: add `try` to task definitions; back up SQLite before the first 1.8 open (one-way schema 3); implement `flushDir` in your `FileSystem`; use `.stored`/`.refused` and `admit` | Hosts that use `PiSwiftDurable` | 7 |
| 11 | Session IDs and `open`: add `try` to `SessionManager.open` and to `create(..., sessionId:)`; expect a refusal for invalid session IDs and for unreadable session files | Hosts that create or open sessions | 3.6 |
| 12 | Session folders: new sessions go to the tag's folder name (`--Users-x--`, was `---Users-x--`); old folders stay readable. Run the explicit migration once, after every older process has stopped | Every host that saves sessions in the profile folder | 3.8 |
| 13 | Read the open defects and the items that are not ported | Every host | 9, 10 |

If your application does not use `PiSwiftDurable`, section 7 does not apply to you. If it does not use MCP, section 4 does not apply to you. If it does not use MiniTui, section 6 does not apply to you.

## 2. Models and providers

### 2.1 Catalog and defaults (P3)

- The bundled catalog has 1,656 chat models, 78 image models (20 OpenRouter chat-image models and 58 dedicated image models) and 97 classifiers. There are 88 additions and 62 removals for chat, 10 and 3 for images, and 16 and 2 for classifiers. `P3-report.md` lists each provider, type and id.
- Removed ids that hosts often use: Anthropic `claude-sonnet-4-5` and `claude-sonnet-4-5-20250929` (use `claude-sonnet-4-6`), Google Vertex `gemini-2.5-*`, OpenCode `kimi-k2.7-code` and `claude-sonnet-4-5`. A stored conversation keeps its original model id; a catalog lookup for a removed id misses. Resolve user-supplied ids through the optional string-provider lookup, never `getModel(provider: KnownProvider, …)`.
- The `opencode` provider now defaults to `kimi-k3.1-pro`.
- Among the surviving entries, 151 prices, 29 output limits, 14 context windows, 20 effort maps and 5 input lists change. Example: OpenRouter Kimi K3.1 Pro has a context of 770,000 tokens (not 1,048,576).
- New classifiers: OpenCode Zen and Go (Jev 1.14, Gemini Decision 1, GPT-6 Luna Decision) and five Baseten `decision-models/…` classifiers. The two older Zen Jev models now accept images, with a 64,000-token window.
- Native DeepSeek Flash keeps a later system message in place; V4 Pro merges it into the leading prompt. Groq no longer sends `function.strict`; the required list stays.
- `VERSION` and the default User-Agent are `pi/1.8.0`. Update exact header expectations.

### 2.2 OpenRouter images (P1, P3)

- New `ImageApi.openrouterChatImages` and `generateChatImagesOpenRouter(model:context:options:)` send image requests to `/chat/completions`. A successful result can have text, images, both or neither; a choice without `message` gives empty output.
- `ImageApi.openrouterImages` and `generateImagesOpenRouter(model:context:options:)` now mean the dedicated `POST /images`: a text prompt is required; image references, `aspect_ratio` and `resolution` are optional; the response id can be absent.
- Update exhaustive switches, direct calls, typed definitions, mocks and extension callback keys. Use `openrouter-chat-images` for chat models and `openrouter-images` for dedicated models. The generic `generateImages` selects the adapter from the model's API.
- **Stored lists:** the saved OpenRouter list migrates by provider. A list with the old name and without the new chat name changes every old name to chat images. A mixed list keeps both meanings. A 1.7 reader cannot decode the new name and sends a dedicated entry to chat: on downgrade, reload a compatible catalog.
- Billed image calls have zero automatic retries. Set `maxRetries` if you want retries. A dedicated bill (also zero) replaces the estimated total.
- New optional `ClassifierOptions.sessionId` and `ImagesOptions.sessionId` (default `nil`). Codemode passes the active session id to classifier and image callbacks. The in-scope providers do not send it over HTTP.

### 2.3 Provider behavior (P2)

| Change | What you see | Action |
|---|---|---|
| OpenRouter | An empty or reasoning-only `MALFORMED_RESPONSE` gives `OpenRouter returned an empty response (native_finish_reason: <native>)` and can retry. Other empty native stops complete normally. | Use `stopReason` for control flow and `rawStopReason` for diagnostics. |
| Codex WebSocket | A continued turn can send only new input with the previous response id, also when the output cap changes. | None. |
| Chat Completions reasoning | Late signatures and separate indexed reasoning entries are kept for the next request. | Keep `thinkingSignature` unchanged through history, proxies and export. |
| Google | `MALFORMED_RESPONSE` can retry (GenAI and Vertex). URL-safe signatures (`-`, `_`, padding) are kept on replay. | Keep the signature string and the model/provider identity. |
| OpenCode Go | A 400 with `decoded body exceeds N bytes` is a context overflow: the session compacts and retries. | A custom driver must check overflow before transient retry. |
| Bedrock, gateways | `throttling error:` at the start of the error and `upstream SSE stream failed` can retry. | Existing retry budget applies. |
| OAuth callback server | A late browser connection from a closed login is closed; the next login on the same port works. | Close the callback server after login, as before. |

## 3. Coding agent

### 3.1 Extensions, notices and listing (CC1, CT2)

- New `ExtensionAPI.appendUsage(_ record: UsageRecord) throws -> SessionEntry`. Report only usage that the session messages do not already contain. Every kind counts in the session cost and tokens; only `cache_warm` shows a transcript notice. A call during extension loading throws `Extension runtime not initialized. …`. Hosts redraw the footer on every usage entry. RPC clients can read `event.appendedEntry` on `entry_appended`.
- **Removed:** `getShowCacheMissNotices()` / `setShowCacheMissNotices(_:)` (use `getNotices()` and `setNotice(_:shown:)` for each `NoticeKey`), coding-agent `mcpResultSchema` and `mcpModelContent` (import `PiSwiftMCP` and use `createMcpResultSchema(_:)` and `toMcpModelContent(server:result:options:)`).
- New registry helpers: `credentialModels(matching:)`, `credential(for:type:minimumOAuthValidityMs:)`, `hasConfiguredAuth(provider:)`. Credential printing with only `--model` now finds providers configured by environment or `models.json`; bearer printing still needs OAuth.
- `listModels` writes `Warning: models.json error: <diagnostic>` to stderr. Remove a duplicate warning in your host.
- Model scope globs have a limit of 100,000 alternatives; the resolver discards a scope that is too large and reports the pattern.

### 3.2 Session directories (CC2, CT3)

- Opening a session file keeps writing to that file. The **next** new, forked or cloned session goes to the active profile's folder for the running cwd, not to the folder of the opened file. To keep new files beside an external file, pass its parent as the custom directory.
- New `getCustomSessionDir() -> String?`: `nil` when the directory is the cwd default. Forward this optional value to new managers. Use `getSessionDir()` as the destination for writes and imports.
- New `getResumeTarget()`: use it to resume a saved file in another process. Resume hints and OSC 7577 can contain a full path (shell-quoted) instead of an id; do not assume that `--session` gets an id.
- `/resume` "All" shows all projects of the selected flat custom directory or of the active profile. Results appear during the scan; closing the picker cancels it.
- Existing JSONL files need no conversion or move.

### 3.3 Prompts, tree and RPC (CC3, CT3)

- Concurrent submissions are decided under one lock: one run starts, the other is queued by its mode or rejected with `Agent is already processing. Specify streamingBehavior ('steer' or 'followUp') to queue the message.` A handled input never starts a run.
- New `resolveTreeNavigationTarget(_:)` and checked navigation. Selecting a user or custom message moves to its parent and restores its text (a nonblank draft stays). Selecting the current leaf shows `Already at this point`. Extensions receive the selected id and the entries abandoned relative to the real destination; summaries can include the original prompt.
- **RPC clients:** prompts run outside the input loop. Match each response to its request id. A second prompt can start while the first waits in an input hook. `started` acknowledges admission; read agent events for completion. Two prompts sent without waiting for the first response can be decided in either order (in the tag, JavaScript scheduling keeps them in order in practice). Wait for each response if the order matters.

### 3.4 Durable codemode prelude (CC3)

The codemode wrapper changed, so scripts can declare their own `let`/`const` `tools` and `console` (the host bindings stay on `globalThis`). The VM fingerprint changed. Completed outcomes stay readable. **An unfinished run recorded before the upgrade fails the fingerprint check on resume.** Finish such runs with the old version, or handle the refusal and start a new run.

### 3.5 Terminal loss (CT2)

When the terminal goes away, the sample CLI aborts and settles the session within 5 seconds, runs shutdown hooks once, exits with 129, and writes a crash record with the new kind `terminal_lost`. The next start shows `pi exited on WHEN because its terminal went away (<error>). Use /resume to continue that session.` once. Add `CrashRecord.Kind.terminalLost` to exhaustive switches. A 1.7 reader skips this record and can drop it when it writes the file again.

### 3.6 Session IDs and opening files (RV1)

- `SessionManager.validateSessionId(_:)` is new and uses the tag rule: letters, digits, `.`, `_` and `-`, starting and ending with a letter or digit. In 1.8 before RV1, an invalid ID such as `user@x` or `my id` lost every entry without an error.
- `createAgentSession` throws when `sessionId` is invalid. `SessionManager.create(_:_:sessionId:)` throws; `create(_:_:)` without an ID does not throw. `forkFrom` throws before it writes anything.
- `SessionManager.newSession(_:)` does not throw: with an invalid ID it keeps the current session, sets `getLastWriteError()` and returns nil. Use the new `newSessionChecked(_:)` to get the error. `AgentSession.newSession` returns false for an invalid ID.
- `SessionManager.open(_:_:_:)` now throws. A missing file opens a new session at that path, and an empty file gets a header. A file with content but no valid session throws and stays unchanged. Before, `open` moved that file to `<path>.corrupt-<time>` and started a new session, or returned a session in the default folder with only `getLastWriteError()` set. Show the error to the user and let them repair or delete the file.
- `inMemory` accepts any ID, because it writes no file.
- `AgentSession.newSession` writes the new session before it cleans up the old one. If the write fails (for example, a full disk), it returns false, and the old session stays current with its resources, queued input and transcript.
- The error for a damaged file is `Session file is not a valid pi session: <path>. Repair or delete the file.` With `--session`, the sample prints it and exits with status 1. `/resume` shows it in the chat. `--continue` warns about each damaged file it skips and continues the newest valid session, or starts a new one. The new `SessionManager.continueRecentChecked(_:_:onInvalidSession:)` reports the skipped files; `continueRecent` does not change.
- `PiSwiftAgent.Agent` now changes its steering and follow-up queues inside one lock. Before, two one-at-a-time dequeues could deliver the same message twice and lose another.
- The steer and follow-up queues add, take and count their messages inside one lock. Before, a message could stay in the pending count after the agent used it.

### 3.7 RPC, picker, shutdown and keybindings (RV3)

- RPC commands now run in input order. A `prompt` holds the next command until the session has registered it, so `abort` or `get_state` sent just after it sees the prompt. The reader answers `hook_ui_response` lines at once, so an extension dialog during `steer`, `follow_up`, `new_session`, `switch_session` or `fork` no longer hangs. A client that relied on a second prompt overtaking a first one that waits in an input hook must change.
- A deferred prompt that fails now sends its real error to the RPC client. The new optional `PromptOptions.deferredPreflightError` reports it.
- With `--no-session`, both `/resume` tabs use `PI_CODING_AGENT_SESSION_DIR`, then the settings `sessionDir`, as 1.7 did.
- Shutdown also shuts down and disposes a session that a switch published during shutdown.
- `KeybindingsManager.getEffectiveConfig()` reports namespaced app bindings such as `app.interrupt` under both names.
- New `isProfileSessionDir(_:cwd:agentDir:)`. Session-ID lookup in the sample uses the supplied agent directory.

### 3.8 Profile session folder names (RV4) — action needed

**What changed.** The folder for a project under `<agentDir>/sessions/` now has the tag's name. Before 1.8, Swift kept the leading slash of the cwd:

| cwd | Swift up to 1.8 RV3 | Tag and Swift from RV4 |
|---|---|---|
| `/Users/x/proj` | `---Users-x-proj--` | `--Users-x-proj--` |
| `C:\x` | `--C--x--` | `--C--x--` (no change) |

Because of this, the TypeScript pi and the Swift port did not see each other's sessions for the same project. A custom session directory (`--session-dir`, `PI_CODING_AGENT_SESSION_DIR`, settings `sessionDir`) is flat and does not change. Durable sessions have their own store and do not change.

**What works without action.** New sessions, forks and branches go to the new folder. Listing, `--continue`, `--session <id>`, find-by-ID and both `/resume` tabs also read the old folder, and show a session once. A resumed old session continues to append to its file in the old folder. An old folder counts as the default folder, not as a custom one, so `getCustomSessionDir()` stays nil.

**What you should do.**
1. Stop every process that writes to the profile, including 1.7 builds and the TypeScript pi.
2. Back up `<agentDir>/sessions`.
3. Run the migration once: the sample with `pi-coding-agent --migrate-session-dirs` (add `--agent-dir PATH` for another profile), or your host with `migrateLegacySessionDirectories(agentDir:)`. The result gives the moved file count, the skipped conflicts (source paths), the rewritten `parentSession` links and the removed folders.
4. Check the skipped conflicts. A file is skipped when a file with the same name already exists in the new folder; nothing is overwritten. Move or delete it by hand. A second run does nothing else.

**What the migration does not change.** It moves only files whose header cwd matches the old folder name. It rewrites the `parentSession` header line that points to a moved file and keeps the rest of the file byte for byte. It does not rewrite absolute session paths kept elsewhere: `crashes.json` (`CrashRecord.sessionFile`), bug-report archives, HTML exports, and values that your host stored from RPC, hooks or `PI_SESSION_FILE`. If your host stores session file paths, map `<agentDir>/sessions/---X--/` to `<agentDir>/sessions/--X--/` yourself, or store `getResumeTarget()` (the session ID) instead.

**Code that builds folder names.** If your host builds `---...--` names itself, use `getDefaultSessionDir(cwd:agentDir:)` or `isProfileSessionDir(_:cwd:agentDir:)` instead. The loose-file migration in `Migrations.swift` now uses the tag name too, and no longer replaces two backslashes where one was meant.

## 4. MCP

### 4.1 Client (MC1, MC2, MC3)

- The client supports the stateless revision `2026-07-28`. `McpProtocolMode` has two values: `.auto` (default: offer `2025-11-25` with `initialize`; after a rejection, try discovery on the same connection) and `.stateless20260728` (start with discovery). A dual-revision server that accepts `initialize` stays on the older revision.
- New options: `connectTimeoutMs:` (each opening request has its own budget), `logLevel:`, `ping()`, `McpRequestOptions` (timeout per send, cancellation, progress, log level, headers, extension callback), `setRequestHandler(_:handler:)` for input requests, `McpClientCapabilities.extensions`, `advertisedServerCapabilities()`.
- New errors: `McpInitializeRejectedError` (both opening failures) and `McpRPCResponseError` (a stateless error with server data, also `null`). Handlers that check error codes must accept both.
- Cancelling one stateless HTTP request closes only its POST or stream.
- Stateless tool listings drop tools with invalid `x-mcp-header` annotations; pass `onError:` to learn which. A tool can mirror arguments into request headers. One header mismatch (−32020) can cause one new list and one repeated call.
- Subscriptions: `try await client.listen(.init(toolsListChanged: true))`, then `handle.notifications`, `handle.closed`, `await handle.close()`. The ordinary request timeout does not limit them.
- Config: a server entry can omit `protocol`, or set `"auto"` or `"2026-07-28"`. **An invalid value that 1.7 ignored now fails validation.** `McpConfigSchemas` builds an editor schema.

### 4.2 Coding agent (MC4)

- `mcp.json` accepts `"protocol"` in a full server entry; project overrides keep it. The bundled schema is the tag's (`"$schema": "https://pi.dev/schemas/mcp.schema.json"`).
- Without `protocol`, a stdio server that rejects `initialize` and then exits or refuses discovery gets one fresh process in stateless mode. An explicit mode or a discovery timeout prevents this restart.
- Servers receive the workspace root and the coding-agent version. With a log sink, stateless requests ask for info-level logs. Servers that advertise live tool lists update the registered tools during a session (retries after 1, 5 and 30 seconds).

### 4.3 PiMCPAdapter (MC5)

- `"protocol"` in an adapter entry, or `ServerEntry.protocolMode`. The legacy HTTP+SSE fallback works only in auto mode; a pinned endpoint that returns 404 or 405 reports the error.
- Headers and cancellation now pass through the trace wrapper. Stateless servers update the tool, prompt and resource lists through the existing publication path.
- **One cache refresh after the upgrade:** a protocol pin is part of the cache key, and an old bug gave every authenticated entry an empty hash. Such entries load their metadata once again.

### 4.4 Conformance and sign-in (MC6)

- The external suite `@modelcontextprotocol/conformance@0.2.0-alpha.11` runs against the Swift client (`PiSwift/Tests/McpConformance`, not part of the normal test run): 587 checks pass, 24 known failures (tag: 579 and 26).
- **Fixed:** when a connected tool returns 403 with an insufficient-scope challenge, the next sign-in now asks for the existing grant together with the new scope.
- `oauth.clientRegistration: "auto"` (the tag default and the bundled schema value) now validates. It uses dynamic registration because the port has no per-server metadata documents. Before RV1, a tag config with `"auto"` failed to load.
- A non-positive `connectTimeoutMs` or `requestTimeoutMs` no longer removes the time limit of `initialize` and `server/discover`: the first positive value of the two applies, otherwise 30 seconds. The tag has no limit in that case.
- When an HTTP session expires, the old client closes after its last running request ends. Before, each expiry kept one more client and its streams open. The tag never closes it.
- Known: the Swift coding agent uses dynamic client registration and has no elicitation handler. **Open (also in the tag):** when the protected resource names a new authorization server, the client keeps the old issuer and does not register again.

## 5. The `pi-coding-agent` sample (CT1, CT2, CT3)

- Typing continues after a prefilled model or provider search, session name, tree label or extension input. An exact model reference selects the model at once; a single exact login option opens login at once.
- Undo restores the text after a login step or a cleared scoped-model search. A submitted secret shows a mask in the dialog history.
- Tree search accepts Kitty CSI-u and xterm modifyOtherKeys packets; Shift+Backspace deletes backward. `/hotkeys` and the expanded startup help show the configured keys.
- Footer, credential printing, `--list-models`, terminal loss: see 3.1 and 3.5. Resume and pickers: see 3.2.

## 6. MiniTui (MT1)

- No new public symbols. `Input.setValue(_:)` puts the cursor at the end (also for an equal value). A changed value is undoable; every assignment ends the edit chain. Set a value only when it really changes.
- `decodePrintableKey(_:)` returns text for printable Kitty and xterm packets and `nil` for encoded control keys. Custom editors: match commands first, then the decoder, then raw text.
- Defaults: backward delete is `backspace`, `shift+backspace`; forward delete is `delete`, `shift+delete`, `ctrl+d`. A replacement list in `keybindings.json` can remove them.
- `screen` sessions use 256 colors unless TERM ends in `-direct`; an inherited terminal no longer overrides tmux or screen detection; screen has no images and no hyperlinks by default. `terminal.trueColor` and `PI_TRUE_COLOR` still apply.
- Markdown lists and block HTML inside a quote keep the quote color.
- File completion: a leading `-` is part of the search (`@-u`, `@--no-ignore`); `./` prefixes from `fd` are handled. On Apple platforms `\` stays in display paths (the tag changes it to `/`).

## 7. Durable hosts only

### 7.1 Source-breaking changes

- `TaskKind.init`, `TaskDefinition.init` and `defineTask` throw (DU1). Add `try` where you build them; handle `.invalidIdentity` in exhaustive `DurableValueError` switches.
- `FileSystem` has a new requirement: `func flushDir(_ path: String, context: ChordContext) async -> Result<Void, FileError>` (DU4). Implement it or forward it. If the platform cannot sync a directory, return a failure (for example `.notSupported`). Never return success for a sync that did not occur.
- Removed (expired after one sync, DU5): `CommitResult(stored:refused:)` (use `.stored(count)` or `.refused(stored:error:)`), `Conversation.submit(tx, draft)` and `ConversationHandle.submit(tx, draft)` (use `admit(tx, draft)`). `submit(draft, context:)` outside a transaction stays.

### 7.2 Identities (DU1)

The four identities are task kind, request ID, document kind and document key. A kind can be empty. A request ID or document key that is present must be nonempty. None can contain NUL. Errors: `<label> must not be empty` and `<label> <JSON value> contains a lone surrogate or NUL`. A transaction rejects a bad request ID before any lookup. A guarded read with a bad identity throws `StorageRequestError` for that read only; the Session stays usable.

### 7.3 SQLite schema 3 (DU2): one-way migration

- The first open by PiSwift 1.8 (or pi-mono 1.8) migrates the namespace to schema 3: the four identity columns hold plain text instead of JSON strings. **A read-only Harness or a viewer also migrates**; the migration needs write access to the file and its directory.
- After the migration, PiSwift 1.7 fails with `Durable SQLite schema version 3 is newer than supported version 2`, and TypeScript 1.7 with `SQLite schema version 3 is newer than supported version 2`. There is no down-migration.
- **Procedure:** stop every process that uses the file, including viewers and background workers. Back up the file. Upgrade every Swift and TypeScript reader and writer of the namespace. Let one upgraded host open the file. Start the others after that open succeeds. To roll back, stop all users and restore the backup (later writes are lost).
- **Data that cannot migrate:** an identity that contains NUL (earlier versions could write it; the old Swift storage conformance tests did) or an escaped lone surrogate. The open fails with `CHECK constraint failed: an indexed string holds a lone surrogate or NUL, which plain text cannot keep`, and the namespace stays at its version. Use the old version to remove or rename these identities, then try again.
- Each table prefix has its own version and migrates at its own first open. Paging uses `LIMIT +?` (no host change).

### 7.4 JSONL and `flushDir` (DU4)

With `fsync: true` (the default is `false`), JSONL syncs the parents of new directories at a writable open, appends an empty string to `main.jsonl` and syncs the store directory at each writable open, and syncs the directory once per batch that uses a new sidecar name, before the marker. A failed directory sync poisons the store: close it and open it again. A read-only open changes nothing.

### 7.5 Observers, deltas and images (DU5)

- `Observation.detach` is a stored closure that holds only the guard. `let stop = observed.detach` no longer keeps the first value alive. `observed.detach()` still works.
- A conversation view checks that the conversation exists (`Conversation N does not exist`) before it reads the window. An observer that attaches while the last one leaves gets the current configuration.
- New `try Delta.opAt(path, op)` puts an operation under a nonempty path.
- The native image processor returns the original bytes only when the declared type matches the bytes. A small BMP declared as WebP becomes PNG with `convertedFrom`; a JPEG declared as PNG becomes PNG without a note; a fitting APNG becomes a static PNG; JPEG-LS is converted or omitted. `fit` already corrects the type from the bytes.

### 7.6 Codemode warnings (DU6)

When a schema-less nested tool cuts its output, the outer codemode result gets `nested_output_truncated` warnings (severity `warn`): up to five calls in call-id order, each preview at most 2,048 UTF-16 units, with the spill notice, and one summary warning for the rest. The script value does not change. The model sees them as `[warn]` lines in a `<harness>` block; hosts read `ToolExecutionResult.diagnostics`; the durable TUI shows them in the outer codemode card. Saved results keep an optional `diagnostics` array; old results without it stay readable. **Limit:** a TypeScript preview cut inside a surrogate pair saves a lone surrogate, which Swift cannot read (follow-ups §27).

### 7.7 Test controls (DU7)

`PiSwiftDurableTesting` has an opt-in 120-second hang guard that prints the pending waits. The public `eventually` keeps its 5-second default. Live model tests still need `PI_DURABLE_REAL_MODEL=1`; a credential alone never starts them. The durable README describes all of section 7.

## 8. Stored data: summary

| Data | 1.7 → 1.8 | 1.8 → 1.7 (downgrade) |
|---|---|---|
| Session JSONL (usage entries, tree, headers) | Readable, no conversion | Readable |
| `crashes.json` with `terminal_lost` | Readable | 1.7 skips the record and can drop it on rewrite |
| OpenRouter saved model list | Migrated on restore | Reload a compatible catalog |
| `mcp.json` with `protocol` | Readable | 1.7 ignores the key |
| Durable SQLite | One-way migration to schema 3 | Not possible: restore the backup |
| Durable JSONL | No conversion | Readable |
| Durable codemode results with `diagnostics` | Readable | Older decoders ignore the field |
| Unfinished durable codemode run | Fails the fingerprint check | — |
| Adapter metadata cache | One refresh for pinned or authenticated entries | — |

## 9. Open defects and differences (follow-ups §27)

- MCP: no new registration when the authorization server changes (also in the tag).
- Durable: the watch-publication comparison can treat two canonically equivalent but different keys as equal (older Swift).
- Durable codemode: a TS warning preview with a lone surrogate cannot be read in Swift (tag behavior).
- MCP −32020 retry starts only from a send error (narrower than the tag).
- RPC: back-to-back prompts without waiting for the response have no guaranteed order (3.3).
- Kept differences: `\` in MiniTui display paths on Apple platforms; one shared `Input` kill buffer; `HookInputComponent` uses the placeholder as a prefill; session directory comparison resolves symlinks.
- Not ported now (U14): the tree summary chooser and custom summary instructions in the sample TUI.

## 10. Not ported

`pi-image`, `pi-decision` and Radius (postponed); `apps/*`; `packages/env` except `flushDir` (no remote environment, no Windows shell transport); the Chord Store backend and its table migration; the WASM image processor and its worker transport (Swift uses ImageIO); the Chord host state graph (`watchable`, `derive`, `framed`, `follow`).

## 11. State and how to verify

- Closeout run on 2026-12-09: PiSwift 6,799 tests (the CodingAgent suite of 2,108 runs serially: `swift test --no-parallel --filter 'PiSwiftCodingAgentTests\.'`), PiSwiftTui 1,143 (run with `PI_HYPERLINKS=0`), MiniTui 855. No failures.
- iOS (`swift build --target <T> --triple arm64-apple-ios18.0 --sdk "$(xcrun --sdk iphoneos --show-sdk-path)"`): PiSwiftCodingAgent, PiSwiftCodingAgentDurable, PiSwiftDurableJSC, PiSwiftMCP, PiMCPAdapter build. DU4 also ran the `flushDir` tests on an iOS Simulator.
- Durable two-language check (`node PiSwift/Scripts/durable-fixtures/check-all.mjs`): 48 durable generators, 7 export checks, 6 Chord generators, 0 GAP cells. It uses the tag mirror `mirror-v180.mjs`.
- MCP conformance (`cd PiSwift/Tests/McpConformance && swift build && node run.ts`; network on the first run): no regressions against `baseline.json` (587 pass, 24 known failures).
- After RV4 (2026-12-09): PiSwiftAgent 110, CodingAgent 2,130, CodingAgentDurable 179, PiSwiftMCP 282, PiMCPAdapter 98, PiSwiftTui 1,154 tests pass; PiSwiftCodingAgent builds for iOS.
- Commits (local, not pushed): PiSwift P1 `fbaa9a5`, P2 `a6b7905`, P3 `24361d0`, CC1 `c7816c8`, CC2 `d42144f`, CC3 `2df3127`, CT2 core `f950276`, MC1 `16b4226`, MC2 `bd9ad92`, MC3 `53d4aa1`, MC4 `e541153`, MC5 `8d6f278`, MC6 `8d8860b`, DU1 `69fcded`, DU2 `7f48ef5`, DU4 `837bf3f`, DU5 `33f5f6d`, DU6 `7392e10`, DU7 `2f105e7`, RV1 review fixes `a150941`, RV2 `f1c7b8b`, RV3 `beb7d01`, RV4 `fa61667`; PiSwiftTui CT1 `c5347c1`, P3 tests `1ef247d`, CT2 `39c7806`, CT3 `376a854`, RV1 `a4b9b33`, RV2 `eaf7d5e`, RV3 `cee09f4`, RV4 `6ec2d3d`; MiniTui MT1 `e47cb2d`.

## 12. Checklist

- [ ] Replace removed model ids and check the OpenCode default (2.1).
- [ ] Rename chat-image definitions and callback keys to `openrouterChatImages` (2.2).
- [ ] Replace the removed notice and MCP helper calls (3.1).
- [ ] Forward `getCustomSessionDir()`; use `getResumeTarget()` for resume in another process (3.2).
- [ ] Give `streamingBehavior` for overlapping prompts; RPC clients match responses by id (3.3).
- [ ] Finish unfinished durable codemode runs before the upgrade (3.4).
- [ ] Handle `CrashRecord.Kind.terminalLost` (3.5).
- [ ] Add `try` to `SessionManager.open` and `create(..., sessionId:)`; handle invalid session IDs and unreadable session files (3.6).
- [ ] Back up `<agentDir>/sessions`, stop older writers, run `--migrate-session-dirs` or `migrateLegacySessionDirectories(agentDir:)`, and resolve skipped conflicts; update stored session paths (3.8).
- [ ] Check `protocol` values in `mcp.json` and adapter entries; handle the two new MCP error types (4).
- [ ] MiniTui: set `Input` values only on change; review custom delete bindings (6).
- [ ] Durable: add `try`; implement `flushDir`; replace the removed declarations (7.1).
- [ ] Durable SQLite: stop all users, back up, upgrade all readers and writers, then open once (7.3).
- [ ] Durable SQLite: find and repair identities with NUL before the upgrade (7.3).
