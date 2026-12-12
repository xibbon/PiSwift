# Upgrade from 1.9.0 to 1.9.1: considerations for the team that upgrades the Agent

**Applies to:** an application that embeds PiSwift, MiniTui or PiSwiftTui (for example Xogot) and moves from the port of `pi-mono` v1.9.0 to the port of v1.9.1 (tag `85d8aa110`, 2026-12-11).
**State on 2026-12-12:** the port is complete. PiSwift `480c959`, PiSwiftTui `3785140`, MiniTui `5d3fb2c` (with three review fixes; all pushed, tag `v1.9.1` in each repository). All 8,956 tests pass (PiSwift 6,881, PiSwiftTui 1,195, MiniTui 880); one timing test of the MCP login deadline in the CLI suite was 0.2 s over its limit in the first run and passed in two reruns. The iOS builds of PiSwiftCodingAgent, PiSwiftCodingAgentDurable, PiSwiftDurableJSC, PiSwiftMCP, PiMCPAdapter and PiSwiftCodemodeDiscovery pass.

This is a patch release. Most hosts must do two things: add one enum case to exhaustive switches (durable hosts only) and expect one more system prompt section. The order reports are in `intake-v1.9.1/orders/<ID>-report.md`. The other records are `sync-plan.md` (section "v1.9.1 Upgrade Plan", decisions W1–W7), `follow-ups.md` §29 and `Porting-Guide.md` §7.22.

**Not in this port (same scope as 1.9.0):** the `pi-image` and `pi-decision` APIs and Radius (postponed), `apps/*`, and `packages/env` (deferred). New in this list: the Radius startup animation and its settings key `radiusIntroShown` (section 6), and the durable `FileSystem.openFileSearch` API (section 6).

## 1. Summary: what you must do

| # | Action | Who is affected | Section |
|---|---|---|---|
| 1 | Expect a new system prompt section `model` after `skills` and before `cwd`. Update a test or a view that pins the prompt text or the list of sections | Every host | 2 |
| 2 | Expect one prompt cache miss for each session at its first request after the upgrade, and a one-section prompt patch at each model switch | Every host | 2 |
| 3 | Add the case `HarnessDefinitionError.emptySectionKey(extensionName:)` to exhaustive switches | Hosts that use `PiSwiftDurable` and switch on this error | 4.2 |
| 4 | Update a comparison with the old text `Section key <key> must match …` | Durable hosts that show or compare this text | 4.2 |
| 5 | Supply `modelName` to `createPiPrompt` or `createCodingRegistry` if your models are not in the built-in catalog | Hosts that use `PiSwiftCodingAgentDurable` with custom models | 2.3 |
| 6 | Check your use of removed catalog models | Hosts that store a model id | 3 |
| 7 | Read the open items and the recorded differences | Every host | 7 |

There is no change to a stored format: session files, settings, durable records, durable documents and the codemode prelude fingerprint are the same as in 1.9.0. You do not need a backup step or a wait for unfinished durable runs.

## 2. The `model` system prompt section

Upstream change #12969. The agent now tells the model which model it is. The text is one of these two lines:

```
You are powered by the model <name> (id: <id>, provider: <provider>).
You are powered by the model <id> (provider: <provider>).
```

The second form is used when the display name is equal to the id.

### 2.1 Classic agent (`PiSwiftCodingAgent`)

- New public type `SystemPromptModel` (`id`, `name`, `provider`) and new optional field `BuildSystemPromptOptions.model`. Without a model there is no section.
- `AgentSession` supplies the model of the session. You do not call anything.
- When the user changes the model, the session patches only the `model` section; the other sections are reused. The patch is sent with the next request.
- New public throwing getter `AgentSession.systemPrompt`: the effective prompt text of the session.
- `diffSystemPromptSections` compares section text by UTF-16 code units.
- **If you bind the hook runner yourself** (as the three PiSwiftTui modes do with `hookRunner.initialize`): pass `{ [weak session] in try? session?.systemPrompt }` as `getSystemPrompt`, not `session.agent.state.systemPrompt`. The recorded prompt is empty before the first request and names the old model after a model switch. The PiSwiftTui modes had this defect; it is fixed in `3785140`.
- **`AgentSession.continue()`** (a Swift API; upstream has no public equivalent): it keeps the prompt sections that an extension added to the run it continues, and it clears the forced prompt and the append that a `before_agent_start` hook gave, as in 1.9.0. New: if the effective prompt changed since the last request (for example the user selected another model after a failed response), the first request of `continue()` carries a prompt patch and the session records it.
- **When `continue()` throws (not new, now documented):** it throws `AgentSessionError.alreadyProcessingContinue` during a run, a compaction, a branch summary and the `agent_settled` event. `prompt()` waits for the settled event; `continue()` does not. A caller that runs `continue()` from an `agent_settled` handler gets the error: schedule the call for after the handler returns. This was the same in 1.9.0 (`continue()` reserved the run through `runUntilSettled`). One small difference: a rejected `continue()` no longer clears the forced prompt, the append and the failed-response marker of the session before it throws.
- **`getCurrentSystemPromptOptions()`** and the hook call `ctx.getSystemPromptOptions()` do not include a hook's forced prompt or append, as in 1.9.0.
- **Routed (virtual) model:** the section names the selected router, not the model that the router chose for the request. The tag does the same, and this is a decision (W8, 2026-12-12): a model behind a router is not told its own name.
- **What you must do:** if you pin the prompt text, a section list or a section count in a test or a prompt inspector, add `model`. If you build the prompt yourself with `buildSystemPrompt`, pass `model:` to get the section.

### 2.2 Built-in subagent tool

The child agent of the built-in `subagent` tool gets the section with the child's own model (decision W6). Upstream gets the same result because its subagent is a separate `pi` process.

### 2.3 Durable coding agent (`PiSwiftCodingAgentDurable`)

Decision W7. This host is maintained in Swift only; upstream has no counterpart.

- `createPiPrompt` now makes eight sections; `model` is after `skills` and before `cwd`.
- The section uses the model of the conversation (`Agent.model`). A subagent conversation gets its own model.
- New parameter on `createPiPrompt` and on every `createCodingRegistry` form: `modelName: @escaping @Sendable (ModelRef) -> String?`. The default looks up the built-in catalog. When it returns nil, the model id is the name. Existing calls compile without change.
- **What you must do:** if your host has custom models (a `models.json` provider, an extension provider), pass a `modelName` function that uses your `ModelRegistry`, or accept the id as the name.
- A stored conversation gets the section at its next turn as a normal section addition. In that conversation the new section is appended after the stored sections; a new conversation uses the order above.

### 2.4 Cost

The system prompt of every session changes once, so the first request after the upgrade does not hit the provider's prompt cache. After that the cache works as before.

## 3. Catalog and version

- `PI_AI_VERSION` and the coding agent `VERSION` are `1.9.1`. The detailed User-Agent starts with `pi/1.9.1 (`.
- Chat models 1,663 → 1,657, image models 78 → 77, classifier models 97 (no change). 32 entries were added and 40 removed. The full list is in `intake-v1.9.1/intake-report.md`, Appendix A.
- Example: GitHub Copilot `claude-fable-5` is removed; `claude-fable-5.1` replaces it.
- No provider was added or removed. No default model changed except in the Radius row, which is out of scope.
- **What you must do:** if you store a model id (a default, a favorite, a scoped model list), check it against the new catalog. The resolver's behavior for an unknown id did not change.

## 4. Other library changes

### 4.1 Coding agent

- **OpenRouter base URL (older Swift defect, fixed).** `ModelRegistry` took the base URL of a provider from the first row of an unordered dictionary. OpenRouter has rows with two different base URLs, so about 1 process in 20 requested the user model list from the wrong address. Now the catalog decides for each request. No action.
- **Session export.** The header of an exported HTML file now counts the usage of all entries (assistant messages, tool results, compaction and branch summaries), as the tag does (#12763). The totals of a new export can be higher than those of an old export of the same session. No action.

### 4.2 Durable (`PiSwiftDurable`)

- **`ToolRegistration.namespace`** (new, optional, `var`). A tool can be in a codemode namespace other than its extension's. Every initializer and both `defineTool` functions have a new `namespace:` argument with a nil default. One extension can now give several namespaces (upstream uses this for one namespace for each MCP server). The field is runtime data only: it is not in a stored record and not in the model's tool declaration.
- **Section keys.** A section with `tag: false` now accepts any nonempty key: a path, upper case, spaces, punctuation, Unicode. A tagged section (the default) still needs `^[a-z][a-z0-9_-]*$`. `instructions` is reserved in both cases.
- **New error case:** `HarnessDefinitionError.emptySectionKey(extensionName:)`, text `Extension <name> has a section with an empty key`. **Add it to exhaustive switches.**
- **Changed error text:** `.invalidSectionKey` now gives `Tagged section key "<key>" must match /^[a-z][a-z0-9_-]*$/`; the key is JSON-quoted.
- **Key identity.** Two keys are the same key only when their UTF-16 code units are equal. `"é"` as one code point and as `e` plus a combining accent are two keys. This applies to the registry, to replay and to `SystemPromptSections` in `PiSwiftAI` (lookup, update, removal, equality).
- **`PromptInput.shown`** keeps its type `[String: String]`. If one extension set uses two keys that are equivalent Unicode spellings, they share one entry there (the last one). The harness itself uses the exact keys. Do not use two such keys if your renderer reads `shown`.

### 4.3 MCP (`PiSwiftMCP`)

No production change. Upstream fixed a `close()` that could wait for a helper process that held the pipes (#12979, #12980); Swift already closes its pipes itself. The two upstream tests are ported and pass. Measured: `close()` returns in about 12 ms in that case.

Recorded difference (decision W3): the worst case of a stdio `close()` in Swift is 0.5 s + `closeTimeout` + 1 s; the tag's is 0.5 s + `closeTimeout`. The extra second is the wait after `SIGKILL` that the process-group cleanup of 1.9.0 uses.

## 5. MiniTui

No API change.

- `visibleWidth` has a fast path for a string of one box-drawing or block character (U+2500 to U+259F), as upstream (#12883).
- Markdown while a message streams (#12982): upstream changed its `marked` parser use. MiniTui uses another parser, so there is no parser change (decision W2). The upstream test cases are ported: each streamed prefix renders the same as a fresh render.
- One older Swift defect is fixed: a scan for LaTeX placeholders ran once for each placeholder. A 50 KB streamed message now needs 77 ms for a frame (256 ms before).

## 6. Not ported, by decision

- **`radiusIntroShown` (W1).** Upstream added a settings key for a Radius startup animation. Swift has no Radius animation and gets none; upstream plans to remove it. Swift has no typed field for the key, and the bundled `settings.schema.json` stays at the 1.9.0 bytes. A `settings.json` shared with TypeScript pi is safe: the schema permits unknown keys and a Swift save keeps the key.
- **Durable `FileSystem.openFileSearch` (W4).** Upstream added an optional fuzzy file search interface for `@` completion. Its only implementation is in `packages/env`, out of scope. Planned for the next major upgrade (follow-ups §29), with a local Swift search engine; the main use is `@` completion on iOS, where the `fd` program is not available.

## 7. Open items and recorded differences

See `follow-ups.md` §29. The ones a host can see:

- A streamed Markdown message above about 50 KB makes more than 128 blocks, more than the render cache holds; frames get slower from there.
- The Swift session file reader gives an omitted `cost.total` the value zero.
- `PromptInput.shown` and two equivalent Unicode keys (section 4.2).
- The MCP stdio close bound (section 4.3).
- A durable section key `__proto__` (possible now, for an untagged section): the tag drops it from an incremental prompt patch because of a JavaScript object rule; Swift keeps it. Do not use this key.
