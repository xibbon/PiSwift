# Upgrade from 1.8 to 1.9: considerations for the team that upgrades the Agent

**Applies to:** an application that embeds PiSwift, MiniTui or PiSwiftTui (for example Xogot) and moves from the port of `pi-mono` v1.8.0 to the port of v1.9.0 (tag `1a6ac0bd5`, 2026-12-09).
**State on 2026-12-10:** the port is complete. PiSwift `4fd6afe` (with the review fixes RV1 and RV2), PiSwiftTui `e870878`, MiniTui `3f7e019` (all pushed, tag `v1.9.0` in each repository). All 9,148 tests pass (PiSwift 7,082, PiSwiftTui 1,192, MiniTui 874). The iOS builds of PiSwiftCodingAgent, PiSwiftCodingAgentDurable, PiSwiftDurableJSC, PiSwiftMCP, PiMCPAdapter and PiSwiftCodemodeDiscovery pass.

Each section tells you what changed, what you must do, and where to find the detail. The order reports are in `intake-v1.9.0/orders/<ID>-report.md`. The other records are `sync-plan.md` (section "v1.9.0 Upgrade Plan", decisions V1–V12), `follow-ups.md` §28 and `Porting-Guide.md` §7.21.

**Not in this port (same scope as 1.8):** the `pi-image` and `pi-decision` APIs and Radius (postponed), `apps/*`, and `packages/env` (deferred).

## 1. Summary: what you must do

| # | Action | Who is affected | Section |
|---|---|---|---|
| 1 | Add the new enum cases to exhaustive switches: `Api.googleInteractions`, `KnownProvider.googleAIUltra`, `OAuthProvider.googleAIUltra`, `ProviderAuthPrompt.manualCode`, `ProviderAuthEvent.authURL`, `OAuthError.googleAIUltraClientRequired` | Every host that switches on them | 2.1, 2.2 |
| 2 | Decide if you offer the Google AI Ultra plan. If yes: register your own Google OAuth Desktop client, get Google's approval for it, and call `AuthStorage.setGoogleAIUltraClient(_:)`. If no: do nothing | Every host | 2.2 |
| 3 | Never use pi's Google client id or secret | Every host | 2.2 |
| 4 | Expect the codemode tool list in a `codemode` prompt section, not in the tool description; the inline budget default is 0; scripts have a new global `api` | Hosts with codemode | 3.1 |
| 5 | Rename a host global named `api` or `api.*` in codemode | Hosts that declare their own codemode globals | 3.1 |
| 6 | Let unfinished durable codemode runs finish before the upgrade (the prelude fingerprint changed again) | Durable hosts with codemode | 3.2, 6.4 |
| 7 | Move off the deprecated calls when convenient (they still work) | Hosts that call them | 3.1, 6 |
| 8 | MCP: expect a tool with parameter names that providers reject to be reachable only from codemode; show the library's warning | Hosts that use MCP | 4 |
| 9 | Packages: keep `autoload` when you store package entries; a new user npm package installs under the agent directory | Hosts that manage packages | 3.4 |
| 10 | Durable: back up the store before the first 1.9 write (`pi.live` is at version 4); upgrade every reader and writer of a shared store first | Hosts that use `PiSwiftDurable` | 6.1 |
| 11 | Durable: append the single optional system entry; do not sort the model's sections or tools back into registry order | Hosts that plan or replay system entries | 6.3 |
| 12 | Read the open items and the recorded differences | Every host | 8 |

If your application does not use `PiSwiftDurable`, section 6 does not apply to you. If it does not use MCP, section 4 does not apply to you. If it does not use MiniTui, section 5 does not apply to you.

## 2. Models and providers

### 2.1 Model metadata, catalog and Bedrock (P1, P4, CC1a)

- `Model`, `ImageModel`, `ClassifierModel`, `CatalogModel` and `AnyModel` have two new optional fields: `rank: Double?` and `label: String?`. `CatalogModel` has a default of nil, so a type of yours that conforms to it still compiles. No bundled catalog row has a rank or a label today.
- Extension providers can set both fields: `HookProviderModel`, `HookProviderImageModel`, `HookProviderClassifierModel` have the properties and defaulted initializer arguments; `HookProviderModelConfig` has read accessors. A custom model in `models.json` cannot set them (as in the tag); an override of an existing model keeps them.
- Selection: a `--model` substring pattern (also scoped model patterns and subagent references) takes the lowest rank first, then the alias rule, then the id rule. An exact id is not affected. `--list-models` matches a label and sorts by provider, rank, then id; it now compares text with a locale comparison, so ids that differ only in case or punctuation can change order.
- Catalog regenerated from the tag: 1,663 chat, 78 image and 97 classifier models. New default table entry: `google-ai-ultra` → `gemini-4-hydrogen`.
- Bedrock: a request with a custom HTTP client (`BedrockOptions.httpClient`) now ends with the stream error `Custom fetch is not supported by the Amazon Bedrock adapter` (as the tag). Remove the option for Bedrock.
- The client identity version is `1.9.0`.

### 2.2 Google AI Ultra (P2, P3, CC1b) — action needed only if you offer the plan

**What it is.** A new provider `google-ai-ultra` on a new API, `google-interactions`. It uses a Google account sign-in (OAuth with PKCE and DPoP), not an API key. It has four models (`gemini-4-hydrogen`, `gemini-4-neon`, `gemini-4-carbon`, `gemini-3.5-flash-lite`).

**The client is yours.** Upstream pi ships a Google OAuth client that Google approved for pi only. **Do not use pi's client id or secret.** The Swift libraries contain no Google client. Your application must register its own Google OAuth **Desktop app** client and get Google's approval for the AI Ultra plan quota.

```swift
let storage = discoverAuthStorage(agentDir: agentDir)
storage.setGoogleAIUltraClient(GoogleAIUltraClient(clientId: yourId, clientSecret: yourSecret))
let registry = discoverModels(authStorage: storage, agentDir: agentDir)
```

- With a client: the four models, the login entry in `registry.getLoginProviders()` (with `loginLabel` and `signedInLabel`), the catalog refresh source, login through `storage.login(.googleAIUltra, callbacks:)` and token refresh all work.
- Without a client: no Ultra models, no login entry, no refresh; `storage.login(.googleAIUltra, …)` throws `OAuthError.googleAIUltraClientRequired`. `getOAuthProviders()` returns the same eight providers in both cases.
- Set the client before you create a registry. After a change on a live store, call `await registry.refresh(ModelsRefreshOptions(allowNetwork: false))` on each registry.
- Durable sessions: pass the store with `openDurable(options, authStorage: storage)`.
- Store login is macOS only (it uses a loopback listener and a browser). An iOS host gets `OAuthError.unsupportedPlatform`.
- **Keep the secret out of child processes.** The agent's shell tool, MCP servers and extensions inherit your process environment. If you read the client from environment variables, read them once and remove them (`unsetenv`) before the agent starts a process. The sample does this.

**Login events to show** (`OAuthLoginCallbacks`, new optional `onInfo`): the authorization URL; then the information text `Requests on the Google AI Ultra plan follow Google's Unpaid Services terms: Google may log and review prompts and responses.` with its link; then a manual input (`ProviderAuthPrompt.manualCode(message:placeholder:)`, for a browser on another machine); then progress. Use `oauth.signedInLabel ?? "Logged in to <name>"` as the success text.

**Stored credential.** The `auth.json` entry has `type`, `access`, `refresh`, `expires`, a private key `dpopKey` and, after the first refresh, `dpopNonce`. `OAuthCredentials` and the coding agent's `OAuthCredential` have these fields. If your code copies credentials field by field, copy the three new fields, or the first refresh after a restart fails. An older Swift writer that rewrites `auth.json` can erase them.

**Requests.** The provider gives a bearer header and no API key. The registry, SDK agent, compaction, subagent and durable routes accept this. If you have your own route that requires a non-empty API key, change it to accept resolved headers. The DPoP proof goes only to Google's token endpoint.

**Not exercised.** No live sign-in was made in this port; all tests use fake endpoints.

### 2.3 Shared OAuth callback server (P3, MC1)

The loopback callback server (all OAuth providers and MCP) now sends standard status lines (`400 Bad Request`, `404 Not Found`, …; before, every error said `Error`), requires a request line of three parts, rejects a request target that is not a URL with 400 and keeps the sign-in pending, and reads the query with form rules (`+` is a space).

## 3. Coding agent

### 3.1 Codemode (CD1, CC2)

- **New library** `PiSwiftCodemodeDiscovery` (pure Swift, no JavaScriptCore): the ranker, the catalog, `discover(_:global:args:)`, `searchCatalog`, `codemodeSection`, `offeredToolsLine`, `describeToolOutput` and the fixed `codemodeDescription`. Use it if you build your own codemode host or prompt.
- **Prompt layout.** The `codemode` tool has a fixed description. The tools a script can call are in a prompt section named `codemode`, written once per prompt. A tool that becomes active in the middle of a run stays declared directly for that run and moves to the section at the next prompt.
- **Default budget 0.** `codemode.inlineBudget` now defaults to 0: the section lists tool names and namespaces, not full declarations. A stored positive value still applies. In `only` mode, hidden direct tools are always declared in the section.
- **New script global `api`.** `await api("name")` answers with a namespace, a tool or a search. `searchTools`, `describeTool` and `describeNamespace` stay. A host global named `api` or `api.*` conflicts: rename it. `recordDiscoveryCall` also receives `"api"`.
- **Deprecated, still working:** `createCodemodeDescription(_:options:)`, `CodemodeDescriptionOptions`, `codemodeDescriptionIntro`.
- **New additive API:** `ToolInfo.outputSchema` (from `getAllTools()`), `ToolInfo`/`CustomTool` `discoveryInputSchema` and `discoveryOutputSchema` (ordered schemas, shared nodes), `BeforeAgentStartEvent.sections` (a later handler sees the section writes of earlier handlers), `HookRunner.emitBeforeAgentStart(_:sections:)`, `CodemodeToolOptions.getListedTools`.
- **Hooks that return sections:** a `nil` value removes a section from the current system context; apply it as a removal and keep earlier system messages.
- `tool_search` ranks with the shared catalog search (one namespace record per namespace) and skips tools whose parameter names providers reject. Its results for the same query can differ from 1.8.
- Reach words for readiness: a dotted chain is one word (`tools.mcp__docs__search` → `tools__mcp__docs__search`); an `api(` call means all servers.

### 3.2 Codemode sandbox (CD2)

- Scripts can write a namespace as a member: `tools.mcp__x.y()` and `tools.mcp.x.y()` call `tools.mcp__x__y`. A member that differs from exactly one member only in case and punctuation resolves to it (`tools.Bash`).
- New error texts for a missing tool, for a call of a namespace, and for a script declaration that hides a global (`const api = await api(...)`).
- **The prelude fingerprint changed (`f8e88f55` → `42633ea0`).** A live durable JavaScriptCore run from 1.8 is refused before any tool call. Finish such runs before the upgrade or start new ones. A custom sandbox controls its own fingerprint and must install the declared spread globals.

### 3.3 Model metadata in the coding agent

See 2.1 (extension provider configs, `--list-models`, `--model`).

### 3.4 Packages (CC4)

- A package entry (object form) can have `autoload`. `PackageFilter.autoload` and `PackageFilterSource.autoload` carry it; keep it when you read and write entries. An older writer erases it.
- A project entry with `autoload: false` whose identity equals a user package is a filter on the user's install: no project install; the project's resource patterns apply. `update` skips the project copy of such a package. Resources selected this way have project scope and a package root in the user directory.
- New read-only call `DefaultPackageManager.checkForAvailableUpdates() async -> [PackageUpdate]` (never installs; empty when offline). Call it after startup if you want a notice.
- **Behavior change:** a new user npm package installs under the managed prefix in the agent directory (as the tag), not in global npm. Existing global copies stay usable and update in place. The tag's bun/pnpm legacy discovery is not ported.

### 3.5 Review fixes (RV1, RV2)

- A Google AI Ultra refresh failure now gives its reason in `ModelAuth.error` (for example the sign-in-again text) and one stderr line. Secret values are removed from the text.
- Google AI Ultra login uses `OAuthLoginCallbacks.onManualCodeInput` for the manual code when you set it; otherwise `onPrompt`. The provider's `oauth.available` is true only on macOS.
- A subagent does not start when its model has only static model or provider headers and no credential: it stops with the "No API key found" text, as in 1.8. Compaction and branch summaries accept any request header, as in 1.8 and as the tag, so a custom provider can keep its token in provider or model headers.
- An npm version range in a package entry is now checked against the installed version at startup and in update. A changed range installs a matching version (also a lower one). `npm:name@v1.2.3` is not installed again at each start.
- The lookup of the global npm directory is made once for each process, also when it fails. If npm is installed while your application runs, restart the application.
- A tool schema that is too deep or too large renders as `unknown` (64 levels, 10,000 nodes, 1,000,000 units in one type text); it cannot stop the agent. The full type of that tool becomes `unknown`, not only the deep part.
- `createCodemodeTool(_:options:)` does not use its `tools` argument (as the tag). Add `codemodeSection(...)` to your system prompt to list the tools.

## 4. MCP (MC1, CC3)

- New public `isMcpInputSchemaDeclarable(_:)` (PiSwiftMCP and `ExtensionMCP`): true when every property name matches `^[a-zA-Z0-9_.-]{1,64}$`.
- A **direct** MCP tool that fails this check registers for codemode only. Scripts call it with the original argument names. Valid direct tools of the same server stay direct. `mcp.json` is not rewritten. The user gets one warning from the library; show it unchanged:

```text
MCP servers need attention:
  docs: vector only reachable from codemode (parameter names providers reject)
Run /mcp to fix.
```

- Swift keeps such a tool out of the model's tool list also when a saved active name or your host activates it (stricter than the tag).
- A connected server's summary (first line of the description or instructions that is not a heading, at most 250 units) is in the `codemode` section. The `mcp_servers` section lists only the servers not shown there and is removed when empty.
- The result schema has `title: "McpContent"` on the content item. The result wire format is the same.
- The factory for MCP tools has an additive entry that takes the resolved `toolExposure:`; the old entry still works.
- **Stdio servers (macOS):** when a server ends on its own, the transport sends one `SIGTERM` to its process group, so a helper of a wrapper script does not stay alive. Servers start with default signal dispositions, an empty signal mask and only their three standard descriptors. A host-owned pipe transport (`PipeTransport`) is not changed: your launcher cleans up its own processes.
- `PiMCPAdapter` has no automatic codemode fallback; call the predicate if you want one.
- The `/mcp` text for the codemode exposure is `called from codemode scripts, which find them with api()`.

## 5. MiniTui (MT1)

- New overload `fuzzyFilter(_:query:getText:getPenalty:)`: a penalty is added once to each accepted item. Query tokens split at whitespace and `/`.
- The scorer now follows the tag in four older details (first-position run bonus, lowercase UTF-16 units, ECMAScript whitespace, ASCII-only letter/digit swap). Scores, and so the order of fuzzy matches in command completion and settings search, can differ from 1.8.

## 6. Durable hosts only

### 6.1 `pi.live` version 4 (DU1) — back up first

- `LiveRetry` has a new stored field `from` (the time the wait started) beside `at` (the deadline). Use `LiveRetry(from:at:error:)`; `init(at:error:)` is deprecated and sets `from = at`.
- An older document is migrated when read (`from = at`). **Equal `from` and `at` mean the start is not known**: show the deadline, not a percentage. A read does not rewrite the stored version; the first transaction that drafts the document writes version 4.
- **Downgrade:** a 1.8 reader fails typed access with `Document <id> (pi.live) has newer version 4 than 3`. Keep a copy from before the upgrade. Upgrade every reader, writer, viewer and worker that shares the store before the first 1.9 write. There is no down-migration. SQLite schema 3 and JSONL format 1 do not change.

### 6.2 Names with the `pi.` prefix (DU2)

- An input entry kind can start with `pi.` (the only rule is a non-empty string). A hook can start a registered task whose name starts with `pi.`; only the three installed built-in tasks are refused (`A hook cannot start the built-in task <name>`); a missing task gives `Task <name> is not installed`.
- The sample host's durable title accepts a custom `pi.` input kind; it excludes `pi.assistant`, `pi.system`, `pi.tool-result`, `pi.reset` and `pi.compaction`.

### 6.3 System entries (DU2)

- A preparation writes at most one `pi.system` entry with only the changed sections and tools. The old order repair (erase all, write all) is gone. Reordered but equal values write nothing. After a head cut (compaction, reset) one full baseline is written.
- Use `planSystemEntry(...)` (returns `EntryDraft?`). `planSystemEntries(...)` is deprecated and returns zero or one entry.
- If you replay `Conversation.context` yourself: a changed section keeps its place; a new section goes to the end; a changed tool moves to the end. Do not sort sections or tools back into registry order between cuts.
- The first preparation after the upgrade can write one entry, because the codemode section and tool description changed.

### 6.4 Durable codemode (DU3)

- New public `discoveryCatalog(_ agent:)` and `codemodeSection(tools:extensions:inlineBudget:offered:)`. The old description builder and the three-argument section builder are deprecated and still work.
- A new discovery call reads the agent as it is now; the answer is journaled once; a replay returns the recorded answer.
- New starts omit `namespaces`. An old start still decodes. A 1.8 Swift reader cannot decode a new undecided start.
- The durable inline budget default is 0.
- A child agent can get a primer: `discover(try discoveryCatalog(parent), global: .api, args: namespaces)` (upstream example 21).

## 7. The `pi-coding-agent` sample (CT1, CT2)

- Google AI Ultra: set `PI_SWIFT_GOOGLE_AI_ULTRA_CLIENT_ID` and `PI_SWIFT_GOOGLE_AI_ULTRA_CLIENT_SECRET` (your own client) in the environment of the sample; then `/login google-ai-ultra`. Without both, nothing changes. The sample removes the two variables from its environment after it reads them.
- Model pickers show and search labels; a rank moves a model down among matches. `/model` completes its argument (`provider/id`).
- RPC: `get_state`, `set_model`, `cycle_model`, `get_available_models` carry optional `rank` and `label`.
- An invalid `keybindings.json` gives the warning `Invalid keybindings file <path>: <error>` at startup and after a reload; all defaults apply. New `KeybindingsManager.getLoadError()`.
- After startup the sample checks for package updates and shows `Package Updates Available` with the command `pi-coding-agent package update`.
- The config selector keeps `autoload` and creates project filters with `autoload: false`.

## 8. Open items and differences (follow-ups §28)

- A live Google AI Ultra sign-in and request was not exercised.
- Older Swift gaps, not changed here: no provider-level `refreshModels(context)` callback; `RpcClient` maps a truly unknown `api` string to `openAIResponses`; other adapters skip `pending`/`deferred` assistant messages on replay.
- Recorded differences: U+FFFD for a cut surrogate pair in discovery text; locale comparison for `--list-models` and the durable namespace sort; the stricter demotion rule (section 4); the JavaScriptCore text for a local TDZ error.
- One intermittent durable test (`settledSubmissionWaitAdmittedBeforeCloseStillReturns`).

## 9. Stored data: summary

| Data | Change | Rollback |
|---|---|---|
| `auth.json` | New optional fields on an OAuth entry (`dpopKey`, `dpopNonce`); only Google AI Ultra writes them | An older writer erases them: sign in again |
| Settings | `autoload` on package entries is now kept; `codemode.inlineBudget` default 0 (no stored change) | None needed |
| Durable `pi.live` | Version 4 after the first 1.9 write | Restore the copy from before the upgrade |
| Durable codemode start | No `namespaces` in new starts | A 1.8 reader cannot decode a new undecided start |
| Durable SQLite / JSONL format | No change | — |
| User npm packages | New installs under the agent directory | Old global copies stay |

## 10. State and how to verify

- Closeout run on 2026-12-10: PiSwift 7,082 tests after RV1 and RV2 (the CodingAgent suite of 2,205 runs serially: `PI_EXTENSION_SDK_PATH="$PWD/.build/out/Products/Debug" swift test --no-parallel --filter 'PiSwiftCodingAgentTests\.'`; AI 1,527, Durable 2,042, MCP 288, CodingAgentDurable 187, Agent 112, Adapter 98, Discovery 54, CodemodeRuntime 46, DurableJSC 38, others 478), PiSwiftTui 1,192 (run with `PI_HYPERLINKS=0`), MiniTui 874. One known intermittent test failed once in the run (`m3TwoStepRealLoopbackSameDiskStoreFixedFreePort`, address in use) and passed in two reruns of the MCP suite.
- iOS (`swift build --target <T> --triple arm64-apple-ios18.0 --sdk "$(xcrun --sdk iphoneos --show-sdk-path)"`): PiSwiftCodingAgent, PiSwiftCodingAgentDurable, PiSwiftDurableJSC, PiSwiftMCP, PiMCPAdapter, PiSwiftCodemodeDiscovery build.
- Durable two-language check (`node PiSwift/Scripts/durable-fixtures/check-all.mjs`): 50 durable generators, 7 export checks, 6 Chord generators, 0 GAP cells. It uses the tag mirror `mirror-v190.mjs`.
- Catalog check (`node PiSwift/Scripts/verify-ai-catalog-fixtures.mjs`): zero differences.
- MCP conformance (`cd PiSwift/Tests/McpConformance && swift build && node run.ts`): no regressions against `baseline.json`.
- Search for pi's Google client values in the three repositories and in `intake-v1.9.0`: none (only made-up test values).
- Commits (pushed, tag `v1.9.0`): MiniTui MT1 `3f7e019`; PiSwift P1 `570ad1b`, P2 `8224b23`, P3 `89d0116`, P4 `bcbd741`, CD1 `c1ded53`, CD2 `82dc249`, MC1 `f09c20b`, CC1a `a3d8242`, CC1b `5f11ace`, CC2 `944c879`, CC3 `4040eb9`, CC4 `773ddc7`, DU1 `687cc0e`, DU2 `eb8e0e0`, DU3 `66438bf`, RV1 `49786e6`, RV2 `4fd6afe`; PiSwiftTui P3 host `469b191`, CT1 `61d385c`, CT2 `d53a2ac`, review edit `e870878`.

## 11. Checklist

- [ ] Add the new enum cases to exhaustive switches (2.1, 2.2).
- [ ] Decide on Google AI Ultra; if yes, register and approve your own Google Desktop client, call `setGoogleAIUltraClient`, show the login events, keep the secret out of child processes (2.2).
- [ ] Copy `type`, `dpopKey`, `dpopNonce` wherever you copy OAuth credentials (2.2).
- [ ] Remove a custom HTTP client from Bedrock options (2.1).
- [ ] Check prompts and tests that expect the tool list in the codemode tool description; check a stored `codemode.inlineBudget` (3.1).
- [ ] Rename a host codemode global named `api` (3.1).
- [ ] Finish unfinished durable codemode runs before the upgrade (3.2).
- [ ] Keep `autoload` in package entries; tell users where new npm packages install (3.4).
- [ ] Show the MCP warning unchanged; review MCP tools with unusual parameter names (4).
- [ ] MiniTui: review tests that pin a fuzzy order (5).
- [ ] Durable: back up, upgrade every reader and writer, then write (6.1).
- [ ] Durable: move to `LiveRetry(from:at:error:)` and `planSystemEntry` (6.1, 6.3).
- [ ] Durable: do not sort replayed sections or tools (6.3).
