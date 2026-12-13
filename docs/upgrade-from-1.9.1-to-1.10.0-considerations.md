# Upgrade from 1.9.1 to 1.10.0: considerations for the team that upgrades the Agent

**Applies to:** an application that embeds PiSwift, MiniTui or PiSwiftTui (for example Xogot) and moves from the port of `pi-mono` v1.9.1 to the port of v1.10.0 (tag `23b38e60d`, 2026-12-12).
**State on 2026-12-13:** the port is complete and local (not pushed). PiSwift `45b61bf` (with the review fixes RV1, section 2.5) plus this document, PiSwiftTui `e360f2b`, MiniTui `98170d7`. After RV1, 9,305 tests ran (PiSwift 7,218, PiSwiftTui 1,196, MiniTui 891) and all pass except one older intermittent durable test (`HarnessH6FacadeTests.settledSubmissionWaitAdmittedBeforeCloseStillReturns`, which also fails in 1.9.1; it passed in two more full runs). The iOS builds of PiSwiftCodingAgent, PiSwiftCodingAgentDurable, PiSwiftDurableJSC, PiSwiftMCP, PiMCPAdapter and PiSwiftCodemodeDiscovery pass. The durable fixture matrix has 0 gaps and the catalog verifier has zero differences (before RV1, which changed no durable or catalog file); the MCP conformance driver has no regressions (also after RV1).

The main feature of this release is **pending namespaces**: a group of tools that is still arriving (for example the tools of an MCP server that is still connecting) is listed as "connecting", and a codemode script can call its tools before they exist. The call waits for the tool, for one minute at most. The other changes are smaller: catalog updates, an Anthropic option, path and cache-notice fixes, and faster MiniTui rendering. The order reports are in `intake-v1.10.0/orders/<ID>-report.md`. The other records are `sync-plan.md` (section "v1.10.0 Upgrade Plan", decisions X1–X9), `follow-ups.md` §30 and `Porting-Guide.md` §7.23.

**Not in this port (same scope as 1.9.1):** the `pi-image` and `pi-decision` APIs and Radius, `apps/*`, `packages/env`, and the durable `FileSystem.openFileSearch` API (decision X7: not now). Upstream turned off its Radius intro in this release; Swift never had it.

## 1. Summary: what you must do

| # | Action | Who is affected | Section |
|---|---|---|---|
| 1 | Finish in-flight durable codemode scripts before the upgrade if they must succeed: a script started under 1.9.1 fails at resume | Hosts that use durable codemode | 4.3 |
| 2 | Upgrade together every host that writes or resumes work in a shared durable store (`pi.tool` version 5) | Durable hosts with a shared store | 4.2 |
| 3 | Add the new associated value to exhaustive `ToolTaskInput.nested` pattern matches | Durable hosts that destructure `.nested` | 4.2 |
| 4 | If you registered tools from `tool_call` because the built-in codemode `reachesTools` named them, register a pending namespace instead | Extensions and hosts that relied on codemode source words | 2.2 |
| 5 | Expect MCP servers in the codemode section as "connecting", not in `mcp_servers`; update tests or views that pin those sections | Hosts with MCP and active codemode | 2.3 |
| 6 | Check stored model ids against the removed catalog rows | Hosts that store a model id | 5 |
| 7 | Update exact version pins (`1.10.0`, User-Agent `pi/1.10.0 (`) | Hosts that pin the version | 5 |
| 8 | Do not use a captured `HookAPI` after reload or session replacement: more actions now fail | Extensions | 2.1 |
| 9 | Read the open items and the recorded differences | Every host | 7 |

Session files and settings do not change. The durable tool task record (`pi.tool`) goes to version 5 and the durable codemode start goes to module version 3 (section 4).

## 2. Classic agent (`PiSwiftCodingAgent`)

### 2.1 Extension API: pending namespaces

- New public type `PendingNamespace` and two `HookAPI` calls: `registerPendingNamespace(_ namespace:, ready:)` and `getPendingNamespaces()`. `ready` is a `Task<Void, any Error>` that all waiters share; a waiter that stops waiting does not cancel it. Swift extensions get them through `PiExtensionSDK`.
- **Contract:** name the tools `<namespace>__<tool>`; register them before `ready` finishes; throw from `ready` with a clear message if the connection fails (the script sees `failed to connect: <reason>`). Register again on the new API after a reload.
- While a namespace is pending and has no tools, the codemode section lists it as connecting. A script's call to one of its tools shows a running row at once, waits (readiness, one minute, or cancellation) and then runs through the normal tool pipeline (validation, permissions, hooks) under the registered name. The row changes its name from the script's spelling (for example `mcp__slow__Search`) to the registered one (`mcp__slow__search`). If the tool does not come, the call fails with one of these texts:
  - `Tool "<name>" is not available: <namespace> is still connecting after a minute`
  - `Tool "<name>" is not available: <namespace> failed to connect: <reason>`
  - `Tool "<name>" is not available: <namespace> has no tools`
  - `Tool "<name>" is not available: <namespace> has no such tool. Its tools: <up to ten names>, ...`
- A lookup that names a pending namespace (`api("ns")`, `describeNamespace("ns")`) waits for it in the same way. A search across all namespaces answers at once and names the namespaces it could not search.
- **Stale API (wider than before):** after a reload or a session replacement, the old `HookAPI` is marked inactive, so every action that checks that flag fails (also a late `registerTool`). Before, only some actions failed.

### 2.2 Codemode

- Scripts may now spell a tool in other ways: `tools.MCP.Docs.Search()` finds `mcp__docs__search` (namespace segments compared without case and punctuation, then a unique comparable name). An exact registered name still wins. This applies to all scripts, not only to pending namespaces.
- The built-in codemode tool's `reachesTools` now returns `.words([])` (present, empty). A script no longer waits for MCP servers before it starts. Custom `reachesTools` callbacks and `tool_search` keep their behavior.
- New public helpers in `PiSwiftCodemodeDiscovery`: `toCodemodeIdentifier`, `comparableName`, `findToolNamed`, `pendingNamespaceOf`, `namedNamespaces(_:global:args:)`, and `DiscoveryNamespace.pending`. The runtime takes `pendingNamespaces:` (defaulted) on `JSCCodemodeEngine.execute` and the deterministic start options; a late call comes to your existing `onCall` with `CodemodeRuntimeCall.pendingNamespace` set. Hosts with their own codemode runtime must route those calls.

### 2.3 MCP

- Each server that can offer indirect tools is a pending namespace from the start of its connection attempt, with its summary. It is in the codemode section (connecting, then connected) and no longer in `mcp_servers`. A failed server or a server that needs a sign-in comes back to `mcp_servers`. A custom codemode tool without a section keeps all servers in `mcp_servers`.
- The failure reason is the first line of the connection error, or `unknown error`; for a sign-in: `it needs a sign-in (/mcp login <server>)`. Reconnect and sign-in declare the server again.
- Unchanged: the first prompt waits up to 10 s for direct tools; `tool_search` and resource calls wait for every server; a direct MCP tool call waits for its own server. The readiness waits no longer poll.

### 2.4 Other classic changes

- **Context files and extensions:** a context file or an extension reached through two paths (a symlink, `..`) is loaded once. The reported path keeps the spelling that was selected.
- **Cache-miss notice:** the "model changed" reason compares the served model ids, so a router no longer gives a false model-switch reason.
- **Edit and write tools:** calls to the same file share one queue also through path aliases. A cancelled call reports the abort after the write in progress is complete.

### 2.5 Review fixes (RV1, after the closeout)

- Classic hooks (`options.hooks`, hook bundles) and extensions share one pending map per load, so codemode sees a pending namespace that a classic hook declares.
- An extension whose factory fails no longer leaves its pending namespaces listed as connecting (Swift-only; upstream keeps them until readiness settles).
- While an MCP server is pending, a script can call a tool by its full name also when `createMcpToolName` shortened it (more than 64 characters). Swift-only: upstream has the same limit.
- A reconnect no longer makes a waiting script call fail: the call follows the newer attempt. A disable ends the wait with `MCP server "<name>" is disabled.`
- A second `session_start` in one runtime (RPC new, switch, fork) hides the previous session's MCP tools and closes their connections.
- Enabling a server that is already connected keeps its connection (Swift-only; upstream starts a new connection), so tool list changes and exposure changes keep working.
- The warning "MCP tools are only reachable…" now shows once per session.

## 3. Anthropic

- New option `AnthropicOptions.claudeCodeToolNames: Bool?` and provider settings `AnthropicMessagesSettings` with `anthropicMessagesApi(settings:)`. With OAuth, nil or true sends known tool names in Claude Code spelling (`Read`); false sends the original names (`read`). It has no effect with an API key. To change it for all registry calls: `registerBuiltInProviders()`, then `registerApiProvider(anthropicMessagesApi(settings: .init(claudeCodeToolNames: false)), sourceId: "built-in")`.
- Swift-only: a forced `toolChoice` is renamed to the declared Claude Code name when renaming is on (upstream sends the unchanged name, which names a tool the request does not declare).

## 4. Durable (`PiSwiftDurable`, `PiSwiftDurableJSC`, `PiSwiftCodingAgentDurable`)

### 4.1 New API
`ToolNamespace.pending: Bool?`, `Extension.namespaces: [ToolNamespace]`, `NestedToolOptions.namespace`, `NestedToolStartOptions.namespace`, a `namespace:` argument on the `executeTool(_:arguments:context:wait:key:progress:namespace:)` overload, `NestedToolExecutionResult.structured: Bool?`, `ToolTaskCheckpoint.tool: String?`, and `CodemodeRunOptions.pendingNamespaces`. All are defaulted. A nested call with a `namespace` resolves its tool among `<namespace>__*`, parks until a registry change brings it (one minute at most, memo `pi.tool.pendingUntil`), and then runs under the registered name; it fails `tool_unavailable` with the texts of section 2.1 (without the quotes around the name). Mark the namespace `pending: true` on the extension before it has tools; publish a new registry snapshot to add a tool; clear `pending` when the connection attempt ends.

### 4.2 Records
- `pi.tool` is version 5. A nested input can have `namespace`; an execute or parked checkpoint can have `tool`. Version 1–4 records migrate when the current host reads them. An older host blocks a version 5 task with `task_too_old`. Storage and document versions do not change.
- **Source break:** `ToolTaskInput.nested` has a sixth associated value (`namespace: String? = nil`). A construction compiles without change; a pattern match that binds all values needs one more binding or `_`.

### 4.3 Durable codemode
- Module start version 3: the start records `pendingNamespaces` and no longer records per-tool `structured`. **A script that started under 1.9.1 and resumes under 1.10.0 fails** with `The script cannot resume: it started under code mode version 2, this is 3.` The JSC prelude fingerprint also changed (`42633ea0` → `20fc96c8`).
- A live `api()` lookup uses the agent that the phase cached: a tool that arrives during a phase shows at the next phase (as upstream; upstream's README says otherwise).
- The built-in durable host does not connect MCP servers (decision X5). Inject a durable extension if your app supplies tools that arrive late. The built-in subagent child keeps the pending namespaces of the extensions it keeps.

## 5. Models and version

- **Added:** GPT-6.3 Astra on `openai-codex`, `github-copilot` and three Amazon Bedrock rows; Luna, Terra and Astra Healthcare rows on `openai` and `azure`.
- **Removed:** `openai` and `azure` `gpt-5`, `gpt-5-mini`, `gpt-5-nano`, `gpt-5-pro`, `o3`, `o3-pro`; `zai` `glm-4.7`, `glm-5-turbo`, `glm-5.2`, `glm-5.2-highspeed`, `glm-5.3-highspeed`; `opencode` `seaglass-alpha-free`. A stored id of a removed model no longer resolves to a built-in.
- Qwen models that can turn thinking off now offer off; toggle-only Qwen models get a thinking token budget.
- `PI_AI_VERSION` and `VERSION` are `1.10.0`; the detailed User-Agent starts with `pi/1.10.0 (`.

## 6. MiniTui and PiSwiftTui

- MiniTui main-screen rendering reuses rows above the screen that did not change: a 50,000-line transcript frame where only the spinner changes went from 572 ms to 3.2 ms, with the same bytes. Width measurement is faster for single characters in common scripts (Latin, Greek, Cyrillic, CJK). There is no API change.
- Two output changes: empty former image rows now clear on takeover, and a change of Unicode encoding (composed `é` to `e` + U+0301) now reaches the terminal. Hosts that snapshot raw terminal writes may see one more write in these cases.
- PiSwiftTui: no source change. The codemode renderer shows the pending call row and its rename.

## 7. Open items and recorded differences

See `follow-ups.md` §30. The main ones:
- MiniTui ends row reuse on a resize; upstream can reuse rows before its resize redraw (safe; one full preparation per resize).
- The durable live `api()` uses the phase's cached agent (section 4.3).
- Extension discovery order differs from upstream; Swift removes duplicates in its own order (CCS).
- The live cache-miss notice difference (X9) and the X7 items (`openFileSearch`, `PromptInput.shown`) are unchanged.
- Test note: `check-all.mjs` must run with `TMPDIR=$(getconf DARWIN_USER_TEMP_DIR)`.
